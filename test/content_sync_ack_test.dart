import 'package:digital_signage/services/mqtt_client_service.dart';
import 'package:digital_signage/utils/content_sync_ack.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final push = {'action': 'publish_campaign', 'sync_id': 's-1', 'data': {}};

  test('applied: ok with the push action and sync_id', () {
    expect(contentSyncedAck(push), {
      'action': 'content_synced',
      'status': 'ok',
      'received_action': 'publish_campaign',
      'sync_id': 's-1',
    });
  });

  test('held for the download rules: status held, same sync_id', () {
    final ack = contentSyncedAck(push, held: true);
    expect(ack['status'], 'held');
    expect(ack['sync_id'], 's-1');
    expect(ack.containsKey('error'), isFalse);
  });

  test('an error wins over held and is cut to 500 characters', () {
    final ack = contentSyncedAck(push, error: 'x' * 900, held: true);
    expect(ack['status'], 'error');
    expect((ack['error'] as String).length, 500);
  });

  test('no sync_id from an older backend: none in the answer', () {
    final ack = contentSyncedAck({'action': 'publish_playlist'}, held: true);
    expect(ack.containsKey('sync_id'), isFalse);
    expect(ack['received_action'], 'publish_playlist');
  });

  test('playing line: the backend PLAYBACK_LOG wording, id only when known', () {
    expect(playingCampaignLine(' Promo ', 'c-1'), 'Playing campaign: Promo (c-1)');
    expect(playingCampaignLine('Menu', null), 'Playing campaign: Menu');
    expect(playingCampaignLine('Menu', '  '), 'Playing campaign: Menu');
    expect(RegExp(r'^(Playing campaign: |Current Campaign$)')
        .hasMatch(playingCampaignLine(null, null)), isTrue);
  });

  test('Last Will: session and when this connection connected', () {
    final at = DateTime.fromMillisecondsSinceEpoch(42000);
    expect(offlineWillPayload('s9', at),
        {'status': 'offline', 'session': 's9', 'connected_at': 42000});
  });

  test('keep-alive is 30 s (sent in CONNECT, never left at 0)', () {
    expect(mqttKeepAliveSeconds, 30);
  });
}
