import 'package:flutter_test/flutter_test.dart';
import 'package:rhytmaniac/core/gameplay/circles_session.dart';
import 'package:rhytmaniac/core/gameplay/tiles_session.dart';
import 'package:rhytmaniac/core/import/osu_beatmap.dart';
import 'package:rhytmaniac/core/import/osu_convert.dart';
import 'package:rhytmaniac/core/models/beatmap.dart';
import 'package:rhytmaniac/core/models/difficulty.dart';
import 'package:rhytmaniac/core/models/replay.dart';
import 'package:rhytmaniac/core/models/score.dart';
import 'package:rhytmaniac/core/models/song.dart';
import 'package:rhytmaniac/core/models/timing.dart';
import 'package:rhytmaniac/core/profile_stats.dart';

import 'gameplay_test.dart' show circlesMap, tilesMap, windows;
import 'osu_test.dart' show osu;

/// Values no honest file holds, and results that must not depend on the
/// phone's frame rate or time zone.
void main() {
  group('osu! files', () {
    test('a green line listed before the red line at the same time still counts', () {
      final m = parseOsu(osu(objects: '256,192,1000,1,0\n').replaceFirst('61000,400,3,2,0,60,1,0', '61000,-50,4,2,0,60,0,0\n61000,400,3,2,0,60,1,0'));
      expect(m.redAt(62000).beatLength, 400);
      expect(m.velocityAt(62000), 2);
    });

    test('NaN, Infinity and absurd numbers convert to a playable map', () {
      final text = osu(
        cs: 1e30,
        objects: 'NaN,192,1000,1,0\n'
            '256,Infinity,1200,1,0\n'
            '256,192,1e300,1,0\n'
            '256,192,2000,2,0,B|300:NaN|1e999:200,2000000000,1e308\n'
            '100,100,3000,1,0\n',
      ).replaceFirst('30000,-100', '30000,NaN').replaceFirst('45000,-50', '45000,-1e-300');
      final map = convertOsu(parseOsu(text), songId: 's', id: 'i')!;
      expect(map.circleObjects, isNotEmpty);
      expect(map.starRating.isFinite, isTrue);
      expect(map.difficulty.circleSize.isFinite, isTrue);
      for (final o in map.circleObjects) {
        expect(o.x.isFinite && o.y.isFinite && o.timeMs.isFinite && o.endMs.isFinite, isTrue);
        expect(o.repeats, lessThanOrEqualTo(CircleObject.maxRepeats));
      }
    });
  });

  group('stored maps', () {
    test('notes that cannot be played are left out, the rest is put in order', () {
      final json = tilesMap(const []).toJson();
      json['objects'] = [
        {'type': 'tap', 'timeMs': 900, 'lane': 1},
        {'type': 'tap', 'timeMs': 500, 'lane': 0},
        {'type': 'tap', 'timeMs': 600, 'lane': 9},
        {'type': 'tap', 'timeMs': 600, 'lane': -1},
        {'type': 'tap', 'timeMs': double.infinity, 'lane': 1},
        {'type': 'hold', 'timeMs': 1000, 'lane': 2, 'endTimeMs': 800},
      ];
      final notes = Beatmap.fromJson(json).tileNotes;
      expect(notes.map((n) => n.timeMs), [500, 900, 1000]);
      expect(notes.last.isHold, isFalse);
    });

    test('a slider without a path or length becomes a circle', () {
      final json = circlesMap(const []).toJson();
      json['objects'] = [
        {'type': 'slider', 'timeMs': 500, 'x': .5, 'y': .5, 'endTimeMs': 900},
        {'type': 'slider', 'timeMs': 1000, 'x': .5, 'y': .5, 'endTimeMs': 1000, 'path': [[.5, .5], [.6, .6]]},
        {'type': 'spinner', 'timeMs': 2000, 'x': .5, 'y': .5},
        {'type': 'circle', 'timeMs': 3000, 'x': double.nan, 'y': .5},
      ];
      final objects = Beatmap.fromJson(json).circleObjects;
      expect(objects.map((o) => o.type), everyElement(CircleObjectType.circle));
      expect(objects, hasLength(3));
    });

    test('a zero beat length cannot hang the grid', () {
      final t = TimingPoint.fromJson({'timeMs': 0, 'beatLengthMs': 0, 'meter': 0});
      expect(BeatGrid([t]).lines(0, 1000, 4).length, lessThan(2000));
    });

    test('a fingerprint with short or infinite columns still draws', () {
      final s = Song.fromJson({
        'id': 'x', 'title': 't', 'artist': 'a', 'durationMs': double.infinity, 'bpm': double.nan,
        'addedAt': '2026-01-01T00:00:00Z', 'sourceFile': 's.mp3', 'contentHash': 'h',
        'fingerprint': [[1], [.1, .2, double.infinity], [.1, .2, .3]],
      });
      expect(s.durationMs.isFinite && s.bpm.isFinite, isTrue);
      for (final c in s.fingerprint) {
        expect(c.length, greaterThanOrEqualTo(3));
        expect(c.every((v) => v.isFinite), isTrue);
      }
    });
  });

  test('the streak counts calendar days across clock changes', () {
    // Every day of a year: wherever the tests run, its clock changes are in.
    final days = [for (var i = 0; i < 365; i++) DateTime(2026, 1, 1 + i, 0, 30)];
    final scores = [
      for (final d in days)
        ScoreRecord(
          id: '$d', songId: 's', songHash: 'h', beatmapId: 'b', beatmapName: 'n', mode: GameMode.tiles, stars: 1,
          score: 1, accuracy: 1, maxCombo: 1, counts: const {}, mods: const Mods(), grade: Grade.s, failed: false,
          timestamp: d, durationMs: 1, meanErrorMs: 0, unstableRate: 0, songTitle: '', songArtist: '',
        ),
    ];
    expect(ProfileStats.compute(scores, now: DateTime(2026, 12, 31, 23)).streakDays, 365);
  });

  group('frame rate', () {
    const slider = CircleObject(
      type: CircleObjectType.slider, timeMs: 1000, x: .2, y: .5, comboIndex: 0,
      path: [Point2(.2, .5), Point2(.8, .5)], endTimeMs: 2000, tickMs: 250,
    );

    /// Follows the ball until [liftAt], with frames every [frame] ms.
    CirclesSession follow(double frame, double liftAt) {
      final s = CirclesSession(map: circlesMap(const [slider]), mods: const Mods(), windows: windows);
      final o = s.objects.single;
      final inputs = [
        for (var t = 1000.0; t < liftAt; t += 10) t,
      ];
      s.advance(1000);
      s.pointerDown(1, const Point2(.2, .5), 1000);
      var i = 0;
      var lifted = false;
      for (var t = 1000.0; t < 2600; t += frame) {
        while (i < inputs.length && inputs[i] <= t) {
          s.advance(inputs[i]);
          s.pointerMove(1, o.ballAt(inputs[i]), inputs[i]);
          i++;
        }
        if (!lifted && liftAt <= t) {
          s.advance(liftAt);
          s.pointerUp(1, liftAt);
          lifted = true;
        }
        s.advance(t);
      }
      return s;
    }

    test('a slider let go halfway is judged the same at 30 and 144 fps', () {
      for (final lift in [1300.0, 1503.0, 1807.0, 1960.0]) {
        final slow = follow(33.4, lift), fast = follow(6.94, lift);
        expect(slow.objects.single.tail, fast.objects.single.tail, reason: 'lift at $lift');
        expect(slow.processor.score, fast.processor.score, reason: 'lift at $lift');
      }
    });

    test('health drains the same whatever the frames', () {
      double health(double frame) {
        final s = TilesSession(
          map: tilesMap(const [TileNote(timeMs: 1000, lane: 0), TileNote(timeMs: 9000, lane: 0)]),
          mods: const Mods(), windows: windows,
        );
        s.advance(0);
        s.press(0, 1000);
        for (var t = frame; t < 9000; t += frame) {
          s.advance(t);
        }
        s.advance(9000);
        return s.processor.health;
      }

      expect(health(7), closeTo(health(400), 1e-9));
    });
  });

  test('autoplay clears a spinner too short to spin', () {
    final s = CirclesSession(
      map: circlesMap(const [CircleObject(type: CircleObjectType.spinner, timeMs: 1000, x: .5, y: .5, comboIndex: 0, endTimeMs: 1030)]),
      mods: const Mods(autoplay: true), windows: windows,
    );
    for (var t = 0.0; t < 2000; t += 16) {
      s.advance(t);
    }
    expect(s.complete, isTrue);
    expect(s.processor.counts[Judgment.perfect], 1);
  });

  test('a recorded frame is already what the file will hold', () {
    const raw = ReplayFrame(1234.56789, ReplayAction.down, 1, .123456789, .987654321);
    final q = raw.quantized();
    final r = Replay(scoreId: 'x', beatmapId: 'm', mode: GameMode.circles, mods: const Mods(), player: 'p', createdAt: DateTime(2026), frames: [q]);
    final back = Replay.fromJson(r.toJson()).frames.single;
    expect((back.timeMs, back.x, back.y), (q.timeMs, q.x, q.y));
  });
}
