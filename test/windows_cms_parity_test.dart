import 'dart:convert';

import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/services/mqtt_client_service.dart';
import 'package:digital_signage/models/intractivity_model.dart';
import 'package:digital_signage/utils/globle_variable.dart';
import 'package:digital_signage/utils/playback_defaults.dart';
import 'package:digital_signage/view_models/interactivity_controller.dart';
import 'package:digital_signage/views/campaign_view.dart'
    show normalizeTransitionName;
import 'package:digital_signage/widgets/configured_surface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mqtt5_client/mqtt5_client.dart'
    show MqttQos, MqttRetainHandling;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('payload accuracy (P15, P16, P17)', () {
    test('a missing duration is 10 s, the backend contract', () {
      expect(kDefaultItemSeconds, 10);
    });

    test('paused playlist items are skipped; all paused keeps the list', () {
      final zone = CampaignZone.fromJson({
        'id': 1,
        'x': 0,
        'y': 0,
        'width': 1920,
        'height': 1080,
        'mediaItems': [
          {'id': 'a', 'mediaType': 'image', 'mediaUrl': 'https://x/a.jpg'},
          {
            'id': 'b',
            'mediaType': 'image',
            'mediaUrl': 'https://x/b.jpg',
            'settings': {'is_paused': true}
          },
          {'id': 'c', 'mediaType': 'image', 'mediaUrl': 'https://x/c.jpg'},
        ],
      });
      expect(zone.mediaItems!.map((m) => m.id), ['a', 'c']);
      expect(withoutPausedItems<int>([1, 2], (_) => true), [1, 2]);
      expect(withoutPausedItems<int>([1, 2], (i) => i == 1), [2]);
    });

    test('other_media_volume 0 (sent for every item, meaning unset) mutes nothing',
        () {
      final item = MediaItem.fromJson({
        'id': 'a',
        'mediaType': 'video/mp4',
        'mediaUrl': 'https://x/a.mp4',
        'settings': {'other_media_volume': 0, 'volume': 80},
      });
      // The item's own volume is untouched and no other-media level is
      // picked up from other_media_volume.
      expect(item.settings?.volume, 80);
      expect(item.settings?.otherMediaDefaultVolume, isNull);
      final noVolume = MediaItem.fromJson({
        'id': 'b',
        'mediaType': 'video/mp4',
        'mediaUrl': 'https://x/b.mp4',
        'settings': {'other_media_volume': 0},
      });
      expect(noVolume.settings?.volume, isNull);
      expect(noVolume.settings?.otherMediaDefaultVolume, isNull);
    });
  });

  group('transitions, safe video, dimming', () {
    tearDown(() => disableConfiguredTransitions.value = false);

    test('disable transitions turns every transition off', () {
      expect(normalizeTransitionName('fade'), 'fadeIn');
      disableConfiguredTransitions.value = true;
      expect(normalizeTransitionName('fade'), 'none');
      expect(normalizeTransitionName('slide'), 'none');
    });

    test('safe video: software decoding, and back to default only if changed',
        () {
      expect(decoderFor(safeMode: false, wasSoftware: false), isNull);
      expect(decoderFor(safeMode: true, wasSoftware: false), 'no');
      expect(decoderFor(safeMode: true, wasSoftware: true), isNull);
      expect(decoderFor(safeMode: false, wasSoftware: true), 'auto');
    });

    test('software brightness opacity never blacks the screen out', () {
      expect(SoftwareDimmer.opacityFor(null), 0);
      expect(SoftwareDimmer.opacityFor(100), 0);
      expect(SoftwareDimmer.opacityFor(50), closeTo(0.45, 1e-9));
      expect(SoftwareDimmer.opacityFor(0), closeTo(0.9, 1e-9));
    });
  });

  group('MQTT hygiene (L06-L08)', () {
    test('every status carries the connection session; others untouched', () {
      final tagged = jsonDecode(withStatusSession('{"status":"online"}', 's1',
          now: DateTime.fromMillisecondsSinceEpoch(1234)));
      // An online also carries its time (ts), as on Linux.
      expect(tagged, {'status': 'online', 'session': 's1', 'ts': 1234});
      // An offline gets the session only; a message with both is untouched.
      expect(jsonDecode(withStatusSession('{"status":"offline"}', 's1')),
          {'status': 'offline', 'session': 's1'});
      const full = '{"status":"online","session":"x","ts":5}';
      expect(withStatusSession(full, 's1'), full);
      // An explicit session is kept.
      expect(
          jsonDecode(withStatusSession(
              '{"status":"offline","session":"old"}', 's1'))['session'],
          'old');
      expect(withStatusSession('{"action":"x"}', 's1'), '{"action":"x"}');
      expect(withStatusSession('not json', 's1'), 'not json');
      final a = newStatusSession();
      final b = newStatusSession();
      expect(a, isNot(b));
      expect(a.length, greaterThan(10));
    });

    test('retained one-shot commands are recognised', () {
      expect(isRetainedOneShot('{"action":"action_reboot"}'), isTrue);
      expect(isRetainedOneShot('{"action":"play_on_demand"}'), isTrue);
      expect(isRetainedOneShot('{"action":"run_interactivity"}'), isTrue);
      expect(isRetainedOneShot('{"action":"capture_proof_screenshot"}'), isTrue);
      // The retained state messages must still apply after a reconnect.
      expect(isRetainedOneShot('{"action":"publish_campaign"}'), isFalse);
      expect(isRetainedOneShot('{"action":"action_setup_player"}'), isFalse);
      expect(isRetainedOneShot('{"action":"create_interactivity"}'), isFalse);
      expect(isRetainedOneShot('{"action":"action_delete"}'), isFalse);
      expect(isRetainedOneShot(''), isFalse);
    });

    test(
        'the screen subscription asks for the spec retain flag, so a live '
        'command published retained is not mistaken for a replay', () {
      final sub = playerTopicSubscription('ec9d3e/#');
      expect(sub.topic.rawTopic, 'ec9d3e/#');
      expect(sub.option!.maximumQos, MqttQos.atLeastOnce);
      expect(sub.option!.retainAsPublished, isFalse);
      // Retained copies are still sent on subscribe (that is what the
      // one-shot guard is for, and what restores the campaign).
      expect(sub.option!.retainHandling, MqttRetainHandling.sendRetained);
    });
  });

  group('triggers outside working hours', () {
    late InteractivityController triggers;
    late List<String> warnings;
    var closed = false;

    setUp(() {
      closed = false;
      warnings = [];
      triggers = InteractivityController(
        checkRestrictions: (_) => true,
        localizeMedia: (_) async {},
        onChanged: () {},
        log: (_) {},
      )
        ..closedForHours = (() => closed)
        ..warn = warnings.add;
      triggers.setList(InteractivityModel.fromJson({
        'action': 'create_interactivity',
        'data': {
          'interactivity': [
            {
              'id': 'plain',
              'name': 'plain',
              'key_press': ['F9'],
              'on_demand': true,
              'local_api': ['door'],
              'play_on_top': true,
              'triggers': [
                {
                  'trigger_type': 'play',
                  'duration': 30,
                  'content': [
                    {
                      'name': 'content',
                      'zones': [
                        {
                          'x': 0,
                          'y': 0,
                          'width': 1920,
                          'height': 1080,
                          'mediaItems': [
                            {
                              'mediaType': 'image',
                              'mediaUrl': 'https://example.com/a.jpg',
                              'settings': {'duration': 10}
                            }
                          ],
                        }
                      ],
                    }
                  ],
                }
              ],
            }
          ]
        },
      }));
    });

    tearDown(() => triggers.dispose());

    test('nothing fires while closed; Run now and Local API say why', () {
      closed = true;
      triggers.runById('plain');
      triggers.onKey(['F9']);
      expect(triggers.fireLocalApi('door'), isEmpty);
      expect(triggers.activeCampaign, isNull);
      expect(warnings, hasLength(2));
      expect(warnings.first, contains('working hours'));
    });

    test('closing stops trigger content, even one playing on top', () {
      triggers.runById('plain');
      expect(triggers.activeCampaign, isNotNull);
      triggers.stopForClosedHours();
      expect(triggers.activeCampaign, isNull);
    });
  });
}
