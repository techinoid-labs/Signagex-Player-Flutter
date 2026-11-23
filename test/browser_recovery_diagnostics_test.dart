import 'dart:convert';

import 'package:digital_signage/services/browser_recovery_diagnostics.dart';
import 'package:digital_signage/services/linux_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const url = 'https://user:PRIVATE_PASSWORD@api.signagex.ai/v1/'
      'web-app-instance-offline/5b2be802-be9e-4e71-91c7-101701cf8ddb'
      '?token=PRIVATE_KEY#PRIVATE_FRAGMENT';
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
      'keeps content identity without credentials, query, fragment or arbitrary paths',
      () {
    final identity = BrowserRecoveryDiagnostics.contentIdentity(url);
    expect(identity['content_instance_id'],
        '5b2be802-be9e-4e71-91c7-101701cf8ddb');
    expect(identity['content_host'], 'api.signagex.ai');
    expect(jsonEncode(identity), isNot(contains('PRIVATE')));
    expect(
        BrowserRecoveryDiagnostics.contentIdentity(
            'file:///private/customer.txt'),
        {'content_kind': 'other'});
    final generic = BrowserRecoveryDiagnostics.contentIdentity(
        'https://user:pass@example.com/private/card-number?key=secret');
    expect(
        generic, {'content_kind': 'web_page', 'content_host': 'example.com'});
  });

  test(
      'preserves correlated incident details offline and locally after transport flush',
      () async {
    final local = <Map<String, dynamic>>[];
    final logs = BrowserRecoveryDiagnostics(local: (line) async {
      local.add(jsonDecode(line) as Map<String, dynamic>);
    });
    Future<void> report(String event,
            {bool stalled = false, bool recovered = false}) =>
        logs.report(
            event: event,
            message: 'Browser test event',
            level: 'warning',
            url: url,
            browserGeneration: 2,
            now: 90000,
            health: {
              'last_missed_stage': 'native_paint',
              'recovery_attempts': 1
            },
            stalled: stalled,
            recovered: recovered);
    await report('reload_requested', stalled: true);
    await report('recreate_requested', stalled: true);
    await report('browser_responding', recovered: true);
    await report('reload_requested', stalled: true);
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getStringList('linux_event_spool')!;
    expect(stored.length, 4);
    final rows =
        stored.map((s) => jsonDecode(s) as Map<String, dynamic>).toList();
    final incident = rows.first['details']['incident_id'];
    expect(rows[1]['details']['incident_id'], incident);
    expect(rows[2]['details']['incident_id'], incident);
    expect(rows[3]['details']['incident_id'], isNot(incident));
    expect(rows.map((r) => r['event_id']).toSet().length, 4);
    expect(rows.first['incident_type'], 'browser_responsiveness');
    expect(rows.first['details']['last_missed_stage'], 'native_paint');
    expect(rows.first['details']['browser_generation'], 2);
    expect(rows.first['app_version'], isNotNull);
    expect(rows.first['process_id'], isNotNull);
    for (final row in rows) {
      final text = row['log'] as String;
      expect(text.length, lessThanOrEqualTo(1000));
      final summary = jsonDecode(text.split(' | BrowserRecovery ').last) as Map;
      expect(summary['id'], row['event_id']);
      expect(summary['incident'], row['details']['incident_id']);
      expect(summary['content'], '5b2be802-be9e-4e71-91c7-101701cf8ddb');
      expect(summary['stage'], 'native_paint');
    }
    expect(stored.join(), isNot(contains('PRIVATE')));
    expect(jsonEncode(local), isNot(contains('PRIVATE')));
    final published = <String>[];
    await LinuxDiagnostics.instance.flush(published.add);
    expect(published.length, 4);
    expect(prefs.getStringList('linux_event_spool'), isEmpty);
    expect(
        local.length, 4); // Transport does not delete the rotating local log.
  });

  test('local and queue sinks are independent when either write fails',
      () async {
    var localCalls = 0;
    var queueCalls = 0;
    Future<void> report(BrowserRecoveryDiagnostics logs) => logs.report(
        event: 'reload_requested',
        message: 'Test',
        level: 'warning',
        url: url,
        browserGeneration: 1,
        now: 90000,
        health: {});
    await report(BrowserRecoveryDiagnostics(
        queue: (_, __, ___, ____) async => throw StateError('offline'),
        local: (_) async {
          localCalls++;
        }));
    await report(BrowserRecoveryDiagnostics(
        queue: (_, __, ___, ____) async {
          queueCalls++;
        },
        local: (_) async => throw StateError('disk unavailable')));
    expect(localCalls, 1);
    expect(queueCalls, 1);
  });

  test('periodic samples are bounded to one every five minutes', () async {
    final rows = <Map<String, Object?>>[];
    final logs = BrowserRecoveryDiagnostics(
        queue: (_, __, ___, details) async {
          rows.add(details);
        },
        local: (_) async {});
    for (final now in [0, 5000, 15000, 299999, 300000]) {
      await logs.sample(
          url: url,
          browserGeneration: 1,
          now: now,
          health: {},
          monitoring: now < 300000);
    }
    expect(rows.length, 2);
    expect(rows[0]['monitoring'], isTrue);
    expect(rows[1]['monitoring'], isFalse);
  });
}
