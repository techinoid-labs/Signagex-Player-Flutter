import 'package:digital_signage/services/mqtt_client_service.dart';
import 'package:digital_signage/utils/mqtt_recovery_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Linux players dropped off after a network outage and did not come back
/// (Linux player: issues and fixes, 1 Dec 2026).
void main() {
  group('connection identity and presence', () {
    test('the keep-alive sent to the broker is 30 s on Linux, never 0', () {
      expect(mqttKeepAliveSeconds(), greaterThan(0));
    });

    test('one client id per device, kept across restarts', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final first = await stableClientId(prefs: prefs);
      final again = await stableClientId(prefs: prefs);
      expect(first, startsWith('sx_linux_'));
      expect(again, first);
    });

    test('online and the Last Will name the connection they belong to', () {
      final at = DateTime.utc(2026, 12, 1, 10);
      expect(onlineStatusPayload('abc', at), {'status': 'online', 'session': 'abc', 'ts': at.millisecondsSinceEpoch});
      expect(offlineWillPayload('abc', at), {'status': 'offline', 'session': 'abc', 'connected_at': at.millisecondsSinceEpoch});
      expect(randomHexId(), hasLength(16));
      expect(randomHexId(), isNot(randomHexId()));
    });
  });

  group('restart when stuck', () {
    final now = DateTime(2026, 12, 1, 10, 0);
    bool restart({
      Duration down = const Duration(minutes: 6),
      Duration? sinceLastRestart,
      bool supervised = true,
      bool reachable = true,
    }) =>
        MqttRecoveryPolicy.shouldRestart(
          now: now,
          disconnectedSince: now.subtract(down),
          lastRestart: sinceLastRestart == null ? null : now.subtract(sinceLastRestart),
          supervised: supervised,
          serverReachable: reachable,
        );

    test('disconnected 5 minutes while the server answers: restart', () {
      expect(restart(), isTrue);
    });

    test('not before 5 minutes, not in a real outage, not without systemd', () {
      expect(restart(down: const Duration(minutes: 4)), isFalse);
      expect(restart(reachable: false), isFalse);
      expect(restart(supervised: false), isFalse);
    });

    test('at most once per 30 minutes', () {
      expect(restart(sinceLastRestart: const Duration(minutes: 10)), isFalse);
      expect(restart(sinceLastRestart: const Duration(minutes: 31)), isTrue);
    });

    test('a connect that has run 3 minutes is stuck', () {
      expect(MqttRecoveryPolicy.connectIsStuck(now, now.subtract(const Duration(minutes: 2))), isFalse);
      expect(MqttRecoveryPolicy.connectIsStuck(now, now.subtract(const Duration(minutes: 3))), isTrue);
      expect(MqttRecoveryPolicy.connectIsStuck(now, null), isFalse);
    });

    test('systemd is recognised by INVOCATION_ID', () {
      expect(MqttRecoveryPolicy.supervisedBy({'INVOCATION_ID': 'a1b2'}), isTrue);
      expect(MqttRecoveryPolicy.supervisedBy({}), isFalse);
    });
  });
}
