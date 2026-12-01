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
    // Changed after it was built: a new id, so a retry is never skipped.
    expect(c1['client_event_id'], isNot(firstId));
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
}
