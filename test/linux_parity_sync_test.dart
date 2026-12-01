import 'dart:convert';

import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/services/player_attributes.dart';
import 'package:digital_signage/utils/restriction_rules.dart';
import 'package:digital_signage/utils/zone_canvas.dart';
import 'package:digital_signage/utils/media_items.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Android / Windows parity fixes brought to Linux (PLAYER_PARITY_STATUS
/// 2026-11-27, "What Linux needs").
void main() {
  group('date rules mean what the backend writes', () {
    final now = DateTime(2026, 11, 30, 15, 0);

    test('on: today is one of the listed days, not "on or after"', () {
      expect(dateIsOneOf(['2026-11-30'], now), isTrue);
      expect(dateIsOneOf(['2026-11-29'], now), isFalse);
      expect(dateIsOneOf(['2026-11-28', '2026-11-30T00:00:00Z'], now), isTrue);
    });

    test('not on: none of the listed days, every day checked', () {
      expect(!dateIsOneOf(['2026-11-29', '2026-11-30'], now), isFalse);
      expect(!dateIsOneOf(['2026-11-29'], now), isTrue);
    });

    test('is after / is before are strict', () {
      expect(dateIsAfter('2026-11-30', now), isFalse);
      expect(dateIsAfter('2026-11-29', now), isTrue);
      expect(dateIsBefore('2026-11-30', now), isFalse);
      expect(dateIsBefore('2026-12-01', now), isTrue);
      expect(dateIsAfter('not a date', now), isFalse);
    });

    test('NOT negates, AND and OR do not', () {
      expect(applyLogicOperator('NOT', true), isFalse);
      expect(applyLogicOperator(' not ', false), isTrue);
      expect(applyLogicOperator('AND', true), isTrue);
      expect(applyLogicOperator('OR', false), isFalse);
      expect(applyLogicOperator(null, true), isTrue);
    });
  });

  group('time windows', () {
    DateTime at(int h, int m) => DateTime(2026, 11, 30, h, m);

    test('a day window', () {
      expect(timeIsBetween(at(9, 0), at(17, 0), at(9, 0)), isTrue);
      expect(timeIsBetween(at(9, 0), at(17, 0), at(17, 0)), isTrue);
      expect(timeIsBetween(at(9, 0), at(17, 0), at(17, 1)), isFalse);
      expect(timeIsBetween(at(9, 0), at(17, 0), at(8, 59)), isFalse);
    });

    test('an overnight window (22:00 to 06:00) wraps past midnight', () {
      expect(timeIsBetween(at(22, 0), at(6, 0), at(23, 30)), isTrue);
      expect(timeIsBetween(at(22, 0), at(6, 0), at(2, 0)), isTrue);
      expect(timeIsBetween(at(22, 0), at(6, 0), at(6, 0)), isTrue);
      expect(timeIsBetween(at(22, 0), at(6, 0), at(12, 0)), isFalse);
      expect(timeIsBetween(at(22, 0), at(6, 0), at(21, 59)), isFalse);
    });
  });

  group('device attribute rules compare with case, as on Android and Windows', () {
    Object? lookup(String key) => {'mode': 'Open', 'temp': 21.5}[key];

    test('is / is not / contains', () {
      expect(PlayerAttributes.evaluate('is', ['mode', 'Open'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('is', ['mode', 'open'], lookup), isFalse);
      expect(PlayerAttributes.evaluate('is-not', ['mode', 'open'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('contains', ['mode', 'pe'], lookup), isTrue);
      expect(PlayerAttributes.evaluate('contains', ['mode', 'PE'], lookup), isFalse);
    });

    test('numbers are unaffected', () {
      expect(PlayerAttributes.evaluate('greater_than', ['temp', '20'], lookup), isTrue);
    });
  });

  group('layouts use their real size (ZoneCanvas)', () {
    CampaignZone zone(int x, int y, int w, int h) => CampaignZone(x: x, y: y, width: w, height: h);

    test('a portrait canvas wins over the landscape resolution', () {
      final size = ZoneCanvas.resolve(
        canvas: Resolution(width: 1080, height: 1920),
        fallback: Resolution(width: 1920, height: 1080),
        zones: [zone(0, 0, 1080, 960), zone(0, 960, 1080, 960)],
      );
      expect([size?.width, size?.height], [1080, 1920]);
    });

    test('the resolution when there is no canvas and the zones fit', () {
      final size = ZoneCanvas.resolve(
        fallback: Resolution(width: 1920, height: 1080),
        zones: [zone(0, 0, 960, 540)],
      );
      expect([size?.width, size?.height], [1920, 1080]);
    });

    test('a canvas the zones overflow grows to the furthest edge, nothing cut off', () {
      final size = ZoneCanvas.resolve(
        canvas: Resolution(width: 1000, height: 1000),
        zones: [zone(0, 0, 1200, 500)],
      );
      expect([size?.width, size?.height], [1200, 1000]);
    });

    test('a nested campaign with no size uses the furthest zone edge', () {
      final size = ZoneCanvas.resolve(zones: [zone(0, 0, 800, 600), zone(800, 0, 400, 300)]);
      expect([size?.width, size?.height], [1200, 600]);
      expect(ZoneCanvas.resolve(), isNull);
    });

    test('canvas arrives on campaigns and on nested campaign items, and survives a round trip', () {
      final campaign = Campaign.fromJson({
        'campaign_id': 'c1',
        'canvas': {'width': 1080, 'height': 1920},
        'resolution': {'width': '1920', 'height': '1080'},
      });
      expect([campaign.canvas?.width, campaign.canvas?.height], [1080, 1920]);
      expect(Campaign.fromJson(campaign.toJson()).canvas?.height, 1920);

      final item = MediaItem.fromJson({
        'id': 'nested',
        'mediaType': 'campaign',
        'canvas': {'width': 1080, 'height': 1920},
        'zones': [
          {'id': 1, 'x': 0, 'y': 0, 'width': 1080, 'height': 1920},
        ],
      });
      expect(item.canvas?.height, 1920);
      expect(MediaItem.fromJson(item.toJson()).canvas?.width, 1080);
    });
  });

  group('nested campaigns do not restart on every rebuild', () {
    Map<String, dynamic> itemJson(String id, int duration) => {
          'id': id,
          'mediaType': 'image',
          'mediaUrl': 'https://cdn.example.com/$id.jpg',
          'settings': {'duration': duration},
        };

    test('freshly built lists with the same items are the same', () {
      final a = [MediaItem.fromJson(itemJson('a', 10)), MediaItem.fromJson(itemJson('b', 10))];
      final b = [MediaItem.fromJson(itemJson('a', 10)), MediaItem.fromJson(itemJson('b', 10))];
      expect(identical(a, b), isFalse);
      expect(sameMediaItems(a, b), isTrue);
    });

    test('a real change still restarts', () {
      final a = [MediaItem.fromJson(itemJson('a', 10))];
      expect(sameMediaItems(a, [MediaItem.fromJson(itemJson('a', 20))]), isFalse);
      expect(sameMediaItems(a, [MediaItem.fromJson(itemJson('b', 10))]), isFalse);
      expect(sameMediaItems(a, []), isFalse);
    });
  });

  group('a composition inside a campaign zone plays only there', () {
    Map<String, dynamic> composition(String id) => {
          'id': id,
          'mediaType': 'composition',
          'settings': {'duration': 10},
          'zones': [
            {
              'id': 1, 'x': 0, 'y': 0, 'width': 960, 'height': 1080,
              'mediaItems': [{'id': '$id-l', 'mediaType': 'image', 'mediaUrl': 'https://cdn.example.com/l.jpg'}],
            },
            {
              'id': 2, 'x': 960, 'y': 0, 'width': 960, 'height': 1080,
              'mediaItems': [{'id': '$id-r', 'mediaType': 'image', 'mediaUrl': 'https://cdn.example.com/r.jpg'}],
            },
          ],
        };

    Map<String, dynamic> payload({bool declared = false}) => {
          'action': 'publish_campaign',
          'data': {
            'player_campaigns': [
              {
                'campaign_id': 'main',
                'campaign_name': 'Main',
                'resolution': {'width': 1920, 'height': 1080},
                'campaign_schedule': {'always_play': true},
                'zones': [
                  {
                    'id': 1, 'x': 0, 'y': 0, 'width': 1920, 'height': 1080,
                    'mediaItems': [composition('inside')],
                  },
                ],
              },
            ],
            if (declared)
              'compositions': [
                {
                  'campaign_id': 'composition_promo',
                  'campaign_name': 'Promo',
                  'playback_type': 'composition',
                  'resolution': {'width': 1920, 'height': 1080},
                  'zones': composition('promo')['zones'],
                },
              ],
          },
        };

    List<String?> rotation(Map<String, dynamic> raw) {
      final model = CampaignResponse.fromJson(jsonDecode(jsonEncode(raw)));
      return normalizeCampaignResponse(model, raw).data?.playerCampaigns?.map((c) => c.campaignId).toList() ?? [];
    }

    test('it is not added to the rotation on its own', () {
      expect(rotation(payload()), ['main']);
    });

    test('a composition the backend lists on its own still joins the rotation', () {
      expect(rotation(payload(declared: true)), ['main', 'composition_promo']);
    });
  });
}
