import '../util/sane.dart';
import 'difficulty.dart';

enum AnalysisStatus { pending, ready, failed }

/// Library entry for an imported song. Big blobs (audio, analysis, maps) live
/// as files in the song's folder; this record is the index.
class Song {
  const Song({
    required this.id,
    required this.title,
    required this.artist,
    required this.durationMs,
    required this.bpm,
    required this.addedAt,
    required this.sourceFile,
    required this.contentHash,
    this.hasVideo = false,
    this.coverFile,
    this.offsetMs = 0,
    this.playCount = 0,
    this.lastPlayedAt,
    this.status = AnalysisStatus.pending,
    this.fingerprint = const [],
    this.isDemo = false,
    this.previewMs,
    this.favorite = false,
  });

  final String id;
  final String title;
  final String artist;
  final double durationMs;
  final double bpm;
  final DateTime addedAt;

  /// File name of the imported media inside the song folder.
  final String sourceFile;
  final String contentHash;
  final bool hasVideo;
  final String? coverFile;

  /// Per-song audio offset in ms, added to the global offset.
  final double offsetMs;
  final int playCount;
  final DateTime? lastPlayedAt;
  final AnalysisStatus status;

  /// 3-band loudness columns for the signal strip artwork.
  final List<List<double>> fingerprint;
  final bool isDemo;

  /// Where the song-screen preview starts (song ms). Null: about 40% in.
  final double? previewMs;

  double get previewStartMs => previewMs ?? durationMs * 0.4;

  /// Starred by the player.
  final bool favorite;

  Song copyWith({
    String? title,
    String? artist,
    double? durationMs,
    double? bpm,
    bool? hasVideo,
    String? coverFile,
    double? offsetMs,
    int? playCount,
    DateTime? lastPlayedAt,
    AnalysisStatus? status,
    List<List<double>>? fingerprint,
    double? previewMs,
    bool? favorite,
  }) =>
      Song(
        id: id,
        title: title ?? this.title,
        artist: artist ?? this.artist,
        durationMs: durationMs ?? this.durationMs,
        bpm: bpm ?? this.bpm,
        addedAt: addedAt,
        sourceFile: sourceFile,
        contentHash: contentHash,
        hasVideo: hasVideo ?? this.hasVideo,
        coverFile: coverFile ?? this.coverFile,
        offsetMs: offsetMs ?? this.offsetMs,
        playCount: playCount ?? this.playCount,
        lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
        status: status ?? this.status,
        fingerprint: fingerprint ?? this.fingerprint,
        isDemo: isDemo,
        previewMs: previewMs ?? this.previewMs,
        favorite: favorite ?? this.favorite,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'durationMs': durationMs,
        'bpm': bpm,
        'addedAt': addedAt.toUtc().toIso8601String(),
        'sourceFile': sourceFile,
        'contentHash': contentHash,
        'hasVideo': hasVideo,
        'coverFile': coverFile,
        'offsetMs': offsetMs,
        'playCount': playCount,
        'lastPlayedAt': lastPlayedAt?.toUtc().toIso8601String(),
        'status': status.name,
        'fingerprint': fingerprint,
        'isDemo': isDemo,
        if (previewMs != null) 'previewMs': previewMs,
        if (favorite) 'favorite': true,
      };

  factory Song.fromJson(Map<String, dynamic> j) => Song(
        id: j['id'] as String,
        title: j['title'] as String? ?? 'Untitled',
        artist: j['artist'] as String? ?? '',
        durationMs: finiteOr(j['durationMs'], 0, min: 0, max: maxSongMs),
        bpm: finiteOr(j['bpm'], 0, min: 0, max: 10000),
        addedAt: DateTime.tryParse(j['addedAt'] as String? ?? '')?.toLocal() ?? DateTime.now(),
        sourceFile: j['sourceFile'] as String,
        contentHash: j['contentHash'] as String? ?? '',
        hasVideo: j['hasVideo'] as bool? ?? false,
        coverFile: j['coverFile'] as String?,
        offsetMs: finiteOr(j['offsetMs'], 0, min: -2000, max: 2000),
        playCount: intOr(j['playCount'], 0, min: 0),
        lastPlayedAt: DateTime.tryParse(j['lastPlayedAt'] as String? ?? '')?.toLocal(),
        status: AnalysisStatus.values.asNameMap()[j['status']] ?? AnalysisStatus.pending,
        // Everything that draws it reads three bands per column.
        fingerprint: [
          for (final c in j['fingerprint'] as List? ?? const [])
            if (c is List && c.length >= 3) [for (final v in c.take(3)) finiteOr(v, 0, min: 0, max: 1)],
        ],
        isDemo: j['isDemo'] as bool? ?? false,
        previewMs: finiteOrNull(j['previewMs'], min: 0, max: maxSongMs),
        favorite: j['favorite'] as bool? ?? false,
      );
}

/// Library index entry for one difficulty file.
class BeatmapSummary {
  const BeatmapSummary({
    required this.id,
    required this.songId,
    required this.mode,
    required this.name,
    required this.stars,
    required this.preset,
    required this.edited,
    required this.objectCount,
    required this.createdAt,
    required this.lanes,
    this.origin,
  });

  final String id;
  final String songId;
  final GameMode mode;
  final String name;
  final double stars;
  final DifficultyPreset preset;
  final bool edited;
  final int objectCount;
  final DateTime createdAt;
  final int lanes;

  /// "osu" for converted osu! difficulties.
  final String? origin;

  Map<String, dynamic> toJson() => {
        'id': id,
        'songId': songId,
        'mode': mode.name,
        'name': name,
        'stars': stars,
        'preset': preset.name,
        'edited': edited,
        'objectCount': objectCount,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'lanes': lanes,
        if (origin != null) 'origin': origin,
      };

  factory BeatmapSummary.fromJson(Map<String, dynamic> j) => BeatmapSummary(
        id: j['id'] as String,
        songId: j['songId'] as String,
        mode: GameMode.values.asNameMap()[j['mode']] ?? GameMode.tiles,
        name: j['name'] as String? ?? '',
        stars: finiteOr(j['stars'], 0, min: 0, max: 1000),
        preset: DifficultyPreset.values.asNameMap()[j['preset']] ?? DifficultyPreset.custom,
        edited: j['edited'] as bool? ?? false,
        objectCount: (j['objectCount'] as num?)?.toInt() ?? 0,
        createdAt: DateTime.tryParse(j['createdAt'] as String? ?? '')?.toLocal() ?? DateTime.now(),
        lanes: intOr(j['lanes'], 4, min: 1, max: 10),
        origin: j['origin'] as String?,
      );
}
