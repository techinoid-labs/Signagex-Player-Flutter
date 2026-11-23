import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/utils/browser_recovery_policy.dart';

void main() {
  test('script responses alone cannot mask missing native paints', () {
    final policy = BrowserRecoveryPolicy('abc');
    for (var now = 0; now < 90000; now += 15000) {
      final probe = policy.tick(now, enabled: true)!;
      expect(policy.scriptResponded(probe.token!, now + 20), isTrue);
      expect(policy.scriptResponded('stale', now + 20), isFalse);
      expect(policy.diagnostics(now + 30)['last_script_latency_ms'], 20);
    }
    expect(policy.tick(90000, enabled: true)!.action,
        BrowserRecoveryAction.reload);
    final details = policy.diagnostics(90000);
    expect(details['last_missed_stage'], 'native_paint');
    expect(details['last_recovery_missed_probes'], 3);
    expect(details['last_response_age_ms'], isNull);
  });

  test('static pages remain healthy when fresh paint probes respond', () {
    final policy = BrowserRecoveryPolicy('abc');
    for (var now = 0; now < 7200000; now += 15000) {
      final check = policy.tick(now, enabled: true)!;
      expect(check.action, BrowserRecoveryAction.probe);
      expect(policy.acknowledge(check.token!, now + 1), isTrue);
    }
  });

  test('load grace and three missed probes precede reload; then recreate', () {
    final policy = BrowserRecoveryPolicy('abc');
    BrowserRecoveryCheck tick(int now) => policy.tick(now, enabled: true)!;
    for (var now = 0; now < 90000; now += 15000) {
      expect(tick(now).action, BrowserRecoveryAction.probe);
    }
    expect(tick(90000).action, BrowserRecoveryAction.reload);
    policy.loaded(90000); // A load event alone is not proven recovery.
    for (var now = 90000; now < 180000; now += 15000) {
      expect(tick(now).action, BrowserRecoveryAction.probe);
    }
    expect(tick(180000).action, BrowserRecoveryAction.recreate);
    policy.loaded(180000);
    for (var now = 180000; now < 330000; now += 15000) {
      expect(tick(now).action, BrowserRecoveryAction.probe);
    }
    expect(tick(330000).action, BrowserRecoveryAction.recreate);
  });

  test('old document and late acknowledgements cannot mask a stall', () {
    final policy = BrowserRecoveryPolicy('abc');
    final first = policy.tick(0, enabled: true)!;
    policy.loaded(1000);
    final current = policy.tick(1000, enabled: true)!;
    expect(policy.acknowledge(first.token!, 1001), isFalse);
    expect(policy.acknowledge('other-browser', 1001), isFalse);
    expect(policy.acknowledge(current.token!, 1001), isTrue);
    expect(policy.acknowledge(current.token!, 1002), isFalse);
  });

  test('kiosk/background suspension clears misses and grants resume grace', () {
    final policy = BrowserRecoveryPolicy('abc');
    for (var now = 0; now < 90000; now += 15000) {
      policy.tick(now, enabled: true);
    }
    expect(policy.tick(90000, enabled: false), isNull);
    expect(policy.tick(600000, enabled: false), isNull);
    for (var now = 600000; now < 690000; now += 15000) {
      expect(
          policy.tick(now, enabled: true)!.action, BrowserRecoveryAction.probe);
    }
    expect(policy.tick(690000, enabled: true)!.action,
        BrowserRecoveryAction.reload);
  });

  test('five minutes of actual responses resets recovery escalation', () {
    final policy = BrowserRecoveryPolicy('abc');
    for (var now = 0; now < 90000; now += 15000) {
      policy.tick(now, enabled: true);
    }
    expect(policy.tick(90000, enabled: true)!.action,
        BrowserRecoveryAction.reload);
    for (var now = 90000; now <= 390000; now += 15000) {
      final check = policy.tick(now, enabled: true)!;
      expect(check.action, BrowserRecoveryAction.probe);
      expect(policy.acknowledge(check.token!, now), isTrue);
    }
    for (var now = 405000; now < 450000; now += 15000) {
      expect(
          policy.tick(now, enabled: true)!.action, BrowserRecoveryAction.probe);
    }
    expect(policy.tick(450000, enabled: true)!.action,
        BrowserRecoveryAction.reload);
  });

  test('never issues overlapping requests before the response deadline', () {
    final policy = BrowserRecoveryPolicy('abc');
    final check = policy.tick(0, enabled: true)!;
    expect(policy.tick(5000, enabled: true), isNull);
    expect(policy.tick(10000, enabled: true), isNull);
    expect(policy.acknowledge(check.token!, 10001), isTrue);
    expect(policy.tick(10002, enabled: true), isNull);
    expect(
        policy.tick(15000, enabled: true)!.action, BrowserRecoveryAction.probe);
  });
}
