import 'package:digital_signage/view_models/mqtt_view_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('pairedConfirmationPlan', () {
    test(
        'after a restart the retained campaign plays before the answer: the '
        'screen stays, and the heartbeat starts', () {
      for (final playing in [
        MqttState.campaignScreen,
        MqttState.playlistScreen,
        MqttState.downloading,
      ]) {
        final plan = pairedConfirmationPlan(playing,
            reporting: false, hasCampaign: true, hasPlaylist: false);
        expect(plan.state, playing);
        expect(plan.startReporting, isTrue, reason: '$playing');
      }
    });

    test('a redundant confirmation while reporting changes nothing', () {
      final plan = pairedConfirmationPlan(MqttState.campaignScreen,
          reporting: true, hasCampaign: true, hasPlaylist: false);
      expect(plan.state, MqttState.campaignScreen);
      expect(plan.startReporting, isFalse);
    });

    test('first pairing drops to noContent and starts reporting', () {
      for (final s in [
        MqttState.initial,
        MqttState.pairedScreen,
        MqttState.connectionScreen,
      ]) {
        final plan = pairedConfirmationPlan(s,
            reporting: false, hasCampaign: false, hasPlaylist: false);
        expect(plan.state, MqttState.noContent);
        expect(plan.startReporting, isTrue);
      }
    });

    test('a stopped player resumes from what it kept', () {
      expect(
          pairedConfirmationPlan(MqttState.playerStopped,
                  reporting: true, hasCampaign: true, hasPlaylist: true)
              .state,
          MqttState.campaignScreen);
      expect(
          pairedConfirmationPlan(MqttState.playerStopped,
                  reporting: true, hasCampaign: false, hasPlaylist: true)
              .state,
          MqttState.playlistScreen);
      final none = pairedConfirmationPlan(MqttState.playerStopped,
          reporting: true, hasCampaign: false, hasPlaylist: false);
      expect(none.state, MqttState.noContent);
      expect(none.startReporting, isTrue);
    });
  });
}
