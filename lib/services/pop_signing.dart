import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../utils/constants.dart' show baseurl;
import '../utils/debug_log.dart' as debug;

/// Proof-of-play v2 signing (backend docs/PLAYER_PROOF_OF_PLAY_V2.md §3):
/// `signature = hex(HMAC_SHA256(key bytes, ts + "." + player_code + "." + payload))`.
class PopSigning {
  static final _hexKey = RegExp(r'^[0-9a-fA-F]{64}$');

  static bool isValidKey(String? key) => key != null && _hexKey.hasMatch(key);

  static String sign(String keyHex, int ts, String playerCode, String payload) {
    final mac = Hmac(sha256, _hexToBytes(keyHex));
    return mac.convert(utf8.encode('$ts.$playerCode.$payload')).toString();
  }

  static String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

  static List<int> _hexToBytes(String hex) => [
        for (var i = 0; i < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16)
      ];
}

/// The screen's proof-of-play key: asked for once (`POST player/pop-key`,
/// 201 = the key, 409 = already issued), kept in the app's private data
/// folder. Without a key plays and screenshots go unsigned (v1), which the
/// CMS accepts from a screen that has none. A 409 with no stored key means
/// an admin has to reset the reporting key in the CMS: the screen says so in
/// Device Events, keeps its plays and asks again every 9 minutes (plays are
/// sent every 5), so a reset is picked up within about 10 minutes, and then
/// says the key is restored. A 401 `bad_signature` (the CMS reset the key
/// while this screen still held the old one) drops the stored key and asks
/// for a new one at once.
class PopKey {
  PopKey({
    Future<Directory> Function()? storageDir,
    Future<http.Response> Function(Uri url, String body)? post,
    DateTime Function()? clock,
  })  : _storageDir = storageDir ?? getApplicationSupportDirectory,
        _post = post ?? _defaultPost,
        _clock = clock ?? DateTime.now;

  static final PopKey instance = PopKey();

  static const _fileName = 'pop_key.json';
  static const retryAfterFailure = Duration(minutes: 15);
  static const retryAfterConflict = Duration(minutes: 9);

  /// Device Events texts (the same words as Android and Chrome).
  static const lostKeyMessage =
      'Proof of play is being refused: this screen no longer has its reporting key '
      "(for example after the app's data was cleared), but the CMS still holds the old one. "
      'Use "Reset reporting key" for this screen in the CMS. Plays are kept on the screen '
      'and sent once the key is reset.';
  static const restoredMessage =
      'Reporting key restored: proof of play and proof screenshots are being accepted again.';

  final Future<Directory> Function() _storageDir;
  final Future<http.Response> Function(Uri url, String body) _post;
  final DateTime Function() _clock;

  /// Sends a line to the CMS's Device Events (`player_logs`); set by the
  /// MQTT view model once connected. `type` is `warning` or `info`.
  void Function(String message, String type)? deviceLog;

  String? _key;
  String? _keyPlayer;
  bool _loaded = false;
  bool _recheck = false;
  bool _lost = false;
  DateTime? _nextRequest;

  /// True after "key exists but none stored", until a new key arrives.
  bool get keyLost => _lost;

  /// A 401 (bad or required signature): ask again at the next use.
  void recheck() => _recheck = true;

  /// A 401 from the backend. `bad_signature` means the CMS no longer holds
  /// this key (reset in the CMS) or holds another one: the stored key is
  /// dropped and a new one asked for at the next use. Anything else
  /// (`signature_required`, `stale_signature`) only re-checks.
  Future<void> rejected(String? reason) async {
    // Key already known lost: the 9-minute retry handles it (a 401 for each
    // unsigned batch must not turn that into a request every 5 minutes).
    if (_lost && reason != 'bad_signature') return;
    _recheck = true;
    if (reason != 'bad_signature') return;
    await _load();
    if (_key == null) return;
    _key = null;
    _nextRequest = null;
    try {
      final f = await _file();
      if (await f.exists()) await f.delete();
    } catch (_) {}
    debug.debugLog('PopKey', 'signature refused (bad_signature); stored key dropped');
  }

  /// The key for [playerCode], fetching it if needed; null = send unsigned.
  Future<String?> key(String playerCode) async {
    if (playerCode.isEmpty) return null;
    await _load();
    if (_keyPlayer != playerCode) {
      // Re-paired under another code: that code's key is not ours.
      _key = null;
      _keyPlayer = playerCode;
    }
    if (_key != null && !_recheck) return _key;
    final now = _clock();
    if (!_recheck && _nextRequest != null && now.isBefore(_nextRequest!)) {
      return _key;
    }
    try {
      final res = await _post(Uri.parse('${baseurl}player/pop-key'),
              jsonEncode({'player_code': playerCode}))
          .timeout(const Duration(seconds: 30));
      if (res.statusCode == 200 || res.statusCode == 201) {
        String? key;
        try {
          final body = jsonDecode(res.body);
          if (body is Map) key = body['key']?.toString();
        } catch (_) {}
        if (PopSigning.isValidKey(key)) {
          _key = key!.toLowerCase();
          _recheck = false;
          await _save(playerCode);
          debug.debugLog('PopKey', 'reporting key received');
          if (_lost) {
            _lost = false;
            deviceLog?.call(restoredMessage, 'info');
          }
        } else {
          _nextRequest = now.add(retryAfterFailure);
        }
      } else if (res.statusCode == 409) {
        _recheck = false;
        _nextRequest = now.add(_key == null ? retryAfterConflict : retryAfterFailure);
        if (_key == null) {
          debug.debugLog('PopKey',
              'the CMS already issued a key this screen no longer has; reset the reporting key in the CMS');
          if (!_lost) {
            _lost = true;
            deviceLog?.call(lostKeyMessage, 'warning');
          }
        }
      } else {
        _nextRequest = now.add(retryAfterFailure);
      }
    } catch (_) {
      _nextRequest = now.add(retryAfterFailure);
    }
    return _key;
  }

  Future<File> _file() async => File('${(await _storageDir()).path}${Platform.pathSeparator}$_fileName');

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final data = jsonDecode(await f.readAsString());
      if (data is Map && PopSigning.isValidKey(data['key']?.toString())) {
        _key = data['key'].toString().toLowerCase();
        _keyPlayer = data['player_code']?.toString();
      }
    } catch (_) {}
  }

  Future<void> _save(String playerCode) async {
    try {
      final f = await _file();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode({'key': _key, 'player_code': playerCode}),
          flush: true);
      if (await f.exists()) await f.delete();
      await tmp.rename(f.path);
    } catch (error) {
      // Never log the key itself.
      debug.debugLog('PopKey', 'saving the key failed: ${error.runtimeType}');
    }
  }

  static Future<http.Response> _defaultPost(Uri url, String body) => http.post(
      url,
      headers: {'Content-Type': 'application/json'},
      body: body);
}
