import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:digital_signage/services/remote_crypto.dart';
import 'package:digital_signage/services/remote_view_v2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

class FakeInput implements RemoteInput {
  final calls = <String>[];
  @override
  Future<void> click(int x, int y) async => calls.add('click $x,$y');
  @override
  Future<void> drag(int x1, int y1, int x2, int y2, Duration hold) async =>
      calls.add('drag $x1,$y1>$x2,$y2 ${hold.inMilliseconds}');
  @override
  Future<void> type(String text) async => calls.add('type $text');
  @override
  Future<void> back() async => calls.add('back');
  @override
  Future<void> front() async => calls.add('front');
  @override
  Future<void> restartPlayer() async => calls.add('restart');
  @override
  Future<bool> reboot() async {
    calls.add('reboot');
    return true;
  }
}

/// Builds commands exactly as signageX-backend remote-view.service.ts does.
class FakeBackend {
  FakeBackend(this.server);
  final RsaIdentity server;
  final frameKey = RemoteCrypto.randomBytes(32);

  String envelope(String deviceKey, Map<String, dynamic> payload,
      {bool badSignature = false}) {
    final device = RemoteCrypto.publicKeyFromSpki(deviceKey);
    final body = {
      'wrapped_key': base64.encode(RemoteCrypto.oaepEncrypt(device, frameKey)),
      ...payload,
    };
    final messageKey = RemoteCrypto.randomBytes(32);
    final iv = RemoteCrypto.randomBytes(12);
    final encrypted = RemoteCrypto.gcmEncrypt(
        messageKey, iv, Uint8List.fromList(utf8.encode(jsonEncode(body))), null);
    final data = base64.encode(utf8.encode(jsonEncode({
      'key': base64.encode(RemoteCrypto.oaepEncrypt(device, messageKey)),
      'iv': base64.encode(iv),
      'ciphertext': base64.encode(encrypted),
    })));
    var signature = RemoteCrypto.sign(
        server.privateKey, Uint8List.fromList(ascii.encode(data)));
    if (badSignature) signature = Uint8List.fromList([...signature]..[0] ^= 1);
    return jsonEncode(
        {'action': 'remote_v2', 'data': data, 'signature': base64.encode(signature)});
  }

  /// Opens a device box as the backend's receipt() and the browser do.
  Map<String, dynamic> open(String devicePublic, String payload) {
    final box = jsonDecode(payload) as Map<String, dynamic>;
    expect(box['action'], 'sealed_v2');
    final ok = RemoteCrypto.verify(
        RemoteCrypto.publicKeyFromSpki(devicePublic),
        Uint8List.fromList(
            utf8.encode('${box['stream_id']}\n${box['iv']}\n${box['data']}')),
        base64.decode(box['signature'] as String));
    expect(ok, isTrue, reason: 'device signature');
    return jsonDecode(utf8.decode(RemoteCrypto.gcmDecrypt(
        frameKey,
        base64.decode(box['iv'] as String),
        base64.decode(box['data'] as String),
        Uint8List.fromList(utf8.encode(box['stream_id'] as String))))) as Map<String, dynamic>;
  }
}

void main() {
  late RsaIdentity server;
  late Directory dir;
  late RemoteViewV2 remote;
  late FakeInput input;
  late FakeBackend backend;
  late List<(String, String, bool)> published;
  var now = 1800000000000;
  var revision = now;

  setUpAll(() => server = RemoteCrypto.generateIdentity());

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rv2_test');
    input = FakeInput();
    published = [];
    now = 1800000000000;
    revision = now;
    backend = FakeBackend(server);
    remote = RemoteViewV2(
      directory: dir,
      input: input,
      serverKey: server.publicSpki,
      clockMs: () => now,
    )
      ..playerCode = 'zz0001'
      ..publish = ((suffix, payload, retained) =>
          published.add((suffix, payload, retained)))
      ..capture = (() => RemoteFrame(img.Image(width: 1920, height: 1080),
          left: 0, top: 0));
    await remote.load();
  });

  tearDown(() async {
    remote.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Map<String, dynamic> lease(
          {String stream = 's1',
          int viewers = 1,
          String controller = 'sess',
          int epoch = 1,
          Map<String, dynamic>? input,
          int? rev}) =>
      {
        'protocol': 2,
        'player_code': 'zz0001',
        'stream_id': stream,
        'revision': rev ?? ++revision,
        'controller_epoch': epoch,
        'controller': controller,
        'session_id': 'sess',
        'viewers': viewers,
        'quality': 'low',
        'issued_at': now,
        'expires_at': now + (input != null ? 5000 : 30000),
        'lease_until': now + 30000,
        'command_id': 'cmd-${revision + 1}',
        if (input != null) 'input': input,
      };

  List<Map<String, dynamic>> events() => [
        for (final (suffix, payload, _) in published)
          if (suffix == 'remote/v2/events')
            backend.open(remote.publicKey!, payload)
      ];

  test('crypto building blocks interoperate', () {
    final spki = server.publicSpki;
    expect(RemoteCrypto.publicKeyFromSpki(spki).modulus, server.modulus);
    // The packaged trust anchor parses as RSA-2048.
    expect(RemoteCrypto.publicKeyFromSpki(remoteViewServerKey).modulus!.bitLength,
        2048);
    final key = RemoteCrypto.randomBytes(32);
    final iv = RemoteCrypto.randomBytes(12);
    final aad = Uint8List.fromList(utf8.encode('stream'));
    final sealed = RemoteCrypto.gcmEncrypt(key, iv, Uint8List.fromList([1, 2, 3]), aad);
    expect(sealed.length, 3 + 16);
    expect(RemoteCrypto.gcmDecrypt(key, iv, sealed, aad), [1, 2, 3]);
    expect(() => RemoteCrypto.gcmDecrypt(key, iv, sealed, null), throwsA(anything));
  });

  test('an unpaired screen never announces or accepts commands', () async {
    expect(
        remoteViewAllowedFor(
            paired: null, code: 'ec9d3e', connected: true, stoppedOrPairing: false),
        isFalse);
    expect(
        remoteViewAllowedFor(
            paired: false, code: 'ec9d3e', connected: true, stoppedOrPairing: false),
        isFalse);
    expect(
        remoteViewAllowedFor(
            paired: true, code: '', connected: true, stoppedOrPairing: false),
        isFalse);
    expect(
        remoteViewAllowedFor(
            paired: true, code: 'zz0001', connected: false, stoppedOrPairing: false),
        isFalse);
    expect(
        remoteViewAllowedFor(
            paired: true, code: 'zz0001', connected: true, stoppedOrPairing: true),
        isFalse);
    expect(
        remoteViewAllowedFor(
            paired: true, code: 'zz0001', connected: true, stoppedOrPairing: false),
        isTrue);
    remote.allowed = () => false;
    remote.announce();
    expect(published, isEmpty);
    expect(await remote.receive(backend.envelope(remote.publicKey!, lease())), isFalse);
    expect(published, isEmpty);
  });

  test('announces a retained public identity, kept across restarts', () async {
    remote.announce();
    final (suffix, payload, retained) = published.single;
    expect(suffix, 'remote/v2/hello');
    expect(retained, isTrue);
    final hello = jsonDecode(payload);
    expect(hello['action'], 'remote_hello');
    expect(hello['protocol'], 2);
    expect(hello['device_key'], remote.publicKey);
    final again = RemoteViewV2(directory: dir, input: input, serverKey: server.publicSpki);
    await again.load();
    expect(again.publicKey, remote.publicKey);
  });

  test('a signed lease starts the stream; frames and receipts are sealed', () async {
    expect(await remote.receive(backend.envelope(remote.publicKey!, lease())), isTrue);
    expect(remote.active, isTrue);
    expect(events().single['result'], 'accepted');
    await remote.tickCapture();
    final frame = published.where((p) => p.$1 == 'remote').single;
    expect(frame.$3, isFalse, reason: 'frames are never retained');
    final opened = backend.open(remote.publicKey!, frame.$2);
    expect(opened['action'], 'image');
    expect(opened['input_width'], 1920);
    expect(opened['can_reboot'], isTrue);
    final jpeg = img.decodeJpg(base64.decode(opened['img_url'] as String))!;
    expect(jpeg.width, 800, reason: 'low quality is 800 px');
  });

  test('rejects retained, unsigned, replayed, expired and foreign commands', () async {
    final key = remote.publicKey!;
    expect(await remote.receive(backend.envelope(key, lease()), retained: true), isFalse);
    expect(await remote.receive(backend.envelope(key, lease(), badSignature: true)), isFalse);
    expect(await remote.receive(backend.envelope(key, lease()..['player_code'] = 'other')), isFalse);
    expect(await remote.receive(backend.envelope(key, lease()..['expires_at'] = now - 1)), isFalse);
    expect(await remote.receive(backend.envelope(key, lease()..['expires_at'] = now + 60000)), isFalse);
    final ok = lease();
    expect(await remote.receive(backend.envelope(key, ok)), isTrue);
    // The same revision again: never executes twice (re-acknowledged only).
    published.clear();
    expect(await remote.receive(backend.envelope(key, ok)), isFalse);
    expect(events().single['result'], 'accepted');
    expect(await remote.receive(backend.envelope(key, lease(rev: (ok['revision'] as int) - 5))), isFalse);
    // An older controller epoch on the same stream cannot come back.
    expect(await remote.receive(backend.envelope(key, lease(epoch: 0))), isFalse);
    // The revision fence survives a restart.
    final again = RemoteViewV2(directory: dir, input: input, serverKey: server.publicSpki, clockMs: () => now)
      ..playerCode = 'zz0001';
    await again.load();
    expect(again.revision, ok['revision']);
  });

  test('a click on a fresh frame lands on the mapped pixel; stale frames refuse', () async {
    final key = remote.publicKey!;
    await remote.receive(backend.envelope(key, lease()));
    await remote.tickCapture();
    final frame = backend.open(key, published.where((p) => p.$1 == 'remote').last.$2);
    published.clear();
    await remote.receive(backend.envelope(key, lease(input: {
      'action': 'click', 'x': 0.5, 'y': 0.25, 'frame_id': frame['frame_id']
    })));
    expect(input.calls, ['click 960,270']);
    expect(events().last['result'], 'executed');
    await remote.receive(backend.envelope(key, lease(input: {
      'action': 'click', 'x': 0.5, 'y': 0.5, 'frame_id': 'unknown'
    })));
    expect(events().last['result'], 'stale_frame');
    await remote.receive(backend.envelope(key, lease(input: {'action': 'send_text', 'message': 'hi'})));
    expect(input.calls.last, 'type hi');
    await remote.receive(backend.envelope(key, lease(input: {'action': 'press_home'})));
    expect(input.calls.last, 'front');
  });

  test('only the current controller may send input', () async {
    final key = remote.publicKey!;
    await remote.receive(backend.envelope(key, lease()));
    published.clear();
    await remote.receive(backend.envelope(key, lease(controller: 'someone-else', input: {'action': 'press_back'})));
    expect(events().last['result'], 'expired');
    expect(input.calls, isEmpty);
  });

  test('restart and reboot need confirmation; the receipt comes first', () async {
    final key = remote.publicKey!;
    await remote.receive(backend.envelope(key, lease()));
    published.clear();
    await remote.receive(backend.envelope(key, lease(input: {'action': 'reboot_device'})));
    expect(events().last['result'], 'unsupported_or_invalid');
    await remote.receive(backend.envelope(key, lease(input: {'action': 'restart_player', 'confirmed': true})));
    expect(events().last['result'], 'executed');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(input.calls, ['restart']);
  });

  test('the last viewer leaving stops capture with a complete summary', () async {
    final key = remote.publicKey!;
    await remote.receive(backend.envelope(key, lease()));
    published.clear();
    await remote.receive(backend.envelope(key, lease(viewers: 0)));
    expect(remote.active, isFalse);
    final summary = events().firstWhere((e) => e['action'] == 'remote_summary');
    expect(summary['reason'], 'last_viewer_left');
    expect(summary['complete'], isTrue);
    published.clear();
    await remote.tickCapture();
    expect(published, isEmpty);
  });
}
