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
/// an admin has to reset the reporting key in the CMS; until then the
/// player keeps sending unsigned and asks again every few hours.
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
  static const retryAfterConflict = Duration(hours: 6);

  final Future<Directory> Function() _storageDir;
  final Future<http.Response> Function(Uri url, String body) _post;
  final DateTime Function() _clock;

  String? _key;
  String? _keyPlayer;
  bool _loaded = false;
  bool _recheck = false;
  DateTime? _nextRequest;

  /// A 401 (bad or required signature): ask again at the next use.
  void recheck() => _recheck = true;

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
        } else {
          _nextRequest = now.add(retryAfterFailure);
        }
      } else if (res.statusCode == 409) {
        _recheck = false;
        _nextRequest = now.add(_key == null ? retryAfterConflict : retryAfterFailure);
        if (_key == null) {
          debug.debugLog('PopKey',
              'the CMS already issued a key this screen no longer has; reset the reporting key in the CMS');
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
