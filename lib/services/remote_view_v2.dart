import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:pointycastle/export.dart' show RSAPublicKey;

import 'remote_crypto.dart';

/// The backend's remote-view signing key (public, SPKI DER, base64). The
/// same trust anchor the Linux and Android players ship. A local test
/// backend with its own key is reached by building with
/// `--dart-define=REMOTE_VIEW_PUBLIC_KEY=<base64 SPKI>`.
const String _packagedServerKey =
    'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAsEJfK9Jr9KvAj7656FpxrwGDC3LckOE/pxML3CXazXslmGRRbf9gHJM0SMRw8NlGTdkTWL/NGGNTIUPkF1XiBW7S8FlVkYHGjQtQuiB5u7pX0aUx5F41liax27RGu/xF3WOmOJXhPgDMzv/J1SEgNEFpqCVYFkS6W17AhNa66brQW+3Kk13Obc7zUxO+Q7iLLgV4/SdDInn32ohWRe15+Cqxmv1sbCpVc4fRoI6Y5ggupq9TgtO+gE0iJLp4iZJuf0GaGc8zirTMH+0wAtvbzE1j41lHTjaA3Esga5LPEtS/D0SF8wQKyJm+gRh/O/c+c4r4eM4znoMdYSXGDmNihQIDAQAB';
const String remoteViewServerKey = String.fromEnvironment(
    'REMOTE_VIEW_PUBLIC_KEY',
    defaultValue: _packagedServerKey);

/// Remote View v2 runs (announces its identity, obeys commands, sends
/// frames) only on a PAIRED screen with a code, connected, and not on the
/// stopped or pairing screens. An unpaired screen never announces.
bool remoteViewAllowedFor({
  required bool? paired,
  required String code,
  required bool connected,
  required bool stoppedOrPairing,
}) =>
    paired == true && code.isNotEmpty && connected && !stoppedOrPairing;

/// What a remote command can do on the machine. Coordinates are pixels on
/// the captured frame.
abstract class RemoteInput {
  Future<void> click(int x, int y);
  Future<void> drag(int x1, int y1, int x2, int y2, Duration hold);
  Future<void> type(String text);
  Future<void> back();

  /// Brings the player to the front (Home / Resume).
  Future<void> front();
  Future<void> restartPlayer();
  Future<bool> reboot();
}

/// One captured frame and where it sits on the desktop.
class RemoteFrame {
  RemoteFrame(this.image, {this.left = 0, this.top = 0});
  final img.Image image;
  final int left;
  final int top;
}

/// Remote View v2 on the device, the same protocol as the Linux adapter
/// (origin/linux linux/packaging/kiosk/remote_view_agent.py) and Android:
/// - publishes its public identity, retained, on `{code}/remote/v2/hello`;
/// - accepts only backend-signed, encrypted, unexpired, newer-revision
///   commands on `{code}/remote/v2/command` (never retained ones);
/// - while a viewer's lease runs, sends one encrypted, signed frame a second
///   on `{code}/remote`, and signed receipts on `{code}/remote/v2/events`;
/// - stops when the last lease ends.
class RemoteViewV2 {
  RemoteViewV2({
    required this.directory,
    required this.input,
    String? serverKey,
    int Function()? clockMs,
    this.protect,
    this.unprotect,
    this.sender = 'windows',
  })  : _serverKey = RemoteCrypto.publicKeyFromSpki(serverKey ?? remoteViewServerKey),
        _clockMs = clockMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Directory directory;
  final RemoteInput input;
  final RSAPublicKey _serverKey;
  final int Function() _clockMs;
  final String sender;

  /// Wraps the stored private key (DPAPI on Windows).
  final Uint8List Function(Uint8List)? protect;
  final Uint8List Function(Uint8List)? unprotect;

  /// (topic suffix, payload, retained): 'remote', 'remote/v2/events' or
  /// 'remote/v2/hello', relative to the player code.
  void Function(String suffix, String payload, bool retained)? publish;
  RemoteFrame? Function()? capture;
  bool Function() allowed = () => true;
  void Function()? onBack;
  Future<void> Function(String message, String type)? event;

  /// Capabilities advertised in each frame.
  bool canReboot = true;

  RsaIdentity? _identity;
  String? get publicKey => _identity?.publicSpki;
  final Stopwatch _mono = Stopwatch()..start();
  double get _now => _mono.elapsedMilliseconds / 1000;

  int revision = 0;
  bool active = false;
  String stream = '';
  Uint8List? _key;
  String? controller;
  int epoch = 0;
  double deadline = 0;
  double _started = 0;
  int sequence = 0;
  bool high = false;
  int upload = 0, download = 0, dropped = 0;
  final String boot = _uuid();
  final LinkedHashMap<String, (double, String)> _frames = LinkedHashMap();
  final LinkedHashMap<String, String> _results = LinkedHashMap();
  Timer? _timer;
  bool _capturing = false;
  Future<void> _queue = Future.value();

  static String _uuid() {
    final b = RemoteCrypto.randomBytes(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  File get _identityFile => File('${directory.path}${Platform.pathSeparator}identity.bin');
  File get _revisionFile => File('${directory.path}${Platform.pathSeparator}revision');

  /// Loads (or makes, once) the device identity and the revision fence.
  Future<void> load() async {
    if (_identity != null) return;
    await directory.create(recursive: true);
    try {
      if (await _identityFile.exists()) {
        var bytes = await _identityFile.readAsBytes();
        if (unprotect != null) bytes = unprotect!(bytes);
        _identity = RsaIdentity.fromJson(jsonDecode(utf8.decode(bytes)));
      }
    } catch (_) {
      _identity = null;
    }
    if (_identity == null) {
      final made = await Isolate.run(RemoteCrypto.generateIdentity);
      var bytes = Uint8List.fromList(utf8.encode(jsonEncode(made.toJson())));
      if (protect != null) bytes = protect!(bytes);
      await _atomic(_identityFile, bytes);
      _identity = made;
    }
    try {
      revision = int.parse((await _revisionFile.readAsString()).trim());
    } catch (_) {
      revision = 0;
    }
  }

  Future<void> _atomic(File file, List<int> bytes) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await file.exists()) await file.delete();
    await tmp.rename(file.path);
  }

  /// Publishes the retained public identity (on start and every reconnect).
  void announce() {
    final key = publicKey;
    if (key == null || !allowed()) return;
    publish?.call(
        'remote/v2/hello',
        jsonEncode({
          'action': 'remote_hello',
          'sender': sender,
          'protocol': 2,
          'device_key': key,
        }),
        true);
  }

  /// Starts the once-a-second capture loop.
  void start() {
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => tickCapture());
  }

  void close() {
    _timer?.cancel();
    _timer = null;
    stop('unavailable');
  }

  static String _compact(Object value) => jsonEncode(value);

  Map<String, dynamic> seal(Map<String, dynamic> value) {
    final iv = RemoteCrypto.randomBytes(12);
    final data = RemoteCrypto.gcmEncrypt(_key!, iv,
        Uint8List.fromList(utf8.encode(_compact(value))),
        Uint8List.fromList(utf8.encode(stream)));
    final ivB64 = base64.encode(iv);
    final dataB64 = base64.encode(data);
    final signature = RemoteCrypto.sign(_identity!.privateKey,
        Uint8List.fromList(utf8.encode('$stream\n$ivB64\n$dataB64')));
    return {
      'action': 'sealed_v2',
      'sender': sender,
      'stream_id': stream,
      'iv': ivB64,
      'data': dataB64,
      'signature': base64.encode(signature),
    };
  }

  void _send(String topic, Map<String, dynamic> value) {
    if (_key == null || _identity == null) return;
    final box = _compact(seal(value));
    if (box.length > 2 * 1024 * 1024) {
      dropped++;
      return;
    }
    publish?.call(topic == 'frame' ? 'remote' : 'remote/v2/events', box, false);
    upload += box.length;
  }

  void ack(Map command, String result) {
    final id = '${command['command_id']}';
    _results[id] = result;
    while (_results.length > 32) {
      _results.remove(_results.keys.first);
    }
    _send('events', {
      'action': 'remote_ack',
      'protocol': 2,
      'sender': sender,
      'stream_id': stream,
      'session_id': command['session_id'],
      'command_id': command['command_id'],
      'result': result,
      'device_time': _clockMs(),
    });
  }

  void stop(String reason) {
    if (active) {
      _send('events', {
        'action': 'remote_summary',
        'sender': sender,
        'stream_id': stream,
        'upload_bytes': upload,
        'download_bytes': download,
        'duration_ms': ((_now - _started) * 1000).round(),
        'reason': reason,
        'complete': reason == 'last_viewer_left',
      });
    }
    active = false;
    deadline = 0;
    _frames.clear();
  }

  /// A message on `{code}/remote/v2/command`. Serialized; returns whether the
  /// command was accepted.
  Future<bool> receive(String payload, {bool retained = false}) {
    final completer = Completer<bool>();
    _queue = _queue.catchError((_) {}).then((_) async {
      completer.complete(await _receive(payload, retained));
    });
    return completer.future;
  }

  Future<bool> _receive(String payload, bool retained) async {
    if (retained || !allowed() || payload.length > 20000) return false;
    if (_identity == null) return false;
    try {
      final envelope = jsonDecode(payload);
      if (envelope is! Map || envelope['action'] != 'remote_v2') return false;
      final encoded = envelope['data'];
      if (encoded is! String || encoded.length > 16384) return false;
      if (!RemoteCrypto.verify(_serverKey, Uint8List.fromList(ascii.encode(encoded)),
          base64.decode('${envelope['signature']}'))) {
        return false;
      }
      final box = jsonDecode(utf8.decode(base64.decode(encoded))) as Map;
      final messageKey = _unwrap('${box['key']}');
      final command = jsonDecode(utf8.decode(RemoteCrypto.gcmDecrypt(
          messageKey,
          base64.decode('${box['iv']}'),
          base64.decode('${box['ciphertext']}'),
          null))) as Map;
      final now = _clockMs();
      if (command['protocol'] != 2 || command['player_code'] != _code) return false;
      final issued = (command['issued_at'] as num).toInt();
      final expires = (command['expires_at'] as num).toInt();
      if (!(issued <= now + 5000 && now < expires && expires <= now + 35000)) {
        return false;
      }
      final commandRevision = (command['revision'] as num).toInt();
      if (commandRevision <= revision) {
        // A duplicate may be acknowledged again, never executed twice.
        final id = '${command['command_id']}';
        if (command['stream_id'] == stream && _results.containsKey(id)) {
          ack(command, _results[id]!);
        }
        return false;
      }
      final commandEpoch = (command['controller_epoch'] as num).toInt();
      // A delayed command may not restore an earlier controller lease.
      if (command['stream_id'] == stream && commandEpoch < epoch) return false;
      final nextKey = _unwrap('${command['wrapped_key']}');
      await _atomic(_revisionFile, utf8.encode('$commandRevision'));
      revision = commandRevision;
      if (command['stream_id'] != stream) {
        stop('replaced');
        stream = '${command['stream_id']}';
        _started = _now;
        sequence = 0;
        upload = 0;
        download = 0;
        dropped = 0;
      }
      _key = nextKey;
      download += payload.length;
      if (commandEpoch != epoch || command['controller'] != controller) {
        _frames.clear();
      }
      epoch = commandEpoch;
      controller = command['controller']?.toString();
      final leaseUntil = (command['lease_until'] as num).toInt();
      deadline = _now + ((leaseUntil - now) / 1000).clamp(0, 30);
      high = command['quality'] == 'high';
      if ((command['viewers'] as num) <= 0 || deadline <= _now) {
        stop('last_viewer_left');
      } else {
        active = true;
      }
      if (command['input'] != null) {
        await _execute(command);
      } else {
        ack(command, 'accepted');
      }
      return true;
    } catch (_) {
      // Never log the command, keys or typed text.
      return false;
    }
  }

  String _code = '';
  set playerCode(String value) => _code = value;

  Uint8List _unwrap(String value) {
    final key = RemoteCrypto.oaepDecrypt(_identity!.privateKey, base64.decode(value));
    if (key.length != 32) throw const FormatException('Invalid key');
    return key;
  }

  String? _geometry;
  int _width = 0, _height = 0, _left = 0, _top = 0;

  Future<void> _execute(Map command) async {
    final item = command['input'] as Map;
    if (!(active &&
        _now < deadline &&
        (command['expires_at'] as num) > _clockMs() &&
        command['controller_epoch'] == epoch &&
        command['session_id'] == controller &&
        command['stream_id'] == stream)) {
      ack(command, 'expired');
      return;
    }
    final action = '${item['action']}';
    try {
      (int, int) point(Object? value) {
        if (value is! Map) throw const FormatException('Invalid coordinates');
        final x = value['x'], y = value['y'];
        if (x is! num || y is! num || !x.isFinite || !y.isFinite ||
            x < 0 || x > 1 || y < 0 || y > 1) {
          throw const FormatException('Invalid coordinates');
        }
        return (
          _left + (x * _width).floor().clamp(0, _width - 1),
          _top + (y * _height).floor().clamp(0, _height - 1)
        );
      }

      if (const ['click', 'scroll', 'long_press'].contains(action)) {
        final frame = _frames['${item['frame_id']}'];
        if (frame == null || _now - frame.$1 > 5 || frame.$2 != _geometry) {
          ack(command, 'stale_frame');
          return;
        }
      }
      switch (action) {
        case 'click':
          final (x, y) = point(item);
          await input.click(x, y);
        case 'scroll':
          final (x1, y1) = point(item['hold']);
          final (x2, y2) = point(item['release']);
          await input.drag(x1, y1, x2, y2, const Duration(milliseconds: 150));
        case 'long_press':
          final (x, y) = point(item);
          await input.drag(x, y, x, y, const Duration(milliseconds: 700));
        case 'send_text':
          final text = item['message'];
          if (text is! String || text.length > 512 || text.contains('\u0000')) {
            throw const FormatException('Invalid text');
          }
          await input.type(text);
        case 'press_back':
          onBack?.call();
          await input.back();
        case 'press_home':
        case 'resume_player':
          await input.front();
        case 'restart_player':
          if (item['confirmed'] != true) {
            ack(command, 'unsupported_or_invalid');
            return;
          }
          ack(command, 'executed');
          await event?.call('Remote view: player restart requested', 'info');
          unawaited(Future<void>.delayed(
              const Duration(seconds: 1), input.restartPlayer));
          return;
        case 'reboot_device':
          if (item['confirmed'] != true || !canReboot) {
            ack(command, canReboot ? 'unsupported_or_invalid' : 'permission_required');
            return;
          }
          ack(command, 'executed');
          await event?.call('Remote view: device reboot requested', 'info');
          unawaited(Future<void>.delayed(const Duration(seconds: 1), () async {
            if (!await input.reboot()) await input.restartPlayer();
          }));
          return;
        default:
          ack(command, 'unsupported_or_invalid');
          return;
      }
      ack(command, 'executed');
    } catch (_) {
      ack(command, 'unsupported_or_invalid');
    }
  }

  /// One frame, while a lease runs.
  @visibleForTesting
  Future<void> tickCapture({bool foreground = true}) async {
    if (_capturing) return;
    if (!active) return;
    if (!allowed()) {
      stop('unavailable');
      return;
    }
    if (_now >= deadline) {
      stop('expired');
      return;
    }
    _capturing = true;
    try {
      final captured = _clockMs();
      final frame = capture?.call();
      if (frame == null) {
        dropped++;
        return;
      }
      _width = frame.image.width;
      _height = frame.image.height;
      _left = frame.left;
      _top = frame.top;
      _geometry = '${_width}x$_height+$_left+$_top';
      final limit = high ? 1280 : 800;
      var image = frame.image;
      if (image.width > limit || image.height > limit) {
        image = image.width >= image.height
            ? img.copyResize(image, width: limit)
            : img.copyResize(image, height: limit);
      }
      final jpeg = img.encodeJpg(image, quality: high ? 78 : 60);
      if (!active || _now >= deadline) return;
      sequence++;
      final frameId = '$boot:$sequence';
      _frames[frameId] = (_now, _geometry!);
      while (_frames.length > 10) {
        _frames.remove(_frames.keys.first);
      }
      final seconds = (_now - _started) < 1 ? 1 : (_now - _started);
      _send('frame', {
        'action': 'image',
        'sender': sender,
        'protocol': 2,
        'img_url': base64.encode(jpeg),
        'stream_id': stream,
        'sequence': sequence,
        'frame_id': frameId,
        'captured_at': captured,
        'capture_to_send_ms': _clockMs() - captured,
        'input_width': _width,
        'input_height': _height,
        'can_tap': true,
        'can_text': true,
        'text_mode': 'type',
        'can_navigate': true,
        'can_resume': true,
        'can_restart': true,
        'can_reboot': canReboot,
        'player_foreground': foreground,
        'process_id': boot,
        'geometry': _geometry,
        'quality': high ? 'high' : 'low',
        'upload_bytes': upload,
        'download_bytes': download,
        'upload_bps': (upload / seconds).round(),
        'download_bps': (download / seconds).round(),
        'duration_ms': ((_now - _started) * 1000).round(),
        'dropped_frames': dropped,
      });
    } catch (_) {
      dropped++;
    } finally {
      _capturing = false;
    }
  }
}
