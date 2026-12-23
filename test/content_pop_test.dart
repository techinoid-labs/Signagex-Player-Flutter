import 'dart:convert';
import 'dart:io';

import 'package:digital_signage/services/content_pop.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  late Directory dir;
  late List<Map<String, dynamic>> sent;
  late http.Response Function(Map<String, dynamic> body) reply;
  var now = DateTime.utc(2026, 11, 27, 10);

  ContentProofOfPlay make() => ContentProofOfPlay(
        storageDir: () async => dir,
        clock: () => now,
        post: (url, body) async {
          expect(url.path, endsWith('/v1/player/content-proof-of-play'));
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          sent.add(decoded);
          return reply(decoded);
        },
      )..playerCode = () => 'ABC123';

  http.Response okFor(Map<String, dynamic> body) => http.Response(
      jsonEncode({
        'success': true,
        'results': [
          for (final _ in body['contents'] as List) {'recorded': 1}
        ],
      }),
      201);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('content_pop_test');
    sent = [];
    reply = okFor;
    now = DateTime.utc(2026, 11, 27, 10);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('plays of the same item, day and status are added together', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    final firstId = pop.pending.single['client_event_id'];
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    await pop.record(itemId: 'c1', status: 'partial', seconds: 4, completionPercent: 40);
    await pop.record(itemId: 'c2', status: 'completed', seconds: 5);

    final entries = pop.pending;
    expect(entries, hasLength(3));
    final c1 = entries.firstWhere((e) => e['content_id'] == 'c1' && e['status'] == 'completed');
    expect(c1['play_count'], 2);
    expect(c1['playback_time'], 20.0);
    // Never sent yet: the entry keeps its id (it is sealed once offered).
    expect(c1['client_event_id'], firstId);
    expect(c1['played_at'], '2026-11-27T10:00:00.000Z');
  });

  test('nothing is recorded without an item_id or with an unknown status', () async {
    final pop = make();
    await pop.record(itemId: null, status: 'completed', seconds: 10);
    await pop.record(itemId: '  ', status: 'completed', seconds: 10);
    await pop.record(itemId: 'c1', status: 'skipped', seconds: 10);
    expect(pop.pending, isEmpty);
  });

  test('sends the contract body and removes what the backend confirmed', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, zoneId: 2, campaignId: 'camp');
    await pop.flush();

    expect(sent, hasLength(1));
    expect(sent.single['player_code'], 'ABC123');
    final entry = (sent.single['contents'] as List).single as Map;
    // Only contract fields go over REST (it rejects anything else).
    expect(entry.keys.toSet(), {
      'content_id', 'play_count', 'playback_time', 'played_at', 'status',
      'playback_reason', 'client_event_id', 'zone_id', 'campaign_id',
    });
    expect(sent.single.containsKey('action'), isFalse);
    // Unsigned bodies say who sent them too.
    expect(sent.single['sender'], 'windows');
    expect(pop.pending, isEmpty);
  });

  test('keeps the batch on a network error and retries with the same ids', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    final id = pop.pending.single['client_event_id'];
    reply = (_) => throw const SocketException('offline');
    await pop.flush();
    expect(pop.pending.single['client_event_id'], id);

    reply = okFor;
    await pop.flush();
    expect(((sent.last['contents'] as List).single as Map)['client_event_id'], id);
    expect(pop.pending, isEmpty);
  });

  test('drops entries the backend says can never be stored, keeps the rest', () async {
    final pop = make();
    await pop.record(itemId: 'gone', status: 'completed', seconds: 10);
    await pop.record(itemId: 'busy', status: 'completed', seconds: 10);
    reply = (_) => http.Response(
        jsonEncode({
          'success': false,
          'results': [
            {'error': 'Content not found for id gone'},
            {'error': 'connection reset'},
          ],
        }),
        400);
    await pop.flush();
    expect(pop.pending.map((e) => e['content_id']), ['busy']);
  });

  test('a validation error drops the batch; "Player not found" keeps it', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    reply = (_) => http.Response(jsonEncode({'message': 'Player not found'}), 400);
    await pop.flush();
    expect(pop.pending, hasLength(1));

    reply = (_) => http.Response(jsonEncode({'message': ['property x should not exist']}), 400);
    await pop.flush();
    expect(pop.pending, isEmpty);
  });

  test('the queue survives a restart, and plays older than 30 days are dropped', () async {
    final first = make();
    await first.record(itemId: 'c1', status: 'completed', seconds: 10);
    now = DateTime.utc(2026, 11, 28, 10);
    await first.record(itemId: 'c2', status: 'completed', seconds: 10);

    final reopened = make();
    reply = (_) => throw const SocketException('offline');
    await reopened.flush();
    expect(reopened.pending.map((e) => e['content_id']).toSet(), {'c1', 'c2'});

    // 30 days back is 28 Nov 09:00: c1 (27 Nov) is too old, c2 (28 Nov 10:00) is not.
    now = DateTime.utc(2026, 12, 28, 9);
    final later = make();
    await later.flush();
    expect(later.pending.map((e) => e['content_id']), ['c2']);
  });

  test('nothing is sent without a player code', () async {
    final pop = make()..playerCode = () => '';
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    await pop.flush();
    expect(sent, isEmpty);
    expect(pop.pending, hasLength(1));
  });

  test('plays of different campaigns or playlists are never added together', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, campaignId: 'A');
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, campaignId: 'B');
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, campaignId: 'A', sourcePlaylistId: 'P');
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, campaignId: 'A');
    final entries = pop.pending;
    expect(entries, hasLength(3));
    final a = entries.firstWhere((e) => e['campaign_id'] == 'A' && e['source_playlist_id'] == null);
    expect(a['play_count'], 2);
    expect(entries.where((e) => e['source_playlist_id'] == 'P'), hasLength(1));
  });

  test('an entry offered to the backend takes no more plays (sealed)', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    final id = pop.pending.single['client_event_id'];
    reply = (_) => throw const SocketException('offline');
    await pop.flush();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    final entries = pop.pending;
    expect(entries, hasLength(2));
    final first = entries.firstWhere((e) => e['client_event_id'] == id);
    expect(first['play_count'], 1, reason: 'the retry is the same message');

    reply = okFor;
    await pop.flush();
    final bodies = (sent.last['contents'] as List).cast<Map>();
    expect(bodies.map((e) => e['client_event_id']), contains(id));
    expect(pop.pending, isEmpty);
  });

  test('partial plays send their average percent; failures their reason', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'partial', seconds: 2, completionPercent: 20);
    await pop.record(itemId: 'c1', status: 'partial', seconds: 6, completionPercent: 60);
    await pop.record(itemId: 'c1', status: 'partial', seconds: 1, completionPercent: 0);
    await pop.record(itemId: 'c2', status: 'failed', seconds: 0, errorMessage: 'video_error: x.mp4');
    await pop.record(itemId: 'c2', status: 'failed', seconds: 0, errorMessage: 'file_missing: x.mp4');
    await pop.record(itemId: 'c3', status: 'completed', seconds: 5, errorMessage: 'ignored');
    final entries = pop.pending;
    final partial = entries.firstWhere((e) => e['content_id'] == 'c1');
    expect(partial['play_count'], 3);
    // 20, 60 and 1 (a partial is never 0 %): 27.
    expect(partial['completion_percent'], 27);
    expect(entries.where((e) => e['content_id'] == 'c2'), hasLength(2),
        reason: 'one entry per failure reason');
    expect(entries.firstWhere((e) => e['content_id'] == 'c3').containsKey('error_message'), isFalse);

    await pop.flush();
    final wire = (sent.single['contents'] as List).cast<Map>();
    expect(wire.every((e) => e.keys.every((k) => !(k as String).startsWith('_'))), isTrue,
        reason: 'local bookkeeping never goes over the wire');
  });

  test('played_at is when the play started; merged entries keep the latest start', () async {
    final pop = make();
    now = DateTime.utc(2026, 11, 27, 10, 5);
    await pop.record(
        itemId: 'c1', status: 'completed', seconds: 10, playedAt: DateTime.utc(2026, 11, 27, 10, 0, 10));
    await pop.record(
        itemId: 'c1', status: 'completed', seconds: 10, playedAt: DateTime.utc(2026, 11, 27, 10, 0, 50));
    await pop.record(
        itemId: 'c1', status: 'completed', seconds: 10, playedAt: DateTime.utc(2026, 11, 27, 10, 0, 30));
    expect(pop.pending.single['played_at'], '2026-11-27T10:00:50.000Z');

    // A play that started before midnight UTC is filed under that day.
    now = DateTime.utc(2026, 11, 28, 0, 0, 5);
    await pop.record(
        itemId: 'c1', status: 'completed', seconds: 10, playedAt: DateTime.utc(2026, 11, 27, 23, 59, 58));
    expect(pop.pending.single['play_count'], 4);
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    expect(pop.pending, hasLength(2));
  });

  test('web apps go as entity_type web_app with the playlist they came from', () async {
    final pop = make();
    await pop.record(
        itemId: 'inst-1', status: 'completed', seconds: 30, entityType: 'web_app', sourcePlaylistId: 'pl-1');
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10, entityType: 'something');
    await pop.flush();
    final wire = (sent.single['contents'] as List).cast<Map>();
    final app = wire.firstWhere((e) => e['content_id'] == 'inst-1');
    expect(app['entity_type'], 'web_app');
    expect(app['source_playlist_id'], 'pl-1');
    expect(wire.firstWhere((e) => e['content_id'] == 'c1').containsKey('entity_type'), isFalse);
  });

  test('unknown reasons are sent as scheduled; trigger reasons are kept', () async {
    final pop = make();
    for (final r in ['on_demand', 'api', 'trigger', 'interactivity', 'nonsense']) {
      await pop.record(itemId: 'c1', status: 'completed', seconds: 1, reason: r);
    }
    expect(pop.pending.map((e) => e['playback_reason']).toSet(),
        {'on_demand', 'api', 'trigger', 'interactivity', 'scheduled'});
  });

  test('entries saved by an older build are sent as they are, never added to', () async {
    final file = File('${dir.path}${Platform.pathSeparator}content_proof_of_play_queue.json');
    await file.writeAsString(jsonEncode([
      {
        'content_id': 'c1',
        'play_count': 3,
        'playback_time': 30.0,
        'played_at': '2026-11-27T09:00:00.000Z',
        'status': 'completed',
        'playback_reason': 'scheduled',
        'client_event_id': 'old-id',
        '_day': '2026-11-27',
      }
    ]));
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    final entries = pop.pending;
    expect(entries, hasLength(2));
    expect(entries.firstWhere((e) => e['client_event_id'] == 'old-id')['play_count'], 3);
  });

  test('a refused signature keeps the plays', () async {
    final pop = make();
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    reply = (_) => http.Response('{"code":"signature_required"}', 401);
    await pop.flush();
    expect(pop.pending, hasLength(1));
  });

  test('nothing is recorded under a clock that was never set', () async {
    final pop = make();
    await pop.record(
        itemId: 'c1', status: 'completed', seconds: 10, playedAt: DateTime.utc(1970, 1, 1));
    expect(pop.pending, isEmpty);
  });
}
