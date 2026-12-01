import 'dart:convert';

import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/utils/zone_canvas.dart';
import 'package:flutter_test/flutter_test.dart';

/// Payloads shaped exactly like the backend's campaign-player.service output
/// (getAllPlayerCampaigns, getCampaignMediaForPlaylist,
/// getCompositionMediaForPlaylist, buildZonePlaylistItems), for the cases
/// verified on Android: items inside playlists with device tag rules, and
/// web apps, compositions and campaigns inside playlists.

Map<String, dynamic> image(String id, String itemId, {List<Map>? rules}) => {
      'id': id,
      'item_id': itemId,
      'mediaType': 'image/png',
      'mediaUrl': 'https://cdn.example/$itemId.png',
      'settings': {'duration': 10, 'transition': 'fade-in'},
      'schedule': rules == null
          ? {'always_play': true, 'restrictions': []}
          : {'always_play': false, 'restrictions': rules},
    };

final nestedCampaign = {
  'id': 'campaign_camp-b',
  'mediaType': 'campaign',
  'settings': {'duration': 18, 'transition': 'fade-in', 'loop': true},
  'schedule': {'always_play': true, 'restrictions': []},
  'canvas': {'width': 1280, 'height': 720},
  'zones': [
    {
      'id': 1, 'x': 676, 'y': 0, 'width': 604, 'height': 353,
      'mediaItems': [image('zone1_media1', 'content-desert')],
    },
    {'id': 2, 'x': 0, 'y': 0, 'width': 678, 'height': 383, 'mediaItems': []},
  ],
};

final composition = {
  'id': 'composition_comp-1',
  'mediaType': 'composition',
  'settings': {
    'duration': 12,
    'transition': 'none',
    'loop': false,
    'composition': {
      'id': 'comp-1',
      'name': 'Menu board',
      'width': 1920,
      'height': 1080,
      'org_id': 'org-1',
      'objects': [
        {
          'id': 'obj-text',
          'type': 'text',
          'x': 100, 'y': 100, 'width': 600, 'height': 120,
          'properties': {
            'text': 'Today',
            'fontSize': 48,
            'dataFeed': {'feedId': 'feed-1', 'columnId': 'col-1', 'rowMode': 'all', 'step': 1, 'cycleDuration': 5},
          },
        },
        {
          'id': 'obj-img',
          'type': 'content',
          'x': 800, 'y': 100, 'width': 600, 'height': 400,
          'properties': {'kind': 'image/png', 'download_url': 'https://cdn.example/dish.png'},
        },
      ],
    },
  },
  'schedule': {'always_play': true, 'restrictions': []},
};

final webApp = {
  'id': 'web-1',
  'mediaType': 'web_app_instance',
  'mediaUrl': 'https://api.example/v1/web-app-instance-offline/web-1?v=1',
  'settings': {'duration': 15},
  'schedule': {
    'always_play': false,
    'restrictions': [
      {'type': 'player_tag', 'operator': 'is', 'values': ['lobby']},
    ],
  },
};

Map<String, dynamic> publish(List<Map<String, dynamic>> campaigns) => {
      'action': 'publish_campaign',
      'sender': 'signagex_web',
      'data': {'success': true, 'message': 'ok', 'playerCampaigns': campaigns},
    };

List<Campaign> parse(Map<String, dynamic> message) => normalizeCampaignResponse(
      campaignModelFromJson(jsonEncode(message)),
      message,
    ).data!.playerCampaigns!;

void main() {
  test('a playlist published to the screen keeps every item, its rules, item ids and canvas', () {
    final playlist = {
      'playback_type': 'campaign',
      'campaign_id': 'playlist-1',
      'campaign_name': 'Test GIF|MOV|BMP|MP4 contents',
      'campaign_tags': ['test'],
      'player_tags': ['lobby'],
      'is_paused': false,
      'resolution': {'width': 1920, 'height': 1080},
      'campaign_schedule': {'always_play': true, 'restrictions': []},
      'campaign_settings': {'transition': 'fade-in', 'duration': 55, 'loop': true},
      'zones': [
        {
          'id': 1, 'x': 0, 'y': 0, 'width': 1920, 'height': 1080,
          'mediaItems': [
            image('zone1_media1', 'content-gif', rules: [
              {'type': 'player_tag', 'operator': 'is', 'values': ['lobby']},
            ]),
            webApp,
            composition,
            nestedCampaign,
          ],
        },
      ],
    };

    final campaigns = parse(publish([playlist]));
    // The composition inside the playlist plays there only: it is not added
    // to the screen's rotation as a campaign of its own.
    expect(campaigns.map((x) => x.campaignId), ['playlist-1']);
    final c = campaigns.single;
    expect(c.playerTags, ['lobby']);
    expect(c.campaignTags, ['test']);

    final items = c.zones!.single.mediaItems!;
    expect(items.map((m) => m.mediaType),
        ['image/png', 'web_app_instance', 'composition', 'campaign']);

    // The device tag rule on the first item (what "inner playlist tags" use).
    expect(items[0].itemId, 'content-gif');
    expect(items[0].schedule!.alwaysPlay, isFalse);
    expect(items[0].schedule!.restrictions!.single.type, 'player_tag');
    expect(items[0].schedule!.restrictions!.single.values, ['lobby']);

    // The web app keeps its own rule and address.
    expect(items[1].mediaUrl, contains('/web-app-instance-offline/web-1'));
    expect(items[1].schedule!.restrictions!.single.values, ['lobby']);

    // The composition resolves to positioned elements, the text one bound to its feed.
    final comp = resolveCompositionMediaItem(items[2], campaigns);
    expect(comp.zones, isNotNull);
    expect(comp.zones!.length, greaterThanOrEqualTo(2));
    final bound = comp.zones!
        .expand((z) => z.mediaItems ?? const <MediaItem>[])
        .where((m) => m.dataFeed != null);
    expect(bound.single.dataFeed!['feedId'], 'feed-1');

    // The nested campaign keeps its canvas and its items' ids after the
    // composition merge (they used to be dropped by rebuilt items).
    final nested = items[3];
    expect(nested.canvas!.width, 1280);
    expect(nested.zones!.first.mediaItems!.single.itemId, 'content-desert');
    final space = ZoneCanvas.resolve(canvas: nested.canvas, zones: nested.zones);
    expect([space!.width, space.height], [1280, 720]);
  });

  test('a campaign whose zone holds a playlist of campaigns, web apps and compositions', () {
    final campaign = {
      'playback_type': 'campaign',
      'campaign_id': 'camp-root',
      'campaign_name': 'Playlist nested with a campaign',
      'campaign_tags': ['nested playlist'],
      'player_tags': ['lobby'],
      'is_paused': false,
      'resolution': {'width': 1280, 'height': 720},
      'canvas': {'width': 720, 'height': 1280},
      'campaign_schedule': {'always_play': true, 'restrictions': []},
      'campaign_settings': {'transition': 'none', 'duration': 17, 'loop': true},
      'zones': [
        {
          'id': 1, 'x': 0, 'y': 0, 'width': 720, 'height': 640,
          // buildZonePlaylistItems: playlist order, the zone timeline's length.
          'mediaItems': [
            {...nestedCampaign, 'id': 'zone1_media2_campaign', 'settings': {'duration': 14}},
            {...webApp, 'id': 'zone1_media3_webapp'},
            {...composition, 'id': 'zone1_media4_composition'},
            image('zone1_media5', 'content-bmp'),
          ],
        },
        {'id': 2, 'x': 0, 'y': 640, 'width': 720, 'height': 640, 'mediaItems': []},
      ],
    };

    final c = parse(publish([campaign])).single;
    // A portrait layout scales from its canvas, not the landscape resolution.
    final space = ZoneCanvas.resolve(canvas: c.canvas, fallback: c.resolution, zones: c.zones);
    expect([space!.width, space.height], [720, 1280]);

    final items = c.zones!.first.mediaItems!;
    expect(items.map((m) => m.mediaType),
        ['campaign', 'web_app_instance', 'composition', 'image/png']);
    expect(items[0].canvas!.width, 1280);
    expect(items[0].zones!.first.mediaItems!.single.itemId, 'content-desert');
    expect(items[3].itemId, 'content-bmp');
    // The zone with nothing in it stays (an empty zone, not a missing one).
    expect(c.zones!.length, 2);
  });

  test('an older backend without canvas or item ids still parses as before', () {
    final c = parse(publish([
      {
        'playback_type': 'campaign',
        'campaign_id': 'old',
        'resolution': {'width': 1920, 'height': 1080},
        'campaign_schedule': {'always_play': true},
        'campaign_settings': {'duration': 10},
        'zones': [
          {
            'id': 1, 'x': 0, 'y': 0, 'width': 1920, 'height': 1080,
            'mediaItems': [
              {'id': 'zone1_media1', 'mediaType': 'video/mp4', 'mediaUrl': 'https://cdn.example/a.mp4'},
            ],
          },
        ],
      }
    ])).single;
    expect(c.canvas, isNull);
    final item = c.zones!.single.mediaItems!.single;
    expect(item.itemId, isNull);
    expect(item.schedule!.alwaysPlay, isTrue);
  });
}
