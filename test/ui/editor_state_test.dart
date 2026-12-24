import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhytmaniac/core/analysis/analyzer.dart';
import 'package:rhytmaniac/core/audio/pcm.dart';
import 'package:rhytmaniac/core/models/beatmap.dart';
import 'package:rhytmaniac/game/fx.dart';
import 'package:rhytmaniac/ui/editor/editor_state.dart';

import '../core/analysis_test.dart' show clickTrack;
import '../core/gameplay_test.dart' show circlesMap;

void main() {
  final analysis = analyzePcm(clickTrack(bpm: 120, offsetMs: 0, seconds: 10), analysisSampleRate);
  const slider = CircleObject(
    type: CircleObjectType.slider, timeMs: 2000, x: .2, y: .5, comboIndex: 0,
    path: [Point2(.2, .5), Point2(.4, .5)], endTimeMs: 2500,
  );
  const circle = CircleObject(type: CircleObjectType.circle, timeMs: 4000, x: .5, y: .5, comboIndex: 1);

  EditorState editor([List<CircleObject> objects = const [slider, circle]]) =>
      EditorState(map: circlesMap(objects), analysis: analysis);

  test('undo after saving a copy stays on the copy', () {
    final ed = editor();
    ed.apply(ed.map.copyWith(circleObjects: const [slider]));
    final edited = ed.map;
    ed.markSaved(edited.copyWith(id: 'copy', name: 'My version', edited: true), edited: edited);
    expect(ed.dirty, isFalse);
    ed.undo();
    expect(ed.map.id, 'copy');
    expect(ed.map.name, 'My version');
    expect(ed.map.circleObjects, hasLength(2));
    expect(ed.dirty, isTrue);
  });

  test('edits made while saving are kept and still unsaved', () {
    final ed = editor();
    final saving = ed.map;
    ed.apply(ed.map.copyWith(circleObjects: const [circle]));
    ed.markSaved(saving.copyWith(id: 'copy'), edited: saving);
    expect(ed.map.circleObjects, hasLength(1));
    expect(ed.map.id, 'copy');
    expect(ed.dirty, isTrue);
  });

  test('placing on a slider moves all of it', () {
    final ed = editor();
    ed.seek(ed.snap(2000));
    ed.apply(ed.map.copyWith(circleObjects: [slider.copyWith(timeMs: ed.timeMs, endTimeMs: ed.timeMs + 500), circle]));
    ed.addCircle(const Point2(.3, .7));
    final moved = ed.map.circleObjects.first;
    expect(moved.isSlider, isTrue);
    expect(moved.path!.first.x, closeTo(moved.x, 1e-9));
    expect(moved.path!.first.y, closeTo(moved.y, 1e-9));
    expect(moved.path!.last.x - moved.path!.first.x, closeTo(.2, 1e-9));
  });

  test('gestures count towards the undo limit', () {
    final ed = editor();
    for (var i = 0; i < 500; i++) {
      ed.beginGesture();
    }
    var steps = 0;
    while (ed.canUndo) {
      ed.undo();
      steps++;
    }
    expect(steps, 200);
  });

  testWidgets('text just drawn survives a full cache', (tester) async {
    final cache = TextCache(capacity: 4);
    final first = cache.body('0', 12, Colors.white);
    for (var i = 1; i < 4; i++) {
      cache.body('$i', 12, Colors.white);
    }
    cache.body('0', 12, Colors.white); // used again
    cache.body('4', 12, Colors.white); // pushes out '1', not '0'
    expect(first.debugDisposed, isFalse);
    expect(identical(cache.body('0', 12, Colors.white), first), isTrue);
    cache.dispose();
  });
}
