import 'dart:convert';
import 'dart:io';

import 'package:digital_signage/services/windows_configuration.dart';
import 'package:digital_signage/services/windows_device_control.dart';
import 'package:digital_signage/utils/configuration_policy.dart';
import 'package:digital_signage/utils/globle_variable.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeDevice implements WindowsDeviceControl {
  bool? mute;
  int? volume;
  int deviceVolume = 50;
  bool? backlightResult; // null = no WMI provider
  int? backlight;
  final power = <bool>[];
  int reboots = 0;
  bool rebootOk = true;
  int restarts = 0;
  bool launch = false;
  String? network = 'wired';
  bool failMute = false;

  @override
  Future<bool> setMute(bool m) async {
    if (failMute) return false;
    mute = m;
    return true;
  }

  @override
  Future<bool> setVolume(int p) async {
    volume = p;
    deviceVolume = p;
    return true;
  }

  @override
  Future<int?> readVolume() async => deviceVolume;

  @override
  Future<bool?> setBacklight(int p) async {
    if (backlightResult == true) backlight = p;
    return backlightResult;
  }

  @override
  Future<int?> readBacklight() async => backlight;

  @override
  Future<void> setDisplayPower(bool on) async => power.add(on);

  /// Null (unknown) by default, as before: the display is powered off.
  Duration? idle;

  @override
  Future<Duration?> idleTime() async => idle;

  @override
  Future<bool> reboot() async {
    reboots++;
    return rebootOk;
  }

  @override
  Future<void> restartApp() async => restarts++;

  @override
  Future<bool> setLaunchOnBoot(bool enabled) async => launch = enabled;

  @override
  Future<String?> networkType() async => network;
}

final _png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('schedule windows (Android ScheduleWindow rules)', () {
    // 2026-12-07 is a Monday.
    DateTime at(int day, int h, int m) => DateTime(2026, 12, day, h, m);
    final weekdays = [
      {'days': ['0111110'], 'from': '09:00', 'to': '17:00'}
    ];

    test('inside and outside a weekday range; end is exclusive', () {
      final r = parseScheduleRanges(weekdays);
      expect(isInsideAnyRange(r, at(7, 9, 0)), isTrue);
      expect(isInsideAnyRange(r, at(7, 16, 59)), isTrue);
      expect(isInsideAnyRange(r, at(7, 17, 0)), isFalse);
      expect(isInsideAnyRange(r, at(7, 8, 59)), isFalse);
      // Sunday 6 Dec is not ticked.
      expect(isInsideAnyRange(r, at(6, 12, 0)), isFalse);
    });

    test('overnight range belongs to the day it starts on', () {
      // Friday only, 22:00-06:00.
      final r = parseScheduleRanges([
        {'days': '0000010', 'from': '22:00', 'to': '06:00'}
      ]);
      expect(isInsideAnyRange(r, at(11, 23, 0)), isTrue); // Fri night
      expect(isInsideAnyRange(r, at(12, 3, 0)), isTrue); // Sat early
      expect(isInsideAnyRange(r, at(12, 23, 0)), isFalse); // Sat night
      expect(isInsideAnyRange(r, at(11, 3, 0)), isFalse); // Fri early (Thu not ticked)
    });

    test('from == to is the whole day; 24:00 is end of day', () {
      expect(
          isInsideAnyRange(
              parseScheduleRanges([
                {'days': ['1111111'], 'from': '08:00', 'to': '08:00'}
              ]),
              at(7, 3, 0)),
          isTrue);
      expect(
          isInsideAnyRange(
              parseScheduleRanges([
                {'days': ['1111111'], 'from': '20:00', 'to': '24:00'}
              ]),
              at(7, 23, 59)),
          isTrue);
    });

    test('malformed and day-less rows are dropped', () {
      expect(
          parseScheduleRanges([
            {'days': ['0000000'], 'from': '09:00', 'to': '17:00'},
            {'days': ['01'], 'from': '09:00', 'to': '17:00'},
            {'days': ['1111111'], 'from': '9am', 'to': '17:00'},
            'junk',
          ]),
          isEmpty);
    });

    test('next start looks ahead across days', () {
      final r = parseScheduleRanges(weekdays);
      expect(nextScheduleStart(r, at(7, 18, 0)), DateTime(2026, 12, 8, 9, 0));
      expect(nextScheduleStart(r, at(7, 7, 0)), DateTime(2026, 12, 7, 9, 0));
      // Friday evening -> Monday.
      expect(nextScheduleStart(r, at(11, 18, 0)), DateTime(2026, 12, 14, 9, 0));
      expect(opensAtText(DateTime(2026, 12, 14, 9, 0), at(11, 18, 0)),
          'Opens on Monday at 09:00');
      expect(opensAtText(DateTime(2026, 12, 8, 9, 0), at(7, 18, 0)),
          'Opens tomorrow at 09:00');
    });
  });

  group('working hours (Android WorkingHours.evaluate)', () {
    final now = DateTime(2026, 12, 7, 20, 0); // Monday 20:00
    Map schedule(Map off, {String type = 'custom'}) => {
          'type': type,
          'schedule': [
            {'days': ['0111110'], 'from': '09:00', 'to': '17:00'}
          ],
          'off_hours': off,
        };

    test('always, absent, and empty custom stay open', () {
      expect(evaluateWorkingHours(null, now).open, isTrue);
      expect(
          evaluateWorkingHours(schedule({}, type: 'always'), now).open, isTrue);
      expect(
          evaluateWorkingHours(
              {'type': 'custom', 'schedule': [], 'off_hours': {}}, now).open,
          isTrue);
    });

    test('closed modes, with fallbacks to black', () {
      expect(evaluateWorkingHours(schedule({}), now).mode, 'black_screen');
      expect(evaluateWorkingHours(schedule({'mode': 'bogus'}), now).mode,
          'black_screen');
      expect(evaluateWorkingHours(schedule({'mode': 'display_off'}), now).mode,
          'display_off');
      expect(evaluateWorkingHours(schedule({'mode': 'continue'}), now).open,
          isTrue);
      expect(evaluateWorkingHours(schedule({'mode': 'message'}), now).mode,
          'black_screen');
      final message = evaluateWorkingHours(
          schedule({'mode': 'message', 'message': ' Closed '}), now);
      expect(message.mode, 'message');
      expect(message.message, 'Closed');
      expect(message.opensAt, DateTime(2026, 12, 8, 9, 0));
      expect(evaluateWorkingHours(schedule({'mode': 'content'}), now).mode,
          'black_screen');
      final content = evaluateWorkingHours(
          schedule({
            'mode': 'content',
            'content': {'url': 'https://x/y.mp4', 'kind': 'video'}
          }),
          now);
      expect(content.mode, 'content');
      expect(content.contentUrl, 'https://x/y.mp4');
    });

    test('legacy document without type: ranges mean custom', () {
      final legacy = {
        'schedule': [
          {'days': ['0111110'], 'from': '09:00', 'to': '17:00'}
        ]
      };
      expect(evaluateWorkingHours(legacy, now).open, isFalse);
    });
  });

  group('brightness, reboot and download policy', () {
    test('scheduled brightness uses the matching range, else the default', () {
      final b = {
        'mode': 'schedule',
        'value': 80,
        'schedule': [
          {'from': '22:00', 'to': '06:00', 'value': 20}
        ]
      };
      expect(brightnessFor(b, DateTime(2026, 12, 7, 23)), 20);
      expect(brightnessFor(b, DateTime(2026, 12, 7, 5)), 20);
      expect(brightnessFor(b, DateTime(2026, 12, 7, 12)), 80);
      expect(brightnessFor({'mode': 'manual'}, DateTime(2026)), isNull);
      expect(brightnessFor({'mode': 'manual', 'value': 140}, DateTime(2026)),
          100);
    });

    test('reboot is due only on its day and minute', () {
      final monday = DateTime(2026, 12, 7, 3, 0);
      expect(rebootDue({'day': 'daily', 'time': '03:00'}, monday), isTrue);
      expect(rebootDue({'day': 'monday', 'time': '03:00'}, monday), isTrue);
      expect(rebootDue({'day': 'tuesday', 'time': '03:00'}, monday), isFalse);
      expect(rebootDue({'day': 'daily', 'time': '03:01'}, monday), isFalse);
      expect(rebootDue({'day': 'none', 'time': '03:00'}, monday), isFalse);
      expect(rebootDue({'day': 'daily'}, monday), isFalse);
      expect(rebootStamp(monday), '2026-12-07 03:00');
    });

    test('default connectivity never holds a publish; only new downloads wait',
        () {
      final noon = DateTime(2026, 12, 7, 12);
      // What the CMS form sends when nothing is restricted.
      final defaults = {
        'interval': 'realtime',
        'download_restrictions': 'none',
        'data_saving_mode': false,
        'schedule': []
      };
      expect(downloadBlockReasonFor(defaults, noon), isNull);
      expect(downloadBlockReasonFor({'interval': '600'}, noon), isNull);
      expect(
          holdPublishForDownloadPolicy(
              blockReason: downloadBlockReasonFor(defaults, noon),
              allMediaCached: false),
          isFalse);
      final window = {
        ...defaults,
        'schedule': [
          {'days': ['1111111'], 'from': '01:00', 'to': '05:00'}
        ]
      };
      final reason = downloadBlockReasonFor(window, noon);
      expect(reason, isNotNull);
      // Files already on disk: applies now (keeps playing, nothing to fetch).
      expect(
          holdPublishForDownloadPolicy(blockReason: reason, allMediaCached: true),
          isFalse);
      // New files needed: waits; the screen keeps playing what it has.
      expect(
          holdPublishForDownloadPolicy(blockReason: reason, allMediaCached: false),
          isTrue);
    });

    test('download block reasons', () {
      final noon = DateTime(2026, 12, 7, 12);
      expect(downloadBlockReasonFor(null, noon), isNull);
      expect(downloadBlockReasonFor({'data_saving_mode': true}, noon),
          contains('data saving'));
      expect(
          downloadBlockReasonFor({
            'schedule': [
              {'days': ['1111111'], 'from': '01:00', 'to': '05:00'}
            ]
          }, noon),
          contains('download schedule'));
      expect(
          downloadBlockReasonFor({'download_restrictions': 'wifi'}, noon,
              networkType: 'wired'),
          contains('Wi-Fi'));
      expect(
          downloadBlockReasonFor({'download_restrictions': 'wired'}, noon,
              networkType: 'wired'),
          isNull);
      expect(RealWindowsDeviceControl.classifyMediaType('Native 802.11'),
          'wifi');
      expect(RealWindowsDeviceControl.classifyMediaType('802.3'), 'wired');
      expect(RealWindowsDeviceControl.classifyMediaType('Unspecified'),
          'other');
    });
  });

  group('WindowsConfiguration', () {
    late Directory dir;
    late FakeDevice device;
    var now = DateTime(2026, 12, 7, 12, 0);

    WindowsConfiguration make({ConfigurationFetch? fetch}) =>
        WindowsConfiguration(
          device: device,
          clock: () => now,
          storage: () async => dir,
          fetch: fetch ?? (url, max) async => _png,
        );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      dir = await Directory.systemTemp.createTemp('sx_config_test');
      device = FakeDevice();
      now = DateTime(2026, 12, 7, 12, 0);
      screenRotationDegrees.value = 0;
      touchFeedbackEnabled.value = false;
      hideNoCampaignMessages.value = false;
    });
    tearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    Map<String, dynamic> fullForm({int revision = 1}) => {
          'configuration_revision': revision,
          'manual_location': null,
          'launch_on_boot': true,
          'apply_app_updates': true,
          'hide_no_campaign_messages': true,
          'touch_feedback': true,
          'use_html5_webview': false,
          'safe_video_mode': false,
          'disable_transitions': true,
          'mute_audio': false,
          'volume': 40,
          'volume_timeout': 0,
          'screen_rotation': '90',
          'reboot': {'day': 'none'},
          'brightness': {'mode': 'manual', 'timeout': 0, 'schedule': []},
          'logo': {'remove': true},
          'working_schedule': {
            'type': 'always',
            'schedule': [],
            'off_hours': {'mode': 'black_screen'}
          },
          'content_update_interval': {
            'interval': 'realtime',
            'download_restrictions': 'none',
            'data_saving_mode': false,
            'schedule': []
          },
        };

    test('reports every CMS key with an honest status and the revision',
        () async {
      final config = make();
      final ack = await config.apply(fullForm(revision: 3));
      config.close();
      expect(ack['action'], 'settings_applied');
      expect(ack['revision'], 3);
      final results = ack['results'] as Map;
      expect(results.keys.toSet(), windowsConfigurationKeys.toSet());
      for (final entry in results.entries) {
        expect(['applied', 'failed', 'unsupported', 'pending'],
            contains((entry.value as Map)['status']),
            reason: entry.key);
        expect(RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(entry.key), isTrue);
      }
      expect(results.length, lessThanOrEqualTo(40));
      expect(results['volume']['status'], 'applied');
      expect(device.volume, 40);
      expect(device.mute, isFalse);
      expect(device.launch, isTrue);
      expect(screenRotationDegrees.value, 90);
      expect(touchFeedbackEnabled.value, isTrue);
      expect(hideNoCampaignMessages.value, isTrue);
      expect(disableConfiguredTransitions.value, isTrue);
      // The capabilities name the same keys.
      expect((config.capabilities['settings'] as Map).keys.toSet(),
          windowsConfigurationKeys.toSet());
      expect(config.capabilities['schedule_timezone'], 'device-local');
    });

    test('legacy web view is unsupported, failures say failed', () async {
      device.failMute = true;
      final config = make();
      final form = fullForm()
        ..['use_html5_webview'] = true
        ..['mute_audio'] = true;
      final ack = await config.apply(form);
      config.close();
      expect(ack['results']['use_html5_webview']['status'], 'unsupported');
      expect(ack['results']['use_html5_webview']['message'], isNotEmpty);
      expect(ack['results']['mute_audio']['status'], 'failed');
      expect(config.capabilities['settings']['use_html5_webview'],
          'unsupported');
    });

    test('an old or repeated revision is answered without re-applying',
        () async {
      final config = make();
      await config.apply(fullForm(revision: 5));
      device.volume = null;
      final ack = await config.apply(fullForm(revision: 5)..['volume'] = 70);
      config.close();
      expect(device.volume, isNull);
      expect(ack['revision'], 5);
      // A new CMS record (re-pairing, transfer) starts the count again.
      final config2 = make();
      final ack2 = await config2.apply(fullForm(revision: 1)..['volume'] = 70,
          registrationScope: 'prod:new-record');
      config2.close();
      expect(ack2['revision'], 1);
      expect(device.volume, 70);
    });

    test('null scalars are not commands; absent volume leaves the device alone',
        () async {
      final config = make();
      final form = fullForm()..remove('volume');
      form['touch_feedback'] = null;
      final ack = await config.apply(form);
      config.close();
      expect(device.volume, isNull);
      expect((ack['results'] as Map).containsKey('volume'), isFalse);
      expect((ack['results'] as Map).containsKey('touch_feedback'), isFalse);
    });

    test('settings survive a restart (rotation, touch, messages, volume)',
        () async {
      final first = make();
      await first.apply(fullForm(revision: 2)..['screen_rotation'] = '270');
      first.close();
      screenRotationDegrees.value = 0;
      touchFeedbackEnabled.value = false;
      hideNoCampaignMessages.value = false;
      device = FakeDevice();
      final second = make();
      await second.start();
      second.close();
      expect(screenRotationDegrees.value, 270);
      expect(touchFeedbackEnabled.value, isTrue);
      expect(hideNoCampaignMessages.value, isTrue);
      expect(device.volume, 40, reason: 'volume re-applied at start');
      expect(second.revision, 2);
      expect(second.acknowledgement['results']['screen_rotation']['status'],
          'applied');
    });

    test('working schedule closes and display_off powers the display down',
        () async {
      final config = make();
      final form = fullForm()
        ..['working_schedule'] = {
          'type': 'custom',
          'schedule': [
            {'days': ['1111111'], 'from': '09:00', 'to': '17:00'}
          ],
          'off_hours': {'mode': 'display_off'}
        };
      final changes = <WorkingHoursState>[];
      config.onWorkingHoursChanged = changes.add;
      await config.apply(form);
      expect(config.working, isTrue);
      now = DateTime(2026, 12, 7, 18, 0);
      await config.tick();
      expect(config.working, isFalse);
      expect(config.hours.mode, 'display_off');
      expect(device.power.last, isFalse);
      now = DateTime(2026, 12, 8, 9, 0);
      await config.tick();
      config.close();
      expect(config.working, isTrue);
      expect(device.power.last, isTrue);
      expect(changes.map((s) => s.open), [false, true]);
    });

    test('display_off leaves the display on while someone is using the PC',
        () async {
      final config = make();
      await config.apply(fullForm()
        ..['working_schedule'] = {
          'type': 'custom',
          'schedule': [
            {'days': ['1111111'], 'from': '09:00', 'to': '17:00'}
          ],
          'off_hours': {'mode': 'display_off'}
        });
      device.power.clear();

      // Closed, but the mouse moved a minute ago: not powered off.
      device.idle = const Duration(minutes: 1);
      now = DateTime(2026, 12, 7, 18, 0);
      await config.tick();
      expect(config.working, isFalse);
      expect(device.power, isEmpty);

      // Still in use on the next tick: still on.
      device.idle = const Duration(seconds: 20);
      now = DateTime(2026, 12, 7, 18, 1);
      await config.tick();
      expect(device.power, isEmpty);

      // Left alone for 5 minutes: off, and kept off on later ticks.
      device.idle = displayOffIdleGrace;
      now = DateTime(2026, 12, 7, 18, 7);
      await config.tick();
      expect(device.power, [false]);
      device.idle = const Duration(hours: 1);
      now = DateTime(2026, 12, 7, 19, 0);
      await config.tick();
      expect(device.power, [false, false]);

      // Opening time still wakes it.
      now = DateTime(2026, 12, 8, 9, 0);
      await config.tick();
      config.close();
      expect(device.power.last, isTrue);
    });

    test('off-hours content is pending until downloaded, then applied',
        () async {
      final reports = <Map<String, dynamic>>[];
      final config = make();
      config.report = (ack) async => reports.add(jsonDecode(jsonEncode(ack)));
      final form = fullForm()
        ..['working_schedule'] = {
          'type': 'custom',
          'schedule': [
            {'days': ['1111111'], 'from': '09:00', 'to': '17:00'}
          ],
          'off_hours': {
            'mode': 'content',
            'content': {'url': 'https://cdn.example/a.png', 'kind': 'image'}
          }
        };
      final ack = await config.apply(form);
      expect(ack['results']['working_schedule']['status'], 'pending');
      // Wait for the download and the file write, not a fixed 200 ms: on a
      // busy machine they took longer and the check ran too early.
      await _until(() => config.offHoursMediaPath != null &&
          reports.isNotEmpty &&
          reports.last['results']['working_schedule']['status'] == 'applied');
      config.close();
      expect(config.offHoursMediaPath, isNotNull);
      expect(config.offHoursVideo, isFalse);
      expect(reports.last['results']['working_schedule']['status'], 'applied');
    });

    test('off-hours content that cannot be fetched is reported failed',
        () async {
      final reports = <Map<String, dynamic>>[];
      final config = make(fetch: (url, max) async => throw StateError('HTTP 404'));
      config.report = (ack) async => reports.add(jsonDecode(jsonEncode(ack)));
      await config.apply(fullForm()
        ..['working_schedule'] = {
          'type': 'custom',
          'schedule': [
            {'days': ['1111111'], 'from': '09:00', 'to': '17:00'}
          ],
          'off_hours': {
            'mode': 'content',
            'content': {'url': 'https://cdn.example/a.mp4'}
          }
        });
      await _until(() =>
          reports.isNotEmpty &&
          reports.last['results']['working_schedule']['status'] == 'failed');
      config.close();
      expect(reports.last['results']['working_schedule']['status'], 'failed');
      expect(config.offHoursMediaPath, isNull);
    });

    test('brightness: software dimming without WMI, backlight with it',
        () async {
      final config = make();
      final ack = await config.apply(fullForm()
        ..['brightness'] = {'mode': 'manual', 'value': 60, 'timeout': 0});
      config.close();
      expect(config.brightnessKind, 'software');
      expect(config.softwareBrightness, 60);
      expect(ack['results']['brightness']['message'], contains('software'));

      device.backlightResult = true;
      final panel = make();
      await panel.apply(fullForm(revision: 2)
        ..['brightness'] = {'mode': 'manual', 'value': 30, 'timeout': 5});
      expect(panel.brightnessKind, 'backlight');
      expect(device.backlight, 30);
      expect(panel.softwareBrightness, isNull);
      // A change on the device returns after the timeout.
      device.backlight = 90;
      now = now.add(const Duration(minutes: 1));
      await panel.tick();
      expect(device.backlight, 90);
      now = now.add(const Duration(minutes: 6));
      await panel.tick();
      panel.close();
      expect(device.backlight, 30);
    });

    test(
        'capabilities announce a backlight panel before any brightness is '
        'set (live run: a laptop panel was announced as software)', () async {
      device.backlight = 3; // WmiMonitorBrightness answers: built-in panel.
      final panel = make();
      await panel.start();
      panel.close();
      expect(panel.capabilities['brightness_kind'], 'backlight');
      expect(panel.softwareBrightness, isNull);

      device.backlight = null; // HDMI/DP monitor: no WMI provider.
      final monitor = make();
      await monitor.start();
      monitor.close();
      expect(monitor.capabilities['brightness_kind'], 'software');

      // The first set still decides: a panel that refuses falls back to
      // software dimming as before.
      device.backlight = 50;
      device.backlightResult = null;
      final refusing = make();
      await refusing.start();
      await refusing.apply(fullForm()
        ..['brightness'] = {'mode': 'manual', 'value': 40, 'timeout': 0});
      refusing.close();
      expect(refusing.brightnessKind, 'software');
      expect(refusing.softwareBrightness, 40);
    });

    test('scheduled brightness follows the clock', () async {
      final config = make();
      await config.apply(fullForm()
        ..['brightness'] = {
          'mode': 'schedule',
          'value': 90,
          'timeout': 0,
          'schedule': [
            {'from': '18:00', 'to': '23:00', 'value': 25}
          ]
        });
      expect(config.softwareBrightness, 90);
      now = DateTime(2026, 12, 7, 19, 0);
      await config.tick();
      config.close();
      expect(config.softwareBrightness, 25);
    });

    test('volume timeout restores the global level after N minutes', () async {
      final config = make();
      await config.apply(fullForm()..['volume_timeout'] = 2);
      device.deviceVolume = 80;
      now = now.add(const Duration(minutes: 1));
      await config.tick();
      expect(device.deviceVolume, 80);
      now = now.add(const Duration(minutes: 2));
      await config.tick();
      config.close();
      expect(device.deviceVolume, 40);
    });

    test('scheduled reboot runs once per due minute, after the uptime guard',
        () async {
      final config = make()..minUptimeBeforeReboot = Duration.zero;
      await config.apply(fullForm()..['reboot'] = {'day': 'monday', 'time': '03:00'});
      now = DateTime(2026, 12, 7, 3, 0);
      await config.tick();
      await config.tick();
      expect(device.reboots, 1);
      now = DateTime(2026, 12, 8, 3, 0); // Tuesday
      await config.tick();
      expect(device.reboots, 1);
      // Windows refuses: the player restarts instead.
      device.rebootOk = false;
      now = DateTime(2026, 12, 14, 3, 0);
      await config.tick();
      config.close();
      expect(device.reboots, 2);
      expect(device.restarts, 1);

      final guarded = make();
      SharedPreferences.setMockInitialValues({});
      await guarded.apply(fullForm()..['reboot'] = {'day': 'daily', 'time': '03:00'});
      now = DateTime(2026, 12, 21, 3, 0);
      await guarded.tick();
      guarded.close();
      expect(device.reboots, 2, reason: 'not in the first five minutes');
    });

    test('download window: blocked outside, callback when it opens', () async {
      final config = make();
      var opened = 0;
      config.onDownloadsAllowed = () => opened++;
      now = DateTime(2026, 12, 7, 12, 0);
      await config.apply(fullForm()
        ..['content_update_interval'] = {
          'interval': '600',
          'download_restrictions': 'none',
          'data_saving_mode': false,
          'schedule': [
            {'days': ['1111111'], 'from': '01:00', 'to': '05:00'}
          ]
        });
      expect(await config.downloadBlockReason(), isNotNull);
      now = DateTime(2026, 12, 8, 1, 30);
      await config.tick();
      config.close();
      expect(await config.downloadBlockReason(), isNull);
      expect(opened, 1);
    });

    test('logo downloads and is removed; a non-image fails', () async {
      final config = make();
      final ack = await config.apply(
          fullForm()..['logo'] = {'url': 'https://cdn.example/l.png', 'remove': false});
      expect(ack['results']['logo']['status'], 'applied');
      expect(config.logoPath, isNotNull);
      expect(File(config.logoPath!).existsSync(), isTrue);
      final removed = await config.apply(fullForm(revision: 2));
      expect(removed['results']['logo']['status'], 'applied');
      expect(config.logoPath, isNull);
      config.close();

      final bad = make(fetch: (url, max) async => utf8.encode('<html>'));
      final failed = await bad.apply(
          fullForm()..['logo'] = {'url': 'https://cdn.example/l.png', 'remove': false},
          registrationScope: 'other');
      bad.close();
      expect(failed['results']['logo']['status'], 'failed');
    });

    test('manual location is used when picked, ignored when cleared', () async {
      final config = make();
      await config.apply(fullForm()
        ..['manual_location'] = {
          'name': 'Austin HQ',
          'latitude': 30.27,
          'longitude': -97.74
        });
      expect(config.manualLocation?.name, 'Austin HQ');
      expect(config.manualLocation?.lat, 30.27);
      await config.apply(fullForm(revision: 2));
      config.close();
      expect(config.manualLocation, isNull);
    });
  });
}

/// Polls [done] until it is true, for at most [timeout]; the test's own
/// expectations then report what went wrong if it never became true.
Future<void> _until(bool Function() done,
    {Duration timeout = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(timeout);
  while (!done() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
