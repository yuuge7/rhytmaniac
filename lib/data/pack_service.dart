import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/models/analysis.dart';
import '../core/models/beatmap.dart';
import '../core/models/progress.dart';
import '../core/models/score.dart';
import '../core/models/song.dart';
import '../core/util/ids.dart';
import '../core/util/sane.dart';
import 'import_service.dart';
import 'library_repository.dart';
import 'settings.dart';
import 'storage.dart';

class PackImportResult {
  const PackImportResult({this.songsAdded = 0, this.mapsAdded = 0, this.scoresAdded = 0, this.settingsApplied = false});
  final int songsAdded;
  final int mapsAdded;
  final int scoresAdded;
  final bool settingsApplied;
}

/// The zip has no Rhytmaniac manifest (an .osz, or any other archive).
class NotAPackException extends FormatException {
  const NotAPackException() : super('This file is not a Rhytmaniac pack or profile');
}

/// Zip-based sharing.
///
/// Song pack (`*.rhpack.zip`):
///
/// ```text
/// manifest.json            {formatVersion, type: "songpack", songs: [Song]}
/// songs/<id>/source.<ext>, cover.jpg, analysis.json, maps/<beatmapId>.json
/// ```
///
/// Packs come from other people, so nothing in them is trusted: ids become
/// folder names here and are checked first, and only the files listed above
/// are taken over.
///
/// Profile (`*.rhprofile.zip`): manifest {type: "profile"}, profile.json with
/// player, portable settings, scores and per-song stats; optionally the full
/// library in the same layout as a song pack.
class PackService {
  PackService(this.repo);

  final LibraryRepository repo;
  static const formatVersion = 1;

  AppPaths get _paths => repo.paths;

  Future<String> _tmpZip(String name) async {
    await Directory(_paths.tmpDir).create(recursive: true);
    return p.join(_paths.tmpDir, name);
  }

  static String safeName(String s) {
    final cleaned = s.replaceAll(RegExp(r'[^\w\s\-]+'), '').trim().replaceAll(RegExp(r'\s+'), '_');
    return cleaned.isEmpty ? 'pack' : (cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned);
  }

  Future<void> _addSong(ZipFileEncoder zip, Song song) async {
    final dir = Directory(_paths.songDir(song.id));
    if (!await dir.exists()) return;
    await for (final e in dir.list(recursive: true)) {
      if (e is! File) continue;
      final rel = p.relative(e.path, from: dir.path).replaceAll('\\', '/');
      if (rel.endsWith('.tmp') || rel == 'pcm.raw' || rel == '.importing') continue;
      // Media is already compressed; storing it saves time.
      final compress = rel.endsWith('.json');
      await zip.addFile(e, 'songs/${song.id}/$rel', compress ? 6 : 0);
    }
  }

  /// Writes a song pack to a temp file and returns its path.
  Future<String> exportSongs(List<Song> songs) async {
    final name = songs.length == 1 ? '${safeName(songs.first.title)}.rhpack.zip' : 'Rhytmaniac_${songs.length}_songs.rhpack.zip';
    final out = await _tmpZip(name);
    final zip = ZipFileEncoder()..create(out);
    zip.addArchiveFile(ArchiveFile.string(
      'manifest.json',
      jsonEncode({
        'formatVersion': formatVersion,
        'type': 'songpack',
        'app': 'Rhytmaniac',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'songs': songs.map(_shared).toList(),
      }),
    ));
    for (final s in songs) {
      await _addSong(zip, s);
    }
    await zip.close();
    return out;
  }

  /// A song as someone else gets it: without how often it was played, whether
  /// it's a favourite and the offset that suits one phone.
  static Map<String, dynamic> _shared(Song s) => s.toJson()
    ..remove('playCount')
    ..remove('lastPlayedAt')
    ..remove('offsetMs')
    ..remove('favorite');

  Future<String> exportProfile({
    required PlayerProfile profile,
    required AppSettings settings,
    required List<ScoreRecord> scores,
    required List<Song> songs,
    required bool includeLibrary,
    Progress progress = const Progress(),
    Map<String, List<String>> collections = const {},
  }) async {
    final hashById = {for (final s in songs) s.id: s.contentHash};
    final stamp = DateTime.now().toIso8601String().substring(0, 10);
    final out = await _tmpZip('${safeName(profile.name)}_$stamp.rhprofile.zip');
    final zip = ZipFileEncoder()..create(out);
    zip.addArchiveFile(ArchiveFile.string(
      'manifest.json',
      jsonEncode({
        'formatVersion': formatVersion,
        'type': 'profile',
        'app': 'Rhytmaniac',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'includesLibrary': includeLibrary,
        'songs': includeLibrary ? songs.map((s) => s.toJson()).toList() : const [],
      }),
    ));
    zip.addArchiveFile(ArchiveFile.string(
      'profile.json',
      jsonEncode({
        'formatVersion': formatVersion,
        'player': profile.toJson(),
        'settings': settings.portableJson(),
        'scores': scores.map((s) => s.toJson()).toList(),
        'progress': progress.toJson(),
        // Songs are named by audio hash so collections survive new ids.
        'collections': {
          for (final e in collections.entries) e.key: [for (final id in e.value) if (hashById[id] != null) hashById[id]],
        },
        'songStats': songs
            .map((s) => {
                  'contentHash': s.contentHash,
                  'title': s.title,
                  'artist': s.artist,
                  'playCount': s.playCount,
                  'lastPlayedAt': s.lastPlayedAt?.toUtc().toIso8601String(),
                  'offsetMs': s.offsetMs,
                })
            .toList(),
      }),
    ));
    if (includeLibrary) {
      for (final s in songs) {
        await _addSong(zip, s);
      }
    }
    await zip.close();
    return out;
  }

  static final _safeId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  /// Whether [name] is just a file name: no folder, no way out of one.
  static bool _isFileName(String name) =>
      name.isNotEmpty && name.length <= 200 && name != '.' && name != '..' && !name.contains(RegExp(r'[/\\\x00]'));

  /// Extracts [zipPath] and returns the folder plus its parsed manifest. The
  /// caller deletes the folder.
  Future<(Directory, Map<String, dynamic>)> _extract(String zipPath) async {
    final dir = Directory(p.join(_paths.tmpDir, 'import_${newId()}'));
    // The archive helper picks its decoder from the extension.
    final copy = zipPath.toLowerCase().endsWith('.zip') ? null : File('${dir.path}.zip');
    try {
      await dir.create(recursive: true);
      if (copy != null) await File(zipPath).copy(copy.path);
      await unzipUntrusted(copy?.path ?? zipPath, dir.path);
      final manifestFile = File(p.join(dir.path, 'manifest.json'));
      if (!await manifestFile.exists()) throw const NotAPackException();
      final manifest = jsonDecode(await manifestFile.readAsString());
      if (manifest is! Map<String, dynamic>) throw const NotAPackException();
      if (intOr(manifest['formatVersion'], 1) > formatVersion) {
        throw const FormatException('This file was made by a newer version of Rhytmaniac');
      }
      return (dir, manifest);
    } on ArchiveException {
      await _tidy(dir);
      throw const FormatException('This file is damaged, or not a Rhytmaniac pack or profile');
    } catch (_) {
      await _tidy(dir);
      rethrow;
    } finally {
      if (copy != null) await _tidy(copy);
    }
  }

  static Future<void> _tidy(FileSystemEntity e) async {
    try {
      if (await e.exists()) await e.delete(recursive: true);
    } on FileSystemException {
      // It's in the scratch folder, which is cleared at every start.
    }
  }

  /// The difficulties in an extracted song folder. One that can't be read is
  /// left out rather than taking the others with it.
  Future<List<Beatmap>> _readMaps(Directory song) async {
    final dir = Directory(p.join(song.path, 'maps'));
    if (!await dir.exists()) return const [];
    final maps = <Beatmap>[];
    await for (final f in dir.list()) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      try {
        maps.add(Beatmap.fromJson(await readJsonFile(f.path)));
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return maps;
  }

  Future<SongAnalysis?> _readAnalysis(Directory song) async {
    try {
      return SongAnalysis.fromJson(await readJsonFile(p.join(song.path, 'analysis.json')));
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// Imports songs from an extracted folder. Songs already present (same
  /// audio hash) only receive the difficulties they don't have yet. [mine]
  /// keeps play counts, favourites and offsets: the player's own library
  /// coming back, not someone else's songs.
  Future<(int songs, int maps)> _importSongs(Directory root, List<dynamic> songJson, {required bool mine}) async {
    var songsAdded = 0, mapsAdded = 0;
    // Which song each difficulty here belongs to.
    final owner = {for (final b in await repo.beatmaps()) b.id: b.songId};

    /// [map] for song [songId], or null when that song already has it. An id
    /// that is unusable or taken by another song's difficulty is replaced:
    /// saving under it would take that one's place in the index. The new id
    /// follows from the old one, so importing the pack again finds it.
    Beatmap? adopt(Beatmap map, String songId) {
      if (owner[map.id] == songId) return null;
      var id = map.id;
      if (!_safeId.hasMatch(id) || owner.containsKey(id)) {
        id = sha1.convert(utf8.encode('$songId/$id')).toString();
        if (owner[id] == songId) return null;
      }
      owner[id] = songId;
      return Beatmap.fromJson({...map.toJson(), 'id': id, 'songId': songId});
    }

    for (final raw in songJson) {
      final incoming = Song.fromJson((raw as Map).cast<String, dynamic>());
      if (!_safeId.hasMatch(incoming.id) || !_isFileName(incoming.sourceFile)) {
        throw const FormatException('This pack is damaged: it names files outside itself');
      }
      final src = Directory(p.join(root.path, 'songs', incoming.id));
      if (!await src.exists()) continue;
      final source = File(p.join(src.path, incoming.sourceFile));
      final hasSource = await source.exists();
      // Scores and duplicates go by this, so it comes from the audio itself.
      final hash = hasSource ? await ImportService.contentHash(source) : incoming.contentHash;
      final existing = await repo.songByHash(hash);
      final maps = await _readMaps(src);
      if (existing != null) {
        for (final m in maps) {
          final map = adopt(m, existing.id);
          if (map == null) continue;
          await repo.saveBeatmap(map);
          mapsAdded++;
        }
        continue;
      }
      if (!hasSource) continue;

      // Keep the id unless a different local song has it.
      final taken = await repo.song(incoming.id) != null || await Directory(_paths.songDir(incoming.id)).exists();
      final id = taken ? newId() : incoming.id;
      try {
        await repo.beginImport(id);
        await source.copy(_paths.sourceFile(id, incoming.sourceFile));
        var cover = incoming.coverFile;
        if (cover != null) {
          final file = _isFileName(cover) ? File(p.join(src.path, cover)) : null;
          if (file != null && await file.exists()) {
            await file.copy(_paths.coverFile(id, cover));
          } else {
            cover = null;
          }
        }
        final analysis = await _readAnalysis(src);
        if (analysis != null) await repo.saveAnalysis(id, analysis);
        var added = 0;
        for (final m in maps) {
          final map = adopt(m, id);
          if (map == null) continue;
          await repo.saveBeatmap(map);
          added++;
        }
        await repo.finishImport(Song.fromJson({
          ...(mine ? incoming.toJson() : _shared(incoming)),
          'id': id,
          'contentHash': hash,
          'coverFile': cover,
          'addedAt': DateTime.now().toUtc().toIso8601String(),
        }));
        mapsAdded += added;
        songsAdded++;
      } catch (_) {
        await repo.deleteSong(id);
        rethrow;
      }
    }
    return (songsAdded, mapsAdded);
  }

  Future<PackImportResult> importSongPack(String zipPath) async {
    final (dir, manifest) = await _extract(zipPath);
    try {
      if (manifest['type'] != 'songpack') {
        throw const FormatException('This is a profile file. Import it from the Profile tab.');
      }
      final (songs, maps) = await _importSongs(dir, manifest['songs'] as List? ?? const [], mine: false);
      return PackImportResult(songsAdded: songs, mapsAdded: maps);
    } finally {
      await _tidy(dir);
    }
  }

  /// Merges a profile: scores (deduplicated), player name, portable settings,
  /// per-song play stats, and the bundled library if present.
  Future<PackImportResult> importProfile(String zipPath, {required AppSettings current}) async {
    final (dir, manifest) = await _extract(zipPath);
    try {
      if (manifest['type'] != 'profile') {
        throw const FormatException('This is a song pack. Import it from the Library tab.');
      }

      // Read all of it before changing anything: a damaged file must not
      // leave half a profile behind.
      final profileJson = await readJsonFile(p.join(dir.path, 'profile.json'));
      final player = PlayerProfile.fromJson((profileJson['player'] as Map?)?.cast<String, dynamic>());
      final settingsJson = {...?(profileJson['settings'] as Map?)?.cast<String, dynamic>()};
      AppSettings.deviceKeys.forEach(settingsJson.remove);
      final settings = AppSettings.fromJson(settingsJson, base: current);
      final incomingScores = [
        for (final raw in profileJson['scores'] as List? ?? const [])
          ScoreRecord.fromJson((raw as Map).cast<String, dynamic>()),
      ];
      final incomingProgress = Progress.fromJson((profileJson['progress'] as Map?)?.cast<String, dynamic>());
      final incomingCollections = <String, List<Object?>>{
        for (final e in ((profileJson['collections'] as Map?) ?? const {}).entries) e.key as String: e.value as List,
      };
      final songStats = [
        for (final raw in profileJson['songStats'] as List? ?? const []) (raw as Map).cast<String, dynamic>(),
      ];

      var songs = 0, maps = 0;
      if (manifest['includesLibrary'] == true) {
        (songs, maps) = await _importSongs(dir, manifest['songs'] as List? ?? const [], mine: true);
      }
      await repo.saveProfile(player);
      await repo.saveSettings(settings);

      // Re-link scores to local songs by audio hash.
      final localByHash = {for (final s in await repo.songs()) s.contentHash: s};
      final added = await repo.addScoresIfMissing([
        for (final s in incomingScores)
          ScoreRecord.fromJson({
            ...s.toJson(),
            'songId': localByHash[s.songHash]?.id ?? s.songId,
            // Replays stay on the device that recorded them.
            'hasReplay': _safeId.hasMatch(s.id) && await File(_paths.replayFile(s.id)).exists(),
          }),
      ]);

      await repo.saveProgress((await repo.progress()).merge(incomingProgress));

      final collections = await repo.collections();
      incomingCollections.forEach((name, hashes) {
        final ids = [
          for (final h in hashes)
            if (localByHash[h] != null) localByHash[h]!.id,
        ];
        collections[name] = {...?collections[name], ...ids}.toList();
      });
      await repo.saveCollections(collections);

      for (final st in songStats) {
        final local = localByHash[st['contentHash']];
        if (local == null) continue;
        final plays = intOr(st['playCount'], 0, min: 0);
        final last = DateTime.tryParse(st['lastPlayedAt'] as String? ?? '')?.toLocal();
        await repo.putSong(local.copyWith(
          playCount: plays > local.playCount ? plays : local.playCount,
          lastPlayedAt: (last != null && (local.lastPlayedAt == null || last.isAfter(local.lastPlayedAt!))) ? last : null,
          offsetMs: local.offsetMs == 0 ? finiteOrNull(st['offsetMs'], min: -2000, max: 2000) : null,
        ));
      }
      return PackImportResult(songsAdded: songs, mapsAdded: maps, scoresAdded: added, settingsApplied: true);
    } finally {
      await _tidy(dir);
    }
  }
}
