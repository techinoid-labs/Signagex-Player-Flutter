import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/services/content_pop.dart';
import 'package:digital_signage/services/pop_signing.dart';
import 'package:digital_signage/services/proof_screenshots.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

const _key = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('pop_v2_test'));
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('signature = hex(HMAC_SHA256(key bytes, ts.player_code.payload))', () {
    final keyBytes = [
      for (var i = 0; i < _key.length; i += 2)
        int.parse(_key.substring(i, i + 2), radix: 16)
    ];
    final expected = Hmac(sha256, keyBytes)
        .convert(utf8.encode('1793577600.ABC123.[]'))
        .toString();
    expect(PopSigning.sign(_key, 1793577600, 'ABC123', '[]'), expected);
    expect(PopSigning.isValidKey(_key), isTrue);
    expect(PopSigning.isValidKey('abc'), isFalse);
  });

  test('key: asked once, stored, reused; 409 without a key stays unsigned',
      () async {
    var calls = 0;
    PopKey make(int status) => PopKey(
          storageDir: () async => dir,
          post: (url, body) async {
            calls++;
            expect(url.path, endsWith('/player/pop-key'));
            expect(jsonDecode(body), {'player_code': 'ABC123'});
            return http.Response(
                status == 201 ? jsonEncode({'key': _key}) : '{"code":"key_exists"}',
                status);
          },
        );
    final first = make(201);
    expect(await first.key('ABC123'), _key);
    expect(await first.key('ABC123'), _key);
    expect(calls, 1);
    // A restart reads it from disk.
    final again = make(201);
    expect(await again.key('ABC123'), _key);
    expect(calls, 1);

    await dir.delete(recursive: true);
    await dir.create();
    final lost = make(409);
    expect(await lost.key('ABC123'), isNull);
    expect(await lost.key('ABC123'), isNull, reason: 'not asked again at once');
    expect(calls, 2);
  });

  test('content proof of play is signed (v2) once there is a key', () async {
    final sent = <Map<String, dynamic>>[];
    final key = PopKey(
        storageDir: () async => dir,
        post: (url, body) async => http.Response(jsonEncode({'key': _key}), 201));
    final pop = ContentProofOfPlay(
      storageDir: () async => dir,
      clock: () => DateTime.utc(2026, 11, 27, 10),
      popKey: key,
      post: (url, body) async {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        sent.add(decoded);
        final contents = jsonDecode(decoded['contents_json'] as String) as List;
        return http.Response(
            jsonEncode({
              'results': [for (final _ in contents) {'recorded': 1}]
            }),
            201);
      },
    )..playerCode = () => 'ABC123';
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    await pop.flush();
    final body = sent.single;
    expect(body['player_code'], 'ABC123');
    expect(body.containsKey('contents'), isFalse);
    final ts = body['ts'] as int;
    expect(body['signature'],
        PopSigning.sign(_key, ts, 'ABC123', body['contents_json'] as String));
    final entry = (jsonDecode(body['contents_json'] as String) as List).single;
    expect(entry['client_event_id'], isNotEmpty);
    expect(pop.pending, isEmpty);
  });

  test('a 401 keeps the plays and re-checks the key', () async {
    var keyCalls = 0;
    final key = PopKey(
        storageDir: () async => dir,
        post: (url, body) async {
          keyCalls++;
          return http.Response(jsonEncode({'key': _key}), 201);
        });
    final pop = ContentProofOfPlay(
      storageDir: () async => dir,
      popKey: key,
      post: (url, body) async =>
          http.Response('{"code":"bad_signature"}', 401),
    )..playerCode = () => 'ABC123';
    await pop.record(itemId: 'c1', status: 'completed', seconds: 10);
    await pop.flush();
    expect(pop.pending, hasLength(1));
    await pop.flush();
    expect(keyCalls, 2);
  });

  test('lost key: warns once in Device Events, asks every 9 minutes, says when restored',
      () async {
    var now = DateTime.utc(2026, 12, 24, 10);
    var status = 409;
    var calls = 0;
    final logs = <List<String>>[];
    final key = PopKey(
      storageDir: () async => dir,
      clock: () => now,
      post: (url, body) async {
        calls++;
        return http.Response(
            status == 201 ? jsonEncode({'key': _key}) : '{"code":"key_exists"}', status);
      },
    )..deviceLog = (m, t) => logs.add([t, m]);

    expect(await key.key('ABC123'), isNull);
    expect(key.keyLost, isTrue);
    expect(logs, [
      ['warning', PopKey.lostKeyMessage]
    ]);
    // Each unsigned batch is refused (signature_required): no extra requests.
    await key.rejected('signature_required');
    now = now.add(const Duration(minutes: 5));
    expect(await key.key('ABC123'), isNull);
    expect(calls, 1);
    now = now.add(const Duration(minutes: 4, seconds: 1));
    expect(await key.key('ABC123'), isNull);
    expect(calls, 2);
    expect(logs, hasLength(1), reason: 'warned once');

    // Reset in the CMS: the next ask gets a key.
    status = 201;
    now = now.add(PopKey.retryAfterConflict);
    expect(await key.key('ABC123'), _key);
    expect(key.keyLost, isFalse);
    expect(logs.last, ['info', PopKey.restoredMessage]);
    expect(PopKey.lostKeyMessage, contains('Reset reporting key'));
  });

  test('bad_signature drops the stored key and asks for a new one at once', () async {
    var calls = 0;
    final keys = [_key, 'ff' * 32];
    final key = PopKey(
      storageDir: () async => dir,
      post: (url, body) async => http.Response(jsonEncode({'key': keys[calls++]}), 201),
    );
    expect(await key.key('ABC123'), _key);
    await key.rejected('stale_signature');
    // Only re-checked: the server hands the same key or a 409.
    await key.rejected('bad_signature');
    expect(File('${dir.path}${Platform.pathSeparator}pop_key.json').existsSync(), isFalse);
    expect(await key.key('ABC123'), 'ff' * 32);
    expect(calls, 2);
  });

  test('ad proof of play carries one client_event_id through retries', () {
    final request = AdProofOfPlayRequest(
      playerCode: 'P',
      adCampaignId: 'a',
      campaignId: 'c',
      adCampaignItemId: 'i',
      contentId: 'x',
      slotTimelineId: 's',
      adZoneId: 'z',
      zoneId: 1,
      zoneName: 'Z',
      creativeName: 'n',
      creativeUrl: 'u',
      mediaType: 'image',
      status: 'completed',
      durationSeconds: 5,
      completionPercent: 100,
      playedAt: '2026-11-27T10:00:00.000Z',
    );
    final id = request.toJson()['client_event_id'] as String;
    expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
        .hasMatch(id), isTrue);
    // Queued and read back for a retry: the same id.
    expect(AdProofOfPlayRequest.fromJson(request.toJson()).clientEventId, id);
    expect(newClientEventId(), isNot(newClientEventId()));
  });

  group('proof screenshots', () {
    test('requested screenshot is a small JPEG uploaded with the request id',
        () async {
      final requests = <http.MultipartRequest>[];
      final shots = ProofScreenshots(
        storageDir: () async => dir,
        retryDelay: Duration.zero,
        send: (req) async {
          requests.add(req);
          return 201;
        },
      )
        ..playerCode = (() => 'ABC123')
        ..capture = () => img.Image(width: 3840, height: 2160);
      expect(await shots.takeNow({'request_id': 'r1', 'campaign_id': 'c1'}),
          isTrue);
      final req = requests.single;
      expect(req.url.path, endsWith('/player/screenshot'));
      expect(req.fields['player_code'], 'ABC123');
      expect(req.fields['reason'], 'requested');
      expect(req.fields['request_id'], 'r1');
      expect(req.fields['campaign_id'], 'c1');
      expect(req.fields.containsKey('signature'), isFalse);
      final file = req.files.single;
      expect(file.field, 'image');
      expect(file.length, lessThanOrEqualTo(ProofScreenshots.maxBytes));
      final jpeg = ProofScreenshots.shrink(img.Image(width: 3840, height: 2160))!;
      final decoded = img.decodeJpg(jpeg)!;
      expect(decoded.width, 1280);
    });

    test('retries a server error, gives up on 400; skipped when not allowed',
        () async {
      var calls = 0;
      var status = 500;
      final shots = ProofScreenshots(
        storageDir: () async => dir,
        retryDelay: Duration.zero,
        send: (req) async {
          calls++;
          return status;
        },
      )
        ..playerCode = (() => 'ABC123')
        ..capture = () => img.Image(width: 64, height: 64);
      expect(await shots.takeNow({}), isFalse);
      expect(calls, ProofScreenshots.maxAttempts);
      calls = 0;
      status = 400;
      await shots.takeNow({});
      expect(calls, 1);
      shots.allowed = () => false;
      calls = 0;
      await shots.takeNow({});
      expect(calls, 0);
    });

    test('a schedule is saved, resumed after a restart and stopped by 0',
        () async {
      final shots = ProofScreenshots(storageDir: () async => dir);
      await shots.applySchedule({
        'interval_minutes': 30,
        'until': DateTime.now().add(const Duration(days: 1)).toUtc().toIso8601String(),
      });
      expect(shots.scheduled, isTrue);
      final restarted = ProofScreenshots(storageDir: () async => dir);
      await restarted.start();
      expect(restarted.scheduled, isTrue);
      await restarted.applySchedule({'interval_minutes': 0});
      expect(restarted.scheduled, isFalse);
      await shots.applySchedule({'interval_minutes': 0});
      final third = ProofScreenshots(storageDir: () async => dir);
      await third.start();
      expect(third.scheduled, isFalse);
      // Already over: nothing runs.
      expect(
          ScreenshotSchedule.fromMessage({
            'interval_minutes': 5,
            'until': '2020-01-01T00:00:00Z'
          })!
              .isOver(DateTime.now()),
          isTrue);
    });
  });
}
