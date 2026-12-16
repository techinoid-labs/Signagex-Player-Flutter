import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/services/app_sdk.dart';
import 'package:digital_signage/services/linux_plugins.dart';
import 'package:digital_signage/services/player_attributes.dart';

/// What the wrapper page does (LinuxPlugins.wrapperUrl): the message JSON,
/// URI-encoded, split without cutting a %XX escape, one title per frame.
List<String> wrapperFrames(String session, int mid, Map message) {
  final s = Uri.encodeComponent(jsonEncode(message));
  final parts = <String>[];
  var i = 0;
  while (i < s.length) {
    var e = i + LinuxPlugins.frameChars < s.length ? i + LinuxPlugins.frameChars : s.length;
    if (e < s.length) {
      if (s[e - 1] == '%') {
        e -= 1;
      } else if (s[e - 2] == '%') {
        e -= 2;
      }
    }
    parts.add(s.substring(i, e));
    i = e;
  }
  return [
    for (var k = 0; k < parts.length; k++) 'sxf:$session:${k + 1}:$mid:$k:${parts.length}:${parts[k]}'
  ];
}

/// ~50 LumApps posts as the server-side plugin writes them (about 120 KB).
String lumappsPosts() {
  final posts = [
    for (var i = 0; i < 50; i++)
      {
        'id': 'post-$i',
        'headline': 'Service update $i: route changes  this weekend – café “Plaza” 🚌',
        'excerpt': List.filled(18, 'Riders should expect detours near downtown stations. ').join(),
        'image': 'https://cdn.lumapps.example/images/$i.jpg?width=1920&sig=abc%2Fdef',
        'start': '2026-12-${(i % 28 + 1).toString().padLeft(2, '0')}T08:00:00Z',
        'end': '2027-01-15T08:00:00Z',
        'urgent': i % 7 == 0,
      }
  ];
  return jsonEncode(posts);
}

void main() {
  final attrs = PlayerAttributes.instance;
  setUp(() => attrs.values.clear());

  group('attribute size end to end', () {
    test('a 120 KB lumapps_posts survives frames, the store and a visible widget read', () {
      final json = lumappsPosts();
      expect(json.length, greaterThan(100 * 1024));
      expect(json.length, lessThan(PlayerAttributes.maxText));

      final plugins = LinuxPlugins.forTest();
      final acks = <String>[];
      plugins.attachView('lum-1', acks.add);

      final frames = wrapperFrames('s1', 1, {
        'type': 'attributes',
        'payload': {'lumapps_posts': json, 'lumapps_count': 50},
        'sdk': [],
      });
      expect(frames.length, greaterThan(40));
      for (final t in frames) {
        expect(t.length, lessThan(4096), reason: 'Chromium keeps at most 4096 title characters');
        expect(t.contains(RegExp(r'\s')), isFalse, reason: 'titles collapse whitespace');
      }

      // Out of order and repeated frames, as titles can come twice or late.
      plugins.onTitle('lum-1', frames[1]); // ignored, not acknowledged
      expect(acks, isEmpty);
      for (var k = 0; k < frames.length; k++) {
        plugins.onTitle('lum-1', frames[k]);
        if (k == 3) plugins.onTitle('lum-1', frames[3]); // shown again
        if (k < frames.length - 1) expect(attrs.values['lumapps_posts'], isNull);
      }
      expect(acks.where((a) => a.contains('__sgxFrameAck(1,3)')).length, 2);
      expect(acks.last, 'window.__sgxFrameAck && window.__sgxFrameAck(1,${frames.length - 1})');

      expect(attrs.values['lumapps_posts']?.value, json);
      expect(attrs.values['lumapps_count']?.value, 50);

      // A finished message shown again is acknowledged, not applied twice.
      plugins.onTitle('lum-1', frames.last);
      expect(acks.last, contains('__sgxFrameAck(1,${frames.length - 1})'));

      // A visible widget on the same screen reads it with no server round trip.
      final sent = <String>[];
      final widget = AppSdkHost(
        instanceId: 'timepoint',
        evaluate: sent.add,
        playback: () => AppPlayback(startedAt: DateTime(2026)),
        size: () => (width: 1920.0, height: 1080.0),
        visible: () => true,
        stopThisItem: (_, __) {},
      );
      AppSdkController.instance.onPageMessage(widget, {
        '__signagex': 1,
        'type': 'call',
        'method': 'getPlayerAttribute',
        'id': 9,
        'args': ['lumapps_posts'],
      });
      final js = sent.single;
      final quoted = js.substring(js.indexOf('receive(') + 8, js.length - 1);
      final result = jsonDecode(jsonDecode(quoted) as String) as Map;
      expect(result['id'], 9);
      expect(result['value'], json);
      expect((jsonDecode(result['value'] as String) as List).length, 50);
      plugins.detachView('lum-1');
    });

    test('a new wrapper page (session) starts over', () {
      final plugins = LinuxPlugins.forTest();
      final acks = <String>[];
      plugins.attachView('p', acks.add);
      final first = wrapperFrames('a', 1, {'type': 'attributes', 'payload': {'mode': 'one'}});
      plugins.onTitle('p', first.single);
      expect(attrs.values['mode']?.value, 'one');
      final again = wrapperFrames('b', 1, {'type': 'attributes', 'payload': {'mode': 'two'}});
      plugins.onTitle('p', again.single);
      expect(attrs.values['mode']?.value, 'two');
      plugins.detachView('p');
    });

    test('500 character transport parts never push real attributes out', () {
      final json = lumappsPosts();
      attrs.setFromPlugin('weather', {'temperature': 21}, now: DateTime.utc(2026, 12, 1));
      final parts = <String, Object>{};
      final count = (json.length / 500).ceil();
      for (var i = 0; i < count; i++) {
        parts['lumapps_posts_part_$i'] =
            json.substring(i * 500, (i + 1) * 500 > json.length ? json.length : (i + 1) * 500);
      }
      parts['lumapps_posts_manifest'] = jsonEncode({'count': count});
      expect(count, greaterThan(PlayerAttributes.maxKeys));
      attrs.setFromPlugin('lum-1', parts);
      attrs.setFromPlugin('lum-1', {'lumapps_posts': json});

      expect(attrs.values['temperature']?.value, 21);
      expect(attrs.values['lumapps_posts']?.value, json);
      final joined = [for (var i = 0; i < count; i++) attrs.values['lumapps_posts_part_$i']!.value].join();
      expect(joined, json);
    });

    test('text above 512 KB is clipped there; reports upstream keep 500', () {
      final big = 'x' * (PlayerAttributes.maxText + 10);
      final accepted = attrs.setFromPlugin('p', {'blob': big, 'n': 3});
      expect((accepted['blob'] as String).length, PlayerAttributes.maxText);
      final reported = PlayerAttributes.reportable(accepted);
      expect((reported['blob'] as String).length, PlayerAttributes.maxReportedText);
      expect(reported['n'], 3);

      final plugins = LinuxPlugins.forTest();
      final published = <Map>[];
      plugins
        ..connected = (() => true)
        ..publish = ((m) => published.add(jsonDecode(m) as Map));
      plugins.acceptAttributes('p', {'lumapps_posts': lumappsPosts()});
      plugins.flushReports();
      expect(((published.single['attrs'] as Map)['lumapps_posts'] as String).length, 500);
      expect((attrs.values['lumapps_posts']!.value as String).length, greaterThan(100 * 1024));
    });
  });

  group('plugin urls', () {
    test('the signed token stays in the plugin address as sent', () {
      const url = 'https://api.example.com/player-plugin-offline/abc?player=d5c774&t=eyJh.b+c%2Fd=';
      final spec = PluginSpec.listFrom({
        'plugins': [
          {'instance_id': 'abc', 'url': url, 'version': '2', 'name': 'CapMetro news'}
        ]
      }).single;
      expect(spec.url, url);
      expect(spec.label, 'CapMetro news');
      final html = utf8.decode(base64Decode(LinuxPlugins.wrapperUrl(url).split(',').last));
      expect(html, contains('src="${const HtmlEscape(HtmlEscapeMode.attribute).convert(url)}"'));
      expect(html, contains('__sgxFrameAck'));
    });
  });

  group('plugin health', () {
    const spec = PluginSpec('lum-1', 'https://api.example.com/p/lum-1?player=x&t=SECRET', '1', 'CapMetro news');

    LinuxPlugins healthPlugins(List<String> recorded, Future<String?> Function(String) probe) =>
        LinuxPlugins.forTest()
          ..healthTimeout = const Duration(milliseconds: 20)
          ..retryBase = const Duration(milliseconds: 30)
          ..retryMax = const Duration(milliseconds: 60)
          ..probe = probe
          ..record = ((message, type) async => recorded.add('$type: $message'));

    test('a page that cannot load is logged once per error per hour and retried with backoff', () async {
      final recorded = <String>[];
      var reloads = 0;
      late LinuxPlugins plugins;
      plugins = healthPlugins(recorded, (_) async => '403');
      plugins.attachView('lum-1', (_) {}, reload: () {
        reloads++;
        plugins.viewOpened(spec);
      });
      plugins.viewOpened(spec);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(recorded, ['warning: Plugin CapMetro news could not load (403). It will retry.']);
      expect(reloads, greaterThanOrEqualTo(2));
      expect(recorded.join(), isNot(contains('SECRET')));

      // It loads again: one line says so and the retries stop.
      plugins.onTitle('lum-1', wrapperFrames('s', 1, {'type': 'attributes', 'payload': {'lumapps_count': 1}}).single);
      final settled = reloads;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(recorded.last, 'info: Plugin CapMetro news is loading again.');
      expect(reloads, settled);
      plugins.detachView('lum-1');
    });

    test('a page that answers but stays quiet (outside its hours) is left alone', () async {
      final recorded = <String>[];
      var reloads = 0;
      final plugins = healthPlugins(recorded, (_) async => null);
      plugins.attachView('lum-1', (_) {}, reload: () => reloads++);
      plugins.viewOpened(spec);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(recorded, isEmpty);
      expect(reloads, 0);
      plugins.detachView('lum-1');
    });

    test('a page that reports in time is never probed', () async {
      var probes = 0;
      final plugins = healthPlugins([], (_) async {
        probes++;
        return '404';
      });
      plugins.attachView('lum-1', (_) {});
      plugins.viewOpened(spec);
      plugins.onTitle('lum-1', wrapperFrames('s', 1, {'type': 'log', 'payload': {'level': 'info'}}).single);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(probes, 0);
      plugins.detachView('lum-1');
    });

    test('backoff doubles from one minute to thirty', () {
      final plugins = LinuxPlugins.forTest();
      expect(plugins.retryDelay(1), const Duration(minutes: 1));
      expect(plugins.retryDelay(2), const Duration(minutes: 2));
      expect(plugins.retryDelay(5), const Duration(minutes: 16));
      expect(plugins.retryDelay(6), const Duration(minutes: 30));
      expect(plugins.retryDelay(60), const Duration(minutes: 30));
    });
  });
}
