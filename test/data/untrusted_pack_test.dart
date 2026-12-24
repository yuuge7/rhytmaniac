import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:rhytmaniac/core/models/beatmap.dart';
import 'package:rhytmaniac/core/models/score.dart';
import 'package:rhytmaniac/core/models/song.dart';
import 'package:rhytmaniac/data/library_repository.dart';
import 'package:rhytmaniac/data/pack_service.dart';
import 'package:rhytmaniac/data/settings.dart';

import 'pack_test.dart' show addSong, makeRepo, score;

/// Packs and profiles as someone with bad intentions (or a bad disk) would
/// make them.
void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('rhytmaniac_untrusted'));
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<LibraryRepository> repo(String name) => makeRepo(Directory(p.join(tmp.path, name)));

  /// Rewrites the text files of [zip]; [change] returns null to drop one.
  String rewrite(String zip, String? Function(String name, String text) change, {Map<String, String> add = const {}}) {
    final out = Archive();
    for (final f in ZipDecoder().decodeBytes(File(zip).readAsBytesSync())) {
      if (!f.isFile) continue;
      if (f.name.endsWith('.json')) {
        final text = change(f.name, utf8.decode(f.readBytes()!));
        if (text != null) out.add(ArchiveFile.string(f.name, text));
      } else {
        out.add(ArchiveFile.bytes(f.name, f.readBytes()!));
      }
    }
    add.forEach((name, text) => out.add(ArchiveFile.string(name, text)));
    final path = p.join(tmp.path, 'changed_${DateTime.now().microsecondsSinceEpoch}.zip');
    File(path).writeAsBytesSync(ZipEncoder().encode(out));
    return path;
  }

  Map<String, dynamic> decode(String s) => jsonDecode(s) as Map<String, dynamic>;

  test('song ids and file names cannot leave the library folder', () async {
    final a = await repo('a');
    final song = await addSong(a, 'song1');
    final zip = await PackService(a).exportSongs([song]);
    final b = await repo('b');
    final outside = File(p.join(b.paths.root, 'library.db'));
    final before = outside.readAsBytesSync();

    for (final change in <Map<String, dynamic>>[
      {'id': '../../evil'},
      {'id': '..'},
      {'id': ''},
      {'sourceFile': '../../../library.db'},
      {'sourceFile': r'..\library.db'},
    ]) {
      final bad = rewrite(zip, (name, text) {
        if (name != 'manifest.json') return text;
        final m = decode(text);
        m['songs'] = [
          {...(m['songs'] as List).single as Map<String, dynamic>, ...change},
        ];
        return jsonEncode(m);
      });
      await expectLater(PackService(b).importSongPack(bad), throwsFormatException, reason: '$change');
    }
    expect(await b.songs(), isEmpty);
    expect(outside.readAsBytesSync(), before);
    expect(Directory(p.join(tmp.path, 'evil')).existsSync(), isFalse);

    // A cover that points elsewhere is just left out.
    final cover = rewrite(zip, (name, text) {
      if (name != 'manifest.json') return text;
      final m = decode(text);
      ((m['songs'] as List).single as Map)['coverFile'] = '../../../library.db';
      return jsonEncode(m);
    });
    await PackService(b).importSongPack(cover);
    expect((await b.songs()).single.coverFile, isNull);
  });

  test('a difficulty id cannot name a file elsewhere or replace another song', () async {
    final a = await repo('a');
    final song = await addSong(a, 'song1');
    final zip = await PackService(a).exportSongs([song]);

    final b = await repo('b');
    final victim = Beatmap.fromJson({
      ...(await a.loadBeatmap(song.id, (await a.beatmaps()).first.id)).toJson(),
      'id': 'mine',
      'songId': 'other',
    });
    await b.saveBeatmap(victim);

    final ids = ['mine', '../../../evil'];
    final bad = rewrite(zip, (name, text) {
      if (!name.contains('/maps/')) return text;
      return jsonEncode({...decode(text), 'id': ids.removeLast()});
    });
    final r = await PackService(b).importSongPack(bad);
    expect(r.mapsAdded, 2);
    final maps = await b.beatmaps();
    expect(maps, hasLength(3));
    expect(maps.singleWhere((m) => m.id == 'mine').songId, 'other');
    for (final m in maps) {
      expect(m.id, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
      expect((await b.loadBeatmap(m.songId, m.id)).id, m.id);
    }
    // Renamed difficulties are recognised the next time.
    expect((await PackService(b).importSongPack(bad)).mapsAdded, 0);
  });

  test('a broken difficulty does not take the pack with it', () async {
    final a = await repo('a');
    final song = await addSong(a, 'song1');
    final zip = await PackService(a).exportSongs([song]);
    var broken = false;
    final bad = rewrite(zip, (name, text) {
      if (!name.contains('/maps/') || broken) return text;
      broken = true;
      return '{"id": 3';
    });
    final b = await repo('b');
    final r = await PackService(b).importSongPack(bad);
    expect(r.songsAdded, 1);
    expect(r.mapsAdded, 1);
  });

  test('a song pack says nothing about who made it', () async {
    final a = await repo('a');
    final song = (await addSong(a, 'song1')).copyWith(playCount: 41, offsetMs: 33, favorite: true, lastPlayedAt: DateTime(2026, 5));
    await a.putSong(song);
    final zip = await PackService(a).exportSongs([song]);
    final manifest = ZipDecoder().decodeBytes(File(zip).readAsBytesSync()).findFile('manifest.json')!;
    final shared = (decode(utf8.decode(manifest.readBytes()!))['songs'] as List).single as Map;
    for (final key in ['playCount', 'lastPlayedAt', 'offsetMs', 'favorite']) {
      expect(shared.containsKey(key), isFalse, reason: key);
    }

    final b = await repo('b');
    await PackService(b).importSongPack(zip);
    final got = (await b.songs()).single;
    expect((got.playCount, got.offsetMs, got.favorite, got.lastPlayedAt), (0, 0.0, false, null));
  });

  group('profile', () {
    Future<(LibraryRepository, String)> exported() async {
      final a = await repo('a');
      final song = await addSong(a, 'song1');
      await a.addScore(ScoreRecord.fromJson({...score(song, 'x').toJson(), 'hasReplay': true}));
      await a.saveProfile(PlayerProfile(name: 'Someone', createdAt: DateTime(2026), avatarSeed: 1));
      return (
        a,
        await PackService(a).exportProfile(
          profile: await a.profile(),
          settings: const AppSettings(globalOffsetMs: 27),
          scores: await a.scores(),
          songs: await a.songs(),
          includeLibrary: true,
        )
      );
    }

    test('a damaged one changes nothing', () async {
      final (_, zip) = await exported();
      final bad = rewrite(zip, (name, text) {
        if (name != 'profile.json') return text;
        final m = decode(text);
        m['scores'] = [...m['scores'] as List, 'not a score'];
        return jsonEncode(m);
      });
      final b = await repo('b');
      final name = (await b.profile()).name;
      await expectLater(PackService(b).importProfile(bad, current: const AppSettings()), throwsA(anything));
      expect((await b.profile()).name, name);
      expect(await b.scores(), isEmpty);
      expect(await b.songs(), isEmpty);
      expect((await b.settings()).globalOffsetMs, 0);
    });

    test('replays that stayed behind are not offered; device settings are kept', () async {
      final (_, zip) = await exported();
      final changed = rewrite(zip, (name, text) {
        if (name != 'profile.json') return text;
        final m = decode(text);
        (m['settings'] as Map)['exportFolderUri'] = 'content://somewhere/else';
        return jsonEncode(m);
      });
      final b = await repo('b');
      await PackService(b).importProfile(changed, current: const AppSettings(exportFolderUri: 'content://mine'));
      expect((await b.scores()).single.hasReplay, isFalse);
      expect((await b.settings()).exportFolderUri, 'content://mine');
      expect((await b.settings()).globalOffsetMs, 27);
    });
  });

  test('startup clears imports that never finished, and only those', () async {
    final a = await repo('a');
    final done = await addSong(a, 'done');
    await a.beginImport('half');
    await File(a.paths.sourceFile('half', 'source.mp3')).writeAsString('x');
    await a.beginImport('nearly');
    await a.putSong(Song.fromJson({...done.toJson(), 'id': 'nearly', 'contentHash': 'h2'}));

    await a.cleanUnfinishedImports();
    expect(Directory(a.paths.songDir('half')).existsSync(), isFalse);
    expect(Directory(a.paths.songDir('done')).existsSync(), isTrue);
    expect(Directory(a.paths.songDir('nearly')).existsSync(), isTrue);
    expect(File(a.paths.importMarker('nearly')).existsSync(), isFalse);
    expect((await a.songs()).map((s) => s.id).toSet(), {'done', 'nearly'});
  });
}
