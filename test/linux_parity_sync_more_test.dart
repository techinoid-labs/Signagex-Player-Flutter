import 'dart:convert';

import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/services/app_sdk.dart';
import 'package:digital_signage/services/linux_location.dart';
import 'package:digital_signage/services/linux_plugins.dart';
import 'package:digital_signage/services/player_attributes.dart';
import 'package:digital_signage/utils/ad_frequency.dart';
import 'package:flutter_test/flutter_test.dart';

/// The rest of the Linux parity work: ad caps and proof-of-play retries, the
/// web app SDK (on screen and in plugin apps), and the screen's position.
void main() {
  group('ad hourly cap (ad_slot.schedule.rules)', () {
    final monday9 = DateTime(2026, 11, 30, 9, 15); // a Monday
    final rules = <Map>[
      {'days': [1, 2, 3, 4, 5], 'from': '08:00', 'to': '18:00', 'plays_per_hour': 4},
    ];

    test('the cap applies inside its rule, not outside', () {
      expect(AdFrequencyPolicy.playsPerHourNow(rules, monday9), 4);
      expect(AdFrequencyPolicy.playsPerHourNow(rules, DateTime(2026, 11, 30, 19, 0)), isNull);
      expect(AdFrequencyPolicy.playsPerHourNow(rules, DateTime(2026, 12, 6, 9, 0)), isNull); // Sunday
    });

    test('capped, then spaced over the hour', () {
      expect(AdFrequencyPolicy.blockReason(cap: 4, playsThisHour: 4, lastPlayStart: null, now: monday9), 'hourly_cap');
      expect(
        AdFrequencyPolicy.blockReason(cap: 4, playsThisHour: 1, lastPlayStart: monday9.subtract(const Duration(minutes: 5)), now: monday9),
        'spacing',
      );
      expect(
        AdFrequencyPolicy.blockReason(cap: 4, playsThisHour: 1, lastPlayStart: monday9.subtract(const Duration(minutes: 14)), now: monday9),
        isNull,
      );
      expect(AdFrequencyPolicy.blockReason(cap: null, playsThisHour: 99, lastPlayStart: monday9, now: monday9), isNull);
    });

    test('the rules arrive on the ad item', () {
      final item = MediaItem.fromJson({
        'id': 'ad-1',
        'mediaType': 'ad_slot',
        'ad_slot': {
          'schedule': {'rules': rules},
        },
      });
      expect(item.adScheduleRules?.first['plays_per_hour'], 4);
      expect(MediaItem.fromJson({'id': 'x', 'mediaType': 'image'}).adScheduleRules, isNull);
    });
  });

  group('ad proof of play waits and retries', () {
    AdProofOfPlayRequest report(String slot, String status) => AdProofOfPlayRequest(
          playerCode: 'P1',
          adCampaignId: 'ad',
          campaignId: 'c',
          adCampaignItemId: 'item',
          contentId: 'content',
          slotTimelineId: slot,
          adZoneId: 'z',
          zoneId: 1,
          zoneName: 'Zone',
          creativeName: 'Creative',
          creativeUrl: 'https://cdn.example.com/a.mp4',
          mediaType: 'video',
          status: status,
          durationSeconds: 15,
          completionPercent: 100,
          playedAt: '2026-11-30T09:15:00.000Z',
        );

    test('a report survives the round trip it is stored in', () {
      final r = report('slot-1', 'completed');
      final back = AdProofOfPlayRequest.fromJson(jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>);
      expect(back.toJson(), r.toJson());
    });

    test('one entry per slot and status, oldest dropped past the limit', () {
      var queue = adProofQueueWith(const [], report('slot-1', 'completed'), 3);
      queue = adProofQueueWith(queue, report('slot-1', 'completed'), 3);
      expect(queue.length, 1);
      queue = adProofQueueWith(queue, report('slot-1', 'failed'), 3);
      queue = adProofQueueWith(queue, report('slot-2', 'completed'), 3);
      queue = adProofQueueWith(queue, report('slot-3', 'completed'), 3);
      final slots = queue.map((e) => (jsonDecode(e) as Map)['slot_timeline_id']).toList();
      expect(slots, ['slot-1', 'slot-2', 'slot-3']);
      expect(adProofQueueWith(['not json'], report('a', 'completed'), 3).length, 1);
    });
  });

  group('screen position', () {
    test('reads the last fix from GeoClue where-am-i', () {
      const out = 'Client object: /org/freedesktop/GeoClue2/Client/1\n\n'
          'New location:\nLatitude:    31.520400°\nLongitude:   74.358700°\nAccuracy:    25.0000 meters\n';
      final position = LinuxLocation.parseWhereAmI(out);
      expect(position?.lat, closeTo(31.5204, 1e-6));
      expect(position?.lng, closeTo(74.3587, 1e-6));
    });

    test('no position from nonsense or the null island', () {
      expect(LinuxLocation.parseWhereAmI('no location'), isNull);
      expect(LinuxLocation.parseWhereAmI('Latitude: 0.0°\nLongitude: 0.0°'), isNull);
      expect(LinuxLocation.parseWhereAmI('Latitude: 120.0°\nLongitude: 10.0°'), isNull);
    });
  });

  group('web app SDK title carrier', () {
    test('turns the carrier on once, keeping the address', () {
      const url = 'https://api.example.com/v1/web-app-instance-offline/abc?v=3';
      final on = titleHostUrl(url);
      expect(Uri.parse(on).queryParameters, {'v': '3', 'sgx_host': 'title'});
      expect(titleHostUrl(on), on);
      expect(webAppInstanceIdOf(url), 'abc');
      expect(webAppInstanceIdOf('https://example.com/page'), isNull);
    });

    test('reads the messages a title carries', () {
      final title = 'sxa:2:${jsonEncode([
            {'i': 1, 'm': {'__signagex': 1, 'type': 'hello'}},
            {'i': 2, 'm': {'__signagex': 1, 'type': 'call', 'method': 'log'}},
          ])}';
      final messages = titleHostMessages(title);
      expect(messages.map((e) => e.$1), [1, 2]);
      expect((messages.last.$2 as Map)['method'], 'log');
      expect(titleHostMessages('My app'), isEmpty);
      expect(titleHostMessages('sxa:1:not json'), isEmpty);
    });
  });

  group('web app SDK host', () {
    late List<Map> sent;
    late AppSdkHost host;
    final published = <Map<String, dynamic>>[];

    setUp(() {
      sent = [];
      published.clear();
      PlayerAttributes.instance.values.clear();
      AppSdkController.instance.env = AppSdkEnvironment(
        playerId: () => 'player-1',
        playerName: () => 'Lobby',
        playerVersion: () => '99',
        playerTags: () => ['lobby'],
        location: () => {'lat': 31.52, 'lng': 74.36, 'src': 'gps'},
        publish: published.add,
        connected: () => true,
        stopCurrentCampaign: () {},
        triggerLocalApi: (value, _) => value == 'promo',
      );
      host = AppSdkHost(
        instanceId: 'app-1',
        evaluate: (js) {
          final start = js.indexOf('receive(');
          if (start < 0) return;
          final quoted = js.substring(start + 8, js.lastIndexOf(')'));
          sent.add(jsonDecode(jsonDecode(quoted) as String) as Map);
        },
        playback: () => AppPlayback(campaignId: 'c1', campaignName: 'Main', durationSeconds: 20, startedAt: DateTime(2026, 11, 30)),
        size: () => (width: 1920.0, height: 1080.0),
        visible: () => true,
        stopThisItem: (_, __) {},
      );
      AppSdkController.instance.register(host);
    });

    tearDown(() => AppSdkController.instance.unregister(host));

    test('answers hello with a Linux welcome: screen, campaign, position', () {
      AppSdkController.instance.onPageMessage(host, {'__signagex': 1, 'type': 'hello'});
      final welcome = sent.single;
      expect(welcome['type'], 'welcome');
      expect(welcome['platform'], 'linux');
      expect((welcome['state'] as Map)['playbackInfo']['campaign']['name'], 'Main');
      expect((welcome['state'] as Map)['playbackInfo']['player']['tags'], ['lobby']);
      expect((welcome['state'] as Map)['position']['coords']['latitude'], 31.52);
    });

    test('runs calls: values, local API triggers, unknown methods', () {
      AppSdkController.instance.onPageMessage(host, {'__signagex': 1, 'type': 'hello'});
      AppSdkController.instance.onPageMessage(
          host, {'__signagex': 1, 'type': 'call', 'method': 'setPlayerAttributes', 'id': 7, 'args': [{'queue_count': 4}]});
      expect(PlayerAttributes.instance.values['queue_count']?.value, 4);
      expect(sent.last, {'type': 'result', 'id': 7, 'value': true, '__signagex': 1});
      AppSdkController.instance.onPageMessage(
          host, {'__signagex': 1, 'type': 'call', 'method': 'triggerInteractivity', 'id': 8, 'args': ['promo']});
      expect(sent.last['value'], true);
      AppSdkController.instance.onPageMessage(host, {'__signagex': 1, 'type': 'call', 'method': 'nope', 'id': 9});
      expect(sent.last['error'], 'Not supported');
    });

    test('values set elsewhere reach the app', () {
      AppSdkController.instance.onPageMessage(host, {'__signagex': 1, 'type': 'hello'});
      PlayerAttributes.instance.setFromPlugin('weather', {'temperature': 21});
      expect(sent.last['type'], 'state');
      expect((sent.last['state'] as Map)['attrs'], {'temperature': 21});
    });
  });

  group('uploaded plugin apps', () {
    test('their SDK messages are handled once each and acknowledged; values count as the plugin', () {
      final plugins = LinuxPlugins.instance;
      final evaluated = <String>[];
      PlayerAttributes.instance.values.clear();
      plugins.attachView('plugin-1', evaluated.add);

      String title(int n, List<Map> sdk) => 'sxp:$n:${jsonEncode({'type': 'sdk', 'payload': null, 'sdk': sdk})}';
      final hello = {'i': 1, 'm': {'__signagex': 1, 'type': 'hello'}};
      final set = {
        'i': 2,
        'm': {'__signagex': 1, 'type': 'call', 'method': 'setPlayerAttributes', 'id': 1, 'args': [{'news_ready': 'v3'}]}
      };

      plugins.onTitle('plugin-1', title(1, [hello]));
      // Not acknowledged yet, so the wrapper sends it again with the next one.
      plugins.onTitle('plugin-1', title(2, [hello, set]));

      final welcomes = evaluated.where((js) => js.contains('welcome')).length;
      expect(welcomes, 1);
      expect(evaluated.last, 'window.__sgxAck && window.__sgxAck(2)');
      expect(PlayerAttributes.instance.values['news_ready']?.value, 'v3');
      expect(PlayerAttributes.instance.values['news_ready']?.source, 'plugin-1');

      plugins.pageLoaded('plugin-1');
      plugins.onTitle('plugin-1', title(1, [hello]));
      expect(evaluated.where((js) => js.contains('welcome')).length, 2);
      plugins.detachView('plugin-1');
    });

    test('the wrapper hosts the SDK for the app inside it', () {
      final url = LinuxPlugins.wrapperUrl('https://api.example.com/v1/web-app-instance-offline/abc');
      final html = utf8.decode(base64Decode(url.substring('data:text/html;base64,'.length)));
      expect(html, contains('__signagexSdk'));
      expect(html, contains('__sgxAck'));
      expect(html, contains('d.__signagex===1'));
      expect(html, contains('d.source==="signagex-plugin"'));
    });
  });
}
