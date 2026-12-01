import 'dart:convert';

import 'package:digital_signage/services/app_sdk.dart';
import 'package:digital_signage/services/data_feed_binding.dart';
import 'package:digital_signage/services/player_attributes.dart';
import 'package:digital_signage/services/plugins.dart';
import 'package:digital_signage/view_models/interactivity_controller.dart' show localApiMatches;
import 'package:flutter_test/flutter_test.dart';

/// Messages a page received, decoded from the JavaScript the host ran.
List<Map<String, dynamic>> decodeSent(List<String> js) => js.map((s) {
      final start = s.indexOf('receive(') + 'receive('.length;
      final literal = s.substring(start, s.lastIndexOf(')'));
      return jsonDecode(jsonDecode(literal) as String) as Map<String, dynamic>;
    }).toList();

void main() {
  group('web app SDK host (APP_SDK_CONTRACT.md)', () {
    late List<String> pageA;
    late List<String> pageB;
    late List<Map<String, dynamic>> published;
    late List<String> triggered;
    late List<(int, bool)> stops;
    late AppSdkHost a;
    late AppSdkHost b;
    var campaignStops = 0;

    AppSdkHost host(String id, List<String> sink) => AppSdkHost(
          instanceId: id,
          evaluate: sink.add,
          playback: () => AppPlayback(
            campaignId: 'camp-1',
            campaignName: 'Lunch menu',
            campaignTags: const ['menu'],
            durationSeconds: 20,
            startedAt: DateTime.fromMillisecondsSinceEpoch(1761728400000),
          ),
          size: () => (width: 800.0, height: 600.0),
          visible: () => true,
          stopThisItem: (d, p) => stops.add((d, p)),
        );

    setUp(() {
      pageA = [];
      pageB = [];
      published = [];
      triggered = [];
      stops = [];
      campaignStops = 0;
      PlayerAttributes.instance.values.clear();
      AppSdkController.instance.env = AppSdkEnvironment(
        playerId: () => 'player-1',
        playerName: () => 'Lobby screen',
        playerVersion: () => '1.0.27',
        playerTags: () => ['lobby'],
        location: () => {'lat': 51.5, 'lng': -0.12, 'src': 'gps'},
        publish: published.add,
        connected: () => true,
        stopCurrentCampaign: () => campaignStops++,
        triggerLocalApi: (value, params) {
          triggered.add(value);
          return value == 'door';
        },
      );
      a = host('app-a', pageA);
      b = host('app-b', pageB);
      AppSdkController.instance.register(a);
      AppSdkController.instance.register(b);
    });

    tearDown(() {
      AppSdkController.instance.unregister(a);
      AppSdkController.instance.unregister(b);
    });

    void call(AppSdkHost h, String method, List args, {int? id}) =>
        AppSdkController.instance.onPageMessage(
            h,
            jsonEncode({
              '__signagex': 1,
              'type': 'call',
              'method': method,
              'args': args,
              if (id != null) 'id': id,
            }));

    test('hello gets a welcome with the screen, campaign, zone size and methods', () {
      AppSdkController.instance.onPageMessage(
          a, jsonEncode({'__signagex': 1, 'type': 'hello', 'sdk': 1}));
      final welcome = decodeSent(pageA).single;
      expect(welcome['type'], 'welcome');
      expect(welcome['__signagex'], 1);
      expect(welcome['platform'], 'windows');
      expect(welcome['methods'], contains('triggerInteractivity'));
      final state = welcome['state'] as Map;
      expect(state['size'], {'width': 800, 'height': 600});
      final info = state['playbackInfo'] as Map;
      expect(info['campaign'], containsPair('tags', ['menu']));
      expect(info['campaign'], containsPair('name', 'Lunch menu'));
      expect(info['player'], containsPair('tags', ['lobby']));
      expect(info['reason'], {'type': 'time', 'timestamp': 1761728400});
    });

    test('messages of another protocol version, or not JSON, are ignored', () {
      AppSdkController.instance.onPageMessage(a, jsonEncode({'__signagex': 2, 'type': 'hello'}));
      AppSdkController.instance.onPageMessage(a, 'not json');
      expect(pageA, isEmpty);
    });

    test('stopThisItem is honoured once per playback; stopCurrentCampaign moves on', () {
      call(a, 'stopThisItem', [5000, false, false]);
      call(a, 'stopThisItem', [0, true, false]);
      expect(stops, [(5000, false)]);
      call(a, 'stopCurrentCampaign', []);
      expect(campaignStops, 1);
    });

    test('setPlayerAttributes stores, tells the other open apps, and reports upstream', () async {
      AppSdkController.instance.onPageMessage(b, jsonEncode({'__signagex': 1, 'type': 'hello'}));
      pageB.clear();
      call(a, 'setPlayerAttributes', [
        {'stop_id': '4521', 'Bad Key': 1}
      ], id: 3);
      expect(PlayerAttributes.instance.values['stop_id']!.value, '4521');
      expect(PlayerAttributes.instance.values['stop_id']!.source, 'app:app-a');
      // The caller gets its answer, not the broadcast; the other app gets the change.
      expect(decodeSent(pageA).single, containsPair('id', 3));
      expect(decodeSent(pageB).single['state'], {'attrs': {'stop_id': '4521'}});
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(published.single, {
        'action': 'player_attributes',
        'sender': 'player',
        'instance_id': 'app-a',
        'attrs': {'stop_id': '4521'},
      });
    });

    test('sendEvent publishes app_event; malformed events are dropped', () {
      call(a, 'sendEvent', ['error', 'connection-status', 'Offline', {'status': false}]);
      call(a, 'sendEvent', ['loud', 'x', 'bad level']);
      call(a, 'sendEvent', ['info', '9bad', 'bad code']);
      expect(published, hasLength(1));
      expect(published.single['action'], 'app_event');
      expect(published.single['app_instance_id'], 'app-a');
      expect(published.single['code'], 'connection-status');
      expect(published.single['extra'], {'status': false});
    });

    test('getGeoLocation and triggerInteractivity answer through result', () {
      call(a, 'getGeoLocation', [], id: 1);
      call(a, 'triggerInteractivity', ['door', {}], id: 2);
      final results = decodeSent(pageA);
      expect(results[0], containsPair('value', {'lat': 51.5, 'lng': -0.12, 'src': 'gps'}));
      expect(results[1], containsPair('value', true));
      expect(triggered, ['door']);
    });

    test('the app instance id comes from web app page URLs only', () {
      expect(webAppInstanceIdOf('https://api.signagex.ai/v1/web-app-instance-offline/6f0c?v=1'), '6f0c');
      expect(webAppInstanceIdOf('https://example.com/menu'), isNull);
      expect(appSdkHostShim, contains("'/web-app-instance-offline/'"));
    });
  });

  group('plugins (PLAYER_PLUGIN_CONTRACT.md)', () {
    test('the bridge answers getLocation at once and forwards the rest', () {
      final js = pluginBridgeShim(jsonEncode(jsonEncode({'lat': 1.5, 'lng': 2.5})));
      expect(js, contains('window.SignageXPlugin'));
      expect(js, contains('setAttributes'));
      expect(js, contains('getLocation: function () { return location; }'));
      expect(js, contains('"{\\"lat\\":1.5,\\"lng\\":2.5}"'));
      expect(pluginBridgeShim('""'), contains('var location = "";'));
    });
  });

  group('local API matching (CMS: contains, or a regular expression)', () {
    test('contains or regex; an invalid pattern never throws', () {
      expect(localApiMatches('door', '/trigger/door-open'), isTrue);
      expect(localApiMatches(r'^/trigger/sensor-\d+$', '/trigger/sensor-12'), isTrue);
      expect(localApiMatches(r'^/trigger/sensor-\d+$', '/trigger/sensor-x'), isFalse);
      expect(localApiMatches('(', '/trigger/x'), isFalse);
      expect(localApiMatches('', '/trigger/x'), isFalse);
    });
  });

  group('data feed rows (same rules as Android and Linux)', () {
    final feed = {
      'columns': [
        {'id': 'c1', 'name': 'Dish'},
        {'id': 'c2', 'name': 'Day'},
      ],
      'rows': [
        {'order_index': 2, 'column_values': {'Dish': 'Soup', 'Day': 'Tue'}},
        {'order_index': 1, 'column_values': {'Dish': 'Pasta', 'Day': 'Mon'}},
        {'order_index': 3, 'column_values': {'Dish': 'Fish', 'Day': 'Tue'}},
      ],
    };

    test('cycles through the rows in order, by step, wrapping', () {
      final b = FeedBinding.fromJson({'feedId': 'f', 'columnId': 'c1', 'rowMode': 'all', 'step': 2})!;
      expect(FeedRules.valueAt(feed, b, 0), 'Pasta');
      final next = FeedRules.next(feed, b, 0);
      expect(FeedRules.valueAt(feed, b, next), 'Fish');
      expect(FeedRules.valueAt(feed, b, FeedRules.next(feed, b, next)), 'Soup');
    });

    test('match mode keeps only the matching rows; a numeric mode fixes the row', () {
      final match = FeedBinding.fromJson({
        'feedId': 'f', 'columnId': 'c1', 'rowMode': 'match', 'matchColumnId': 'c2', 'matchValue': 'Tue',
      })!;
      expect(FeedRules.valueAt(feed, match, 0), 'Soup');
      expect(FeedRules.valueAt(feed, match, 1), 'Fish');
      final fixed = FeedBinding.fromJson({'feedId': 'f', 'columnId': 'c1', 'rowMode': '3'})!;
      expect(FeedRules.valueAt(feed, fixed, 0), 'Fish');
      expect(FeedBinding.fromJson({'feedId': 'f'}), isNull);
    });
  });
}
