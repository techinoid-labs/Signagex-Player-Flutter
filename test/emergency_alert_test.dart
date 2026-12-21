import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/services/emergency_alert.dart';
import 'package:digital_signage/services/linux_configuration.dart';
import 'package:digital_signage/services/player_attributes.dart';
import 'package:digital_signage/widgets/emergency_alert_scene.dart';
import 'package:digital_signage/widgets/emergency_alert_surface.dart';
import 'package:shared_preferences/shared_preferences.dart';

final now = DateTime.utc(2026, 12, 21, 18, 0);

Map<String, Object> tornado({Object active = true, String? ends, bool test = false}) => {
      'alert_active': active,
      'alert_level': 4,
      'alert_event': 'Tornado Warning',
      'alert_severity': 'Extreme',
      'alert_text': 'Take shelter now in an interior room on the lowest floor.',
      'alert_details': 'A tornado was seen near Pflugerville moving east at 25 mph.',
      'alert_area': 'Travis, TX',
      'alert_source': 'NWS Austin/San Antonio TX',
      'alert_ends': ends ?? now.add(const Duration(hours: 1)).toIso8601String(),
      'alert_is_test': test,
      'alert_count': 1,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('EmergencyAlert.fromAttributes', () {
    test('reads the plugin values', () {
      final a = EmergencyAlert.fromAttributes(tornado(), now)!;
      expect(a.event, 'Tornado Warning');
      expect(a.level, 4);
      expect(a.badge, 'EXTREME');
      expect(a.instruction, startsWith('Take shelter'));
      expect(a.details, startsWith('A tornado'));
      expect(a.sourceText, 'National Weather Service');
      expect(a.scene, AlertScene.storm);
      expect(a.color, const Color(0xFFB91C1C));
    });

    test('nothing when no alert is active', () {
      expect(EmergencyAlert.fromAttributes(tornado(active: false), now), isNull);
      expect(EmergencyAlert.fromAttributes({}, now), isNull);
      expect(EmergencyAlert.fromAttributes(tornado(active: 'true'), now), isNotNull);
    });

    test('an alert past its end time is never shown, even if the plugin could not clear it', () {
      final ended = tornado(ends: now.subtract(const Duration(minutes: 1)).toIso8601String());
      expect(EmergencyAlert.fromAttributes(ended, now), isNull);
      expect(EmergencyAlert.fromAttributes(tornado(ends: ''), now)?.untilText(now), 'Until further notice');
    });

    test('picks a picture by alert type, none for others', () {
      EmergencyAlert of(String event) => EmergencyAlert.fromAttributes({...tornado(), 'alert_event': event}, now)!;
      expect(of('Flash Flood Warning').scene, AlertScene.flood);
      expect(of('Severe Thunderstorm Warning').scene, AlertScene.storm);
      expect(of('Winter Storm Warning').scene, AlertScene.winter);
      expect(of('Ice Storm Warning').scene, AlertScene.winter);
      expect(of('Excessive Heat Warning').scene, AlertScene.heat);
      expect(of('Civil Emergency Message').scene, isNull);
      expect(of('Law Enforcement Warning').scene, isNull);
    });

    test('a test alert is marked and drawn as a test', () {
      final a = EmergencyAlert.fromAttributes(tornado(test: true), now)!;
      expect(a.badge, 'TEST');
      expect(a.scene, AlertScene.test);
      expect(a.sourceText, 'SignageX');
    });

    test('colour follows severity', () {
      EmergencyAlert lvl(int l) => EmergencyAlert.fromAttributes({...tornado(), 'alert_level': l}, now)!;
      expect(lvl(3).color, const Color(0xFFC2410C));
      expect(lvl(2).color, const Color(0xFFB45309));
    });
  });

  test('the instruction gets smaller when it is long, never past the minimum', () {
    const detail = TextStyle(fontSize: 17);
    double fit(String text) => fitInstructionSize(
          instruction: text,
          details: '',
          width: 500,
          height: 280,
          labelHeight: 26,
          detailStyle: detail,
          gap: 12,
          maxSize: 46,
          minSize: 18,
        );
    expect(fit('Take shelter now.'), 46);
    final long = fit(List.filled(40, 'Take shelter now in an interior room.').join(' '));
    expect(long, lessThan(46));
    expect(long, greaterThanOrEqualTo(18));
  });

  group('EmergencyAlertSurface', () {
    final attrs = PlayerAttributes.instance;
    tearDown(attrs.clear);

    Future<List<bool>> pump(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final changes = <bool>[];
      await tester.pumpWidget(MaterialApp(
        home: EmergencyAlertSurface(
          clock: () => now,
          onShowingChanged: changes.add,
          child: const Center(child: Text('Rider news')),
        ),
      ));
      await tester.pump();
      return changes;
    }

    testWidgets('shows an alert over the content and takes it away when it ends', (tester) async {
      final changes = await pump(tester, const Size(1920, 1080));
      expect(find.text('Tornado Warning'), findsNothing);

      attrs.setFromPlugin('plugin-1', tornado());
      await tester.pump();
      expect(find.text('Tornado Warning'), findsOneWidget);
      expect(find.text('WHAT TO DO'), findsOneWidget);
      expect(find.text('National Weather Service'), findsOneWidget);
      expect(find.byType(EmergencyAlertScene), findsOneWidget);
      // The content keeps running underneath.
      expect(find.text('Rider news'), findsOneWidget);
      expect(changes, [true]);

      attrs.setFromPlugin('plugin-1', {'alert_active': false});
      await tester.pump();
      expect(find.text('Tornado Warning'), findsNothing);
      expect(changes, [true, false]);
    });

    testWidgets('portrait screens and alerts with no picture lay out without overflow', (tester) async {
      await pump(tester, const Size(1080, 1920));
      attrs.setFromPlugin('plugin-1', tornado());
      await tester.pump();
      expect(find.text('Tornado Warning'), findsOneWidget);
      expect(tester.takeException(), isNull);

      attrs.setFromPlugin('plugin-1', {'alert_event': 'Civil Emergency Message', 'alert_text': List.filled(30, 'Avoid the area.').join(' ')});
      await tester.pump();
      expect(find.byType(EmergencyAlertScene), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a test alert says it is a test', (tester) async {
      await pump(tester, const Size(1280, 720));
      attrs.setFromPlugin('plugin-1', tornado(test: true));
      await tester.pump();
      expect(find.text('TEST'), findsOneWidget);
      expect(find.text('Ends by itself'), findsOneWidget);
    });
  });

  group('alert mute', () {
    late List<List<String>> calls;
    late LinuxConfiguration config;
    setUpAll(() => LinuxConfiguration.debugWaylandOverride = false);
    tearDownAll(() => LinuxConfiguration.debugWaylandOverride = null);
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      calls = [];
      config = LinuxConfiguration(command: (exe, args) async {
        calls.add([exe, ...args]);
        if (exe == 'wpctl' && args.first == 'get-volume') return 'Volume: 0.40';
        return '';
      });
    });
    tearDown(() => config.close());

    test('mutes while an alert shows, then gives back what the settings want', () async {
      await config.setAlertMute(true);
      expect(calls.last, ['wpctl', 'set-mute', '@DEFAULT_AUDIO_SINK@', '1']);
      await config.setAlertMute(false);
      expect(calls.last, ['wpctl', 'set-mute', '@DEFAULT_AUDIO_SINK@', '0']);
    });

    test('a screen muted by its settings stays muted after the alert', () async {
      await config.apply({'configuration_revision': 1, 'mute_audio': true});
      await config.setAlertMute(true);
      calls.clear();
      // The settings change while the alert shows: no unmute under the alert.
      await config.apply({'configuration_revision': 2, 'mute_audio': false});
      expect(calls.where((c) => c.length > 1 && c[1] == 'set-mute' && c.last == '0'), isEmpty);
      await config.setAlertMute(false);
      expect(calls.last, ['wpctl', 'set-mute', '@DEFAULT_AUDIO_SINK@', '0']);
    });
  });
}
