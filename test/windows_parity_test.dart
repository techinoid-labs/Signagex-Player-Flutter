import 'dart:convert';
import 'dart:ui' show Size;

import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/services/content_resend.dart';
import 'package:digital_signage/services/now_playing.dart';
import 'package:digital_signage/services/on_demand_state.dart';
import 'package:digital_signage/services/player_attributes.dart';
import 'dart:io';
import 'package:digital_signage/utils/restriction_rules.dart';
import 'package:digital_signage/utils/ad_frequency.dart';
import 'package:digital_signage/utils/zone_canvas.dart';
import 'package:flutter_test/flutter_test.dart';

CampaignZone zone(int x, int y, int w, int h) =>
    CampaignZone(id: 1, x: x, y: y, width: w, height: h, mediaItems: const []);

Resolution res(int w, int h) => Resolution(width: w, height: h);

void main() {
  group('ZoneCanvas (same rules as Android ZoneCanvas.kt)', () {
    // A portrait 1080 layout (two stacked zones) as the backend sends it.
    final portraitZones = [zone(0, 0, 1080, 960), zone(0, 960, 1080, 960)];

    test('a portrait layout scales from its canvas, not the landscape resolution', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1080, 1920), fallback: res(1920, 1080), zones: portraitZones);
      expect([r!.width, r.height], [1080, 1920]);
    });

    test('a landscape layout is unchanged', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1920, 1080),
          fallback: res(1920, 1080),
          zones: [zone(0, 0, 960, 1080), zone(960, 0, 960, 1080)]);
      expect([r!.width, r.height], [1920, 1080]);
    });

    test('a payload without a canvas keeps using the resolution', () {
      final r = ZoneCanvas.resolve(
          canvas: null, fallback: res(1920, 1080), zones: [zone(0, 0, 1920, 1080)]);
      expect([r!.width, r.height], [1920, 1080]);
    });

    test('zones that stop short of the canvas edge keep their margins', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1080, 1920), zones: [zone(80, 0, 920, 1920)]);
      expect([r!.width, r.height], [1080, 1920]);
    });

    test('a nested campaign without a canvas uses the furthest zone edge, as before', () {
      final r = ZoneCanvas.resolve(
          zones: [zone(0, 0, 640, 720), zone(640, 0, 640, 720)]);
      expect([r!.width, r.height], [1280, 720]);
    });

    test('zones saved in another space fall back to the resolution when they fit it', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1080, 1920),
          fallback: res(1920, 1080),
          zones: [zone(0, 0, 1920, 540), zone(0, 540, 1920, 540)]);
      expect([r!.width, r.height], [1920, 1080]);
    });

    test('zones bigger than every size grow the canvas so nothing is cut off', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1080, 1920),
          fallback: res(1920, 1080),
          zones: [zone(0, 0, 1200, 2000)]);
      expect([r!.width, r.height], [1200, 2000]);
    });

    test('editor rounding past the edge still fits', () {
      final r = ZoneCanvas.resolve(
          canvas: res(1080, 1920), zones: [zone(0, 0, 1081, 1921)]);
      expect([r!.width, r.height], [1080, 1920]);
    });

    test('nothing to measure gives null (the caller keeps the screen size)', () {
      expect(ZoneCanvas.resolve(canvas: res(0, 0), zones: const []), isNull);
    });
  });

  group('playbackAreaSize (CMS rotation)', () {
    test('90 and 270 degrees swap the sides; 0 and 180 do not', () {
      const window = Size(1920, 1080);
      expect(playbackAreaSize(window, 0), window);
      expect(playbackAreaSize(window, 90), const Size(1080, 1920));
      expect(playbackAreaSize(window, 180), window);
      expect(playbackAreaSize(window, 270), const Size(1080, 1920));
      expect(playbackAreaSize(window, -90), const Size(1080, 1920));
    });
  });

  group('canvas in the payload', () {
    test('is read from a campaign and from a nested campaign item, and kept on save', () {
      final campaign = Campaign.fromJson({
        'playback_type': 'campaign',
        'campaign_id': 'c',
        'resolution': {'width': 1920, 'height': 1080},
        'canvas': {'width': 1080, 'height': 1920},
        'zones': [
          {
            'id': 1,
            'x': 0,
            'y': 0,
            'width': 1080,
            'height': 960,
            'mediaItems': [
              {
                'id': 'm',
                'mediaType': 'campaign',
                'canvas': {'width': 1280, 'height': '720'},
                'zones': [
                  {'id': 1, 'x': 0, 'y': 0, 'width': 1280, 'height': 720, 'mediaItems': []}
                ],
              }
            ],
          }
        ],
      });
      expect([campaign.canvas!.width, campaign.canvas!.height], [1080, 1920]);
      final item = campaign.zones!.first.mediaItems!.first;
      expect([item.canvas!.width, item.canvas!.height], [1280, 720]);

      final reread = Campaign.fromJson(
          jsonDecode(jsonEncode(campaign.toJson())) as Map<String, dynamic>);
      expect([reread.canvas!.width, reread.canvas!.height], [1080, 1920]);
    });

    test('older payloads without a canvas still parse', () {
      final campaign = Campaign.fromJson({
        'campaign_id': 'c',
        'resolution': {'width': 1920, 'height': 1080},
        'zones': [],
      });
      expect(campaign.canvas, isNull);
      expect(campaign.resolution!.width, 1920);
    });
  });

  group('date rules (the meanings the backend writes them in)', () {
    final now = DateTime(2026, 11, 27, 15, 30);

    test('on: today is one of the listed days, not "on or after"', () {
      expect(dateIsOneOf(['2026-11-27'], now), isTrue);
      expect(dateIsOneOf(['2026-11-20'], now), isFalse);
      expect(dateIsOneOf(['2026-11-25', '2026-11-27'], now), isTrue);
    });

    test('not-on: every listed day is excluded ("don\'t play between A and B")', () {
      final days = ['2026-11-26', '2026-11-27', '2026-11-28'];
      expect(!dateIsOneOf(days, now), isFalse);
      expect(!dateIsOneOf(['2026-11-26'], now), isTrue);
    });

    test('is-after and is-before are strict', () {
      expect(dateIsAfter('2026-11-27', now), isFalse);
      expect(dateIsAfter('2026-11-26', now), isTrue);
      expect(dateIsBefore('2026-11-27', now), isFalse);
      expect(dateIsBefore('2026-11-28', now), isTrue);
    });

    test('an ISO date-time counts by its day; junk never matches', () {
      expect(dateIsOneOf(['2026-11-27T00:00:00.000'], now), isTrue);
      expect(dateIsOneOf(['soon'], now), isFalse);
      expect(dateIsAfter('soon', now), isFalse);
    });

    test('a NOT rule is negated; anything else is left alone', () {
      expect(applyLogicOperator('NOT', true), isFalse);
      expect(applyLogicOperator(' not ', false), isTrue);
      expect(applyLogicOperator('AND', true), isTrue);
      expect(applyLogicOperator(null, false), isFalse);
    });
  });

  group('unchanged re-sends', () {
    final stored = jsonEncode({
      'action': 'publish_campaign',
      'data': {
        'playerCampaigns': [
          {'campaign_id': 'a', 'zones': []}
        ],
        'success': true,
      },
    });

    test('the same content in another key order is not a new publish', () {
      expect(
          sameContent(stored, {
            'action': 'publish_campaign',
            'resend': true,
            'data': {
              'success': true,
              'playerCampaigns': [
                {'zones': [], 'campaign_id': 'a'}
              ],
            },
          }),
          isTrue);
    });

    test('changed content is a new publish', () {
      expect(
          sameContent(stored, {
            'action': 'publish_campaign',
            'data': {
              'success': true,
              'playerCampaigns': [
                {'campaign_id': 'b', 'zones': []}
              ],
            },
          }),
          isFalse);
    });
  });
  group('on demand (CMS "How to play it: on demand")', () {
    test('an on-demand item is read from the payload', () {
      final c = Campaign.fromJson({'campaign_id': 'c', 'play_mode': 'on_demand', 'zones': []});
      expect(c.isOnDemand, isTrue);
      expect(Campaign.fromJson({'campaign_id': 'c', 'zones': []}).isOnDemand, isFalse);
    });

    test('stays out of the rotation until asked for, then is the only item', () {
      final state = OnDemandState();
      expect(state.allows('a', false), isTrue);
      expect(state.allows('od', true), isFalse);
      state.start('od', 2, 'play', DateTime(2026, 11, 27, 10));
      expect(state.allows('od', true), isTrue);
      expect(state.allows('a', false), isFalse);
    });

    test('ends after its loops, or at midnight when repeat is 0', () {
      final state = OnDemandState()..start('od', 2, 'play', DateTime(2026, 11, 27, 10));
      state.countPlay();
      expect(state.expireIfDone(DateTime(2026, 11, 27, 10, 1)), isFalse);
      state.countPlay();
      expect(state.expireIfDone(DateTime(2026, 11, 27, 10, 2)), isTrue);
      expect(state.active, isFalse);

      state.start('od', 0, 'play', DateTime(2026, 11, 27, 23));
      expect(state.expireIfDone(DateTime(2026, 11, 27, 23, 59)), isFalse);
      expect(state.expireIfDone(DateTime(2026, 11, 28, 0, 0)), isTrue);
    });
  });

  group('now_playing', () {
    test('reports the campaign on screen, sent as windows', () {
      final m = NowPlaying.campaign(
          campaignId: 'c1',
          name: 'Lobby',
          reason: 'on_demand',
          startedAt: DateTime.fromMillisecondsSinceEpoch(1000),
          durationSeconds: 15,
          zoneCount: 2,
          sentAt: DateTime.fromMillisecondsSinceEpoch(2000));
      expect(m['action'], 'now_playing');
      expect(m['sender'], 'windows');
      expect((m['data'] as Map)['key'], 'c1');
      expect((m['data'] as Map)['reason'], 'on_demand');
      expect(NowPlaying.keyFor('t1', 'create_interactivity'), 'interactivity_t1');
    });
  });
  group('device attributes (player_attribute rules)', () {
    test('operators follow Android (case-sensitive text, numbers as numbers)', () {
      Object? lookup(String k) => const {'temp': 21.5, 'mode': 'promo', 'flag': true}[k];
      expect(PlayerAttributes.evaluate('is', ['mode', 'promo'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('is', ['mode', 'Promo'], lookup), isFalse);
      expect(PlayerAttributes.evaluate('is', ['temp', '21.50'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('is', ['flag', 'true'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('is-not', ['mode', 'promo'], lookup), isFalse);
      expect(PlayerAttributes.evaluate('greater-than', ['temp', '20'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('is-between', ['temp', '30', '10'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('empty', ['missing'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('not-empty', ['missing'], lookup), isFalse);
      // No value yet: only "empty" matches, so a "play only when" rule waits.
      expect(PlayerAttributes.evaluate('is-not', ['missing', 'x'], lookup), isFalse);
      expect(PlayerAttributes.evaluate('contains', ['missing', 'x'], lookup), isFalse);
    });

    test('CMS values: newer wins, removed keys go, and they survive a restart', () async {
      final dir = await Directory.systemTemp.createTemp('attrs_test');
      try {
        final attrs = PlayerAttributes.instance;
        await attrs.load(directory: dir);
        attrs.clear();
        attrs.applyFromCms({
          'attrs': {
            'mode': {'value': 'promo', 'updated_at': '2026-11-27T10:00:00Z', 'source': 'manual'},
            'temp': {'value': 20, 'updated_at': '2026-11-27T10:00:00Z', 'source': 'manual'},
          }
        });
        attrs.applyFromCms({
          'attrs': {
            'mode': {'value': 'old', 'updated_at': '2026-11-26T10:00:00Z', 'source': 'manual'},
          },
          'removed': ['temp'],
        });
        expect(attrs.matches('is', ['mode', 'promo']), isTrue);
        expect(attrs.values.containsKey('temp'), isFalse);
        // Saved in the background: wait for it (up to 5 s).
        final file = File('${dir.path}${Platform.pathSeparator}attrs.json');
        for (var i = 0; i < 50 && !file.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(file.existsSync(), isTrue);
        attrs.clear();
      } finally {
        // The last save may still hold the file for a moment on Windows.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
  });
  group('ad hourly cap (same rules as Android AdFrequencyPolicy)', () {
    // Friday 27 Nov 2026 10:30 local (ISO weekday 5).
    final now = DateTime(2026, 11, 27, 10, 30);
    final weekdayMornings = <Map>[
      {'days': [1, 2, 3, 4, 5], 'from': '06:00', 'to': '12:00', 'plays_per_hour': 4},
    ];

    test('the cap of the rule covering now; none outside every rule', () {
      expect(AdFrequencyPolicy.playsPerHourNow(weekdayMornings, now), 4);
      expect(AdFrequencyPolicy.playsPerHourNow(weekdayMornings, DateTime(2026, 11, 27, 12, 0)), isNull);
      expect(AdFrequencyPolicy.playsPerHourNow(weekdayMornings, DateTime(2026, 11, 29, 10, 0)), isNull);
    });

    test('overlapping rules: the most generous wins; no cap means every loop', () {
      final rules = <Map>[
        ...weekdayMornings,
        {'days': [], 'from': '00:00', 'to': '24:00', 'plays_per_hour': 10},
      ];
      expect(AdFrequencyPolicy.playsPerHourNow(rules, now), 10);
      rules.add({'days': [5], 'from': '10:00', 'to': '11:00'});
      expect(AdFrequencyPolicy.playsPerHourNow(rules, now), isNull);
    });

    test('blocks at the cap and spreads plays over the hour', () {
      expect(AdFrequencyPolicy.blockReason(cap: null, playsThisHour: 99, lastPlayStart: null, now: now), isNull);
      expect(AdFrequencyPolicy.blockReason(cap: 4, playsThisHour: 4, lastPlayStart: null, now: now), 'hourly_cap');
      // 4 an hour = one every 15 min (a little early is fine).
      expect(AdFrequencyPolicy.blockReason(
          cap: 4, playsThisHour: 1, lastPlayStart: now.subtract(const Duration(minutes: 5)), now: now), 'spacing');
      expect(AdFrequencyPolicy.blockReason(
          cap: 4, playsThisHour: 1, lastPlayStart: now.subtract(const Duration(minutes: 14)), now: now), isNull);
      expect(AdFrequencyPolicy.blockReason(cap: 0, playsThisHour: 0, lastPlayStart: null, now: now), 'no_plays_allowed');
    });

    test('the ad_slot rules are read from the payload', () {
      final item = MediaItem.fromJson({
        'id': 'zone1_media1',
        'mediaType': 'ad_slot',
        'ad_slot': {
          'slot_timeline_id': 's1',
          'schedule': {'rules': weekdayMornings},
          'items': [],
        },
      });
      expect(item.adScheduleRules, hasLength(1));
      expect(item.adScheduleRules!.first['plays_per_hour'], 4);
    });
  });
}
