import 'package:digital_signage/view_models/mqtt_view_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('connectivityChangeRestartsPlayback', () {
    test('a screen playing a campaign plays on', () {
      expect(connectivityChangeRestartsPlayback(MqttState.campaignScreen),
          isFalse);
    });

    test('a screen playing a playlist plays on', () {
      expect(connectivityChangeRestartsPlayback(MqttState.playlistScreen),
          isFalse);
    });

    test('a stopped screen stays stopped (only the poll resumes it)', () {
      expect(connectivityChangeRestartsPlayback(MqttState.playerStopped),
          isFalse);
    });

    test('every other state restores the stored content as before', () {
      for (final state in [
        MqttState.initial,
        MqttState.success,
        MqttState.failure,
        MqttState.noContent,
        MqttState.connectionScreen,
        MqttState.noInternet,
        MqttState.downloading,
        MqttState.pairedScreen,
      ]) {
        expect(connectivityChangeRestartsPlayback(state), isTrue,
            reason: '$state');
      }
    });

    test('every state is covered by the tests above', () {
      expect(MqttState.values, hasLength(11));
    });
  });
}
