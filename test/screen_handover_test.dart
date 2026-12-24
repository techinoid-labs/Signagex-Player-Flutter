import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/services/screen_handover.dart';

Future<ui.Image> _picture() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 4, 4), Paint()..color = const Color(0xFF336699));
  return recorder.endRecording().toImage(4, 4);
}

void main() {
  late ScreenHandover handover;

  Future<void> pumpSurface(WidgetTester tester) => tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ScreenHandoverSurface(handover: handover, child: const ColoredBox(color: Color(0xFF000000))),
        ),
      );

  Future<void> hold(WidgetTester tester) async {
    final image = await tester.runAsync(_picture);
    handover.capture = () async => image!.clone();
    await handover.hold();
    await tester.pump();
  }

  setUp(() => handover = ScreenHandover());

  testWidgets('holds the old picture over new content and lets it go after the settle time when no page loads',
      (tester) async {
    await pumpSurface(tester);
    await hold(tester);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pump(handover.settle - const Duration(milliseconds: 10));
    expect(handover.fading, isFalse);
    await tester.pump(const Duration(milliseconds: 20));
    expect(handover.fading, isTrue);
    await tester.pump(handover.fade);
    await tester.pump();
    expect(handover.image, isNull);
    expect(find.byType(RawImage), findsNothing);
  });

  testWidgets('waits for every web page that started meanwhile', (tester) async {
    await pumpSurface(tester);
    await hold(tester);
    final a = handover.waitFor();
    final b = handover.waitFor();
    await tester.pump(const Duration(seconds: 2));
    expect(handover.fading, isFalse);
    handover.done(a);
    await tester.pump();
    expect(handover.fading, isFalse);
    handover.done(b);
    await tester.pump();
    expect(handover.fading, isTrue);
    await tester.pump(handover.fade);
  });

  testWidgets('never holds longer than the limit, even if a page never loads', (tester) async {
    await pumpSurface(tester);
    await hold(tester);
    handover.waitFor();
    await tester.pump(handover.maxHold - const Duration(milliseconds: 10));
    expect(handover.fading, isFalse);
    await tester.pump(const Duration(milliseconds: 20));
    expect(handover.fading, isTrue);
    await tester.pump(handover.fade);
    expect(handover.image, isNull);
  });

  testWidgets('a real download lets the picture go at once', (tester) async {
    await pumpSurface(tester);
    await hold(tester);
    handover.waitFor();
    handover.release();
    expect(handover.fading, isTrue);
    await tester.pump(handover.fade);
    expect(handover.image, isNull);
  });

  testWidgets('a page from an earlier hold does not count for a newer one', (tester) async {
    await pumpSurface(tester);
    await hold(tester);
    final old = handover.waitFor();
    await hold(tester);
    final fresh = handover.waitFor();
    await tester.pump(handover.settle);
    handover.done(old);
    await tester.pump();
    expect(handover.fading, isFalse);
    handover.done(fresh);
    await tester.pump();
    expect(handover.fading, isTrue);
    await tester.pump(handover.fade);
  });

  testWidgets('nothing is held when the capture fails, and pages then do not wait', (tester) async {
    await pumpSurface(tester);
    handover.capture = () async => null;
    await handover.hold();
    await tester.pump();
    expect(handover.image, isNull);
    expect(handover.waitFor(), isNull);
    expect(find.byType(RawImage), findsNothing);
  });
}
