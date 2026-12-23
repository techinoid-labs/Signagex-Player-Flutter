import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/services/play_rules.dart';
import 'package:flutter_test/flutter_test.dart';

/// Proof of play contract v3 (backend docs/PLAYER_PROOF_OF_PLAY_V3.md): the
/// same cases as Android's PlayRulesTest and Chrome's playback tests.
void main() {
  group('PlayRules.decide', () {
    test('a natural end is a completed play', () {
      final o = PlayRules.decide(ending: 'natural', elapsedMs: 9000, expectedSeconds: 10)!;
      expect(o.status, 'completed');
      expect(o.percent, isNull);
    });

    test('cut short: partial with a 1-99 percent, nothing under the minimum', () {
      expect(PlayRules.decide(ending: 'cut', elapsedMs: 999, expectedSeconds: 10), isNull);
      final image = PlayRules.decide(ending: 'cut', elapsedMs: 1000, expectedSeconds: 10)!;
      expect(image.status, 'partial');
      expect(image.percent, 10);
      expect(
          PlayRules.decide(ending: 'cut', elapsedMs: 1500, expectedSeconds: 10, isVideo: true),
          isNull,
          reason: 'videos need 2 s');
      final video =
          PlayRules.decide(ending: 'cut', elapsedMs: 2000, expectedSeconds: 10, isVideo: true)!;
      expect(video.percent, 20);
      final nearlyAll = PlayRules.decide(ending: 'cut', elapsedMs: 9990, expectedSeconds: 10)!;
      expect(nearlyAll.percent, 99);
      final tiny = PlayRules.decide(ending: 'cut', elapsedMs: 1000, expectedSeconds: 1000)!;
      expect(tiny.percent, 1);
    });

    test('shown for its whole time but cut: completed', () {
      expect(PlayRules.decide(ending: 'cut', elapsedMs: 10000, expectedSeconds: 10)!.status,
          'completed');
    });

    test('turn over within the 3 s grace is completed, earlier is partial', () {
      expect(
          PlayRules.decide(ending: 'turn_over', elapsedMs: 27000, expectedSeconds: 30)!.status,
          'completed');
      final early = PlayRules.decide(ending: 'turn_over', elapsedMs: 20000, expectedSeconds: 30)!;
      expect(early.status, 'partial');
      expect(early.percent, 66);
      // No expected length (always on): the turn's end closes a full slice.
      expect(
          PlayRules.decide(ending: 'turn_over', elapsedMs: 5000, expectedSeconds: null)!.status,
          'completed');
    });

    test('an always-on slice cut early is partial of 300 s', () {
      final o = PlayRules.decide(ending: 'cut', elapsedMs: 150000, expectedSeconds: null)!;
      expect(o.status, 'partial');
      expect(o.percent, 50);
    });
  });

  group('PlayRules.singleItemTiming (D1)', () {
    test('no turn length: always on, 300 s slices', () {
      final t = PlayRules.singleItemTiming(10, null);
      expect(t.expectedSeconds, isNull);
      expect(t.sliceSeconds, 300);
    });

    test('a turn no longer than the item: one play for the turn', () {
      final t = PlayRules.singleItemTiming(60, 30);
      expect(t.expectedSeconds, 30);
      expect(t.sliceSeconds, isNull);
      expect(PlayRules.singleItemTiming(null, 30).expectedSeconds, 30);
    });

    test('a turn that holds several showings: one play per showing', () {
      final t = PlayRules.singleItemTiming(10, 60);
      expect(t.expectedSeconds, 10);
      expect(t.sliceSeconds, 10);
    });
  });

  test('endingAtTeardown: turn_over from 3 s before the turn ends', () {
    final end = DateTime.utc(2026, 12, 24, 10, 0, 30);
    expect(PlayRules.endingAtTeardown(DateTime.utc(2026, 12, 24, 10, 0, 27), end), 'turn_over');
    expect(PlayRules.endingAtTeardown(DateTime.utc(2026, 12, 24, 10, 0, 31), end), 'turn_over');
    expect(PlayRules.endingAtTeardown(DateTime.utc(2026, 12, 24, 10, 0, 26), end), 'cut');
    expect(PlayRules.endingAtTeardown(DateTime.utc(2026, 12, 24, 10, 0, 26), null), 'cut');
  });

  test('isVideoItem: type, canvas kind or file extension', () {
    expect(PlayRules.isVideoItem(MediaItem(mediaType: 'video/mp4')), isTrue);
    expect(PlayRules.isVideoItem(MediaItem(mediaType: 'video')), isTrue);
    expect(PlayRules.isVideoItem(MediaItem(mediaType: 'audio/mpeg')), isTrue);
    expect(
        PlayRules.isVideoItem(MediaItem(mediaType: 'content', settings: Settings(kind: 'video'))),
        isTrue);
    expect(PlayRules.isVideoItem(MediaItem(mediaType: 'unknown', mediaUrl: 'https://x/a.MP4?v=2')),
        isTrue);
    expect(PlayRules.isVideoItem(MediaItem(mediaType: 'image/png', mediaUrl: 'https://x/a.png')),
        isFalse);
    expect(
        PlayRules.isVideoItem(MediaItem(mediaType: 'content', settings: Settings(kind: 'image'))),
        isFalse);
  });

  group('PopTarget.of', () {
    const lib = '11111111-2222-4333-8444-555555555555';
    const inst = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';

    test('a library item is reported under its item_id', () {
      final t = PopTarget.of(MediaItem(mediaType: 'image/png', itemId: lib), 'camp')!;
      expect(t.contentId, lib);
      expect(t.entityType, isNull);
    });

    test('nothing for text, shapes, ads, ad creatives, nested layouts, campaigns', () {
      expect(PopTarget.of(MediaItem(mediaType: 'text'), 'camp'), isNull);
      expect(PopTarget.of(MediaItem(mediaType: 'ad_slot', itemId: lib), 'camp'), isNull);
      expect(PopTarget.of(MediaItem(mediaType: 'image/png', id: 'x_ad_slot_1', itemId: lib), 'camp'),
          isNull);
      expect(
          PopTarget.of(MediaItem(mediaType: 'image/png', id: 'slot_creative', itemId: lib), 'camp'),
          isNull);
      expect(PopTarget.of(MediaItem(mediaType: 'campaign', itemId: lib), 'camp'), isNull);
      expect(PopTarget.of(MediaItem(mediaType: 'composition', itemId: lib), 'camp'), isNull);
      expect(
          PopTarget.of(
              MediaItem(mediaType: 'image/png', itemId: lib, zones: [Zone(mediaItems: [])]), 'camp'),
          isNull);
    });

    test('a web app or Photo Wall is reported as web_app under its instance id', () {
      final byUrl = PopTarget.of(
          MediaItem(
              mediaType: 'web_app_instance',
              mediaUrl: 'http://127.0.0.1:3002/v1/web-app-instance-offline/$inst/download?v=3'),
          'camp')!;
      expect(byUrl.contentId, inst);
      expect(byUrl.entityType, 'web_app');

      // Published on its own: the campaign id carries the instance id.
      final own = PopTarget.of(MediaItem(mediaType: 'web_app_instance'), 'web_app_instance_$inst')!;
      expect(own.contentId, inst);

      // An instance URL without an item_id is a web app too.
      final bare = PopTarget.of(
          MediaItem(mediaType: 'unknown', mediaUrl: 'https://api/v1/web-app-instance-offline/$inst'),
          'camp')!;
      expect(bare.entityType, 'web_app');

      expect(PopTarget.of(MediaItem(mediaType: 'web_app_instance'), 'camp'), isNull,
          reason: 'no id to report it under');
    });

    test('a web app on a layout canvas', () {
      final frame = PopTarget.of(
          MediaItem(
              mediaType: 'content',
              settings: Settings(
                  kind: 'web-app-iframe',
                  iframeSrc: 'https://api/v1/web-app-instance-offline/$inst?v=1')),
          'camp')!;
      expect(frame.contentId, inst);
      expect(frame.entityType, 'web_app');

      final byContentId = PopTarget.of(
          MediaItem(
              mediaType: 'content', settings: Settings(kind: 'web-app-iframe', contentId: inst)),
          'camp')!;
      expect(byContentId.contentId, inst);
    });

    test('webAppInstanceIdFrom', () {
      expect(PopTarget.webAppInstanceIdFrom('https://a/v1/web-app-instance-offline/$inst/download'),
          inst);
      expect(PopTarget.webAppInstanceIdFrom('https://a/v1/web-app-instance-offline//$inst#x'), inst);
      expect(PopTarget.webAppInstanceIdFrom('https://a/v1/content/$inst'), isNull);
      expect(PopTarget.webAppInstanceIdFrom(null), isNull);
    });
  });

  group('TriggerPlays', () {
    const id = '11111111-2222-4333-8444-555555555555';

    test('reason from how the trigger fired', () {
      expect(TriggerPlays.reason('on_demand'), 'on_demand');
      expect(TriggerPlays.reason('local_api'), 'api');
      expect(TriggerPlays.reason('api x'), 'api');
      expect(TriggerPlays.reason('specific_time 10:00'), 'trigger');
      expect(TriggerPlays.reason('interactivity_timeout'), 'trigger');
      expect(TriggerPlays.reason('touch'), 'interactivity');
      expect(TriggerPlays.reason('keyboard F1'), 'interactivity');
    });

    test('library items get their item_id from id; others are left alone', () {
      final zones = [
        {
          'mediaItems': [
            {'id': id, 'mediaType': 'image/png'},
            {'id': id, 'mediaType': 'web_app_instance'},
            {'id': 'abc_ad_slot', 'mediaType': 'ad_slot'},
            {'id': 'not-a-uuid', 'mediaType': 'image/png'},
            {'id': id, 'item_id': 'kept', 'mediaType': 'image/png'},
            {
              'mediaType': 'composition',
              'zones': [
                {
                  'mediaItems': [
                    {'id': id, 'mediaType': 'video/mp4'}
                  ]
                }
              ]
            },
          ]
        }
      ];
      TriggerPlays.nameLibraryItems(zones);
      final items = zones.first['mediaItems'] as List;
      expect(items[0]['item_id'], id);
      expect((items[1] as Map).containsKey('item_id'), isFalse);
      expect((items[2] as Map).containsKey('item_id'), isFalse);
      expect((items[3] as Map).containsKey('item_id'), isFalse);
      expect(items[4]['item_id'], 'kept');
      final nested = ((items[5]['zones'] as List).first['mediaItems'] as List).first as Map;
      expect(nested['item_id'], id);
      TriggerPlays.nameLibraryItems(null);
      TriggerPlays.nameLibraryItems('x');
    });

    test('trigger plays are filed under the interactivity id', () {
      expect(TriggerPlays.interactivityIdFrom('interactivity_${id}_trig_content'), id);
      expect(TriggerPlays.interactivityIdFrom('interactivity_short'), isNull);
      expect(TriggerPlays.interactivityIdFrom('camp'), isNull);
      expect(TriggerPlays.interactivityIdFrom(null), isNull);
    });
  });

  group('PlayTurns', () {
    tearDown(() => PlayTurns.instance.reset());

    test('the loop turn and trigger content on top of it', () {
      final turns = PlayTurns.instance;
      var changes = 0;
      void listener() => changes++;
      turns.addListener(listener);
      turns.startMain('camp', 30);
      expect(turns.main!.endsAt, turns.main!.startedAt.add(const Duration(seconds: 30)));
      turns.startMain('camp', null);
      expect(turns.main!.endsAt, isNull, reason: 'alone in the rotation: no end');
      expect(turns.triggerShowing, isFalse);
      turns.startTrigger(15, 'on_demand');
      expect(turns.triggerShowing, isTrue);
      expect(turns.trigger!.reason, 'on_demand');
      turns.endTrigger();
      turns.endTrigger();
      expect(turns.triggerShowing, isFalse);
      expect(changes, 4);
      turns.removeListener(listener);
    });
  });

  test('WindowVisibility reports changes only', () {
    final v = WindowVisibility.instance;
    var changes = 0;
    void listener() => changes++;
    v.addListener(listener);
    v.set(true);
    v.set(true);
    expect(v.minimised, isTrue);
    v.set(false);
    expect(changes, 2);
    v.removeListener(listener);
  });
}
