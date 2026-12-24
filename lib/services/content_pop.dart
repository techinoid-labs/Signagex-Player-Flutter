import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../utils/constants.dart' show baseurl;
import '../utils/debug_log.dart' as debug;
import 'pop_signing.dart';

/// Content proof of play: what feeds the CMS content reports.
///
/// Follows the backend's docs/PLAYER_PROOF_OF_PLAY_V3.md:
/// - one entry per play of a library item (`item_id`) or a web app / Photo
///   Wall (`entity_type: web_app`, keyed by its instance id);
/// - `completed` / `partial` (average percent) / `failed` (with a reason
///   code), `played_at` = when the play started, in UTC;
/// - plays are added together while they wait only when content, UTC day,
///   status, reason, campaign, playlist, kind and failure reason all match,
///   so one campaign's plays are never counted under another;
/// - an entry keeps one `client_event_id` for life and is sealed the moment
///   it is offered to the backend: later plays start a new entry, so a retry
///   after a lost reply is the same message and is stored once;
/// - queued in a file in the app's data folder (survives restarts and app
///   updates), entries older than 30 days dropped;
/// - sent over REST (`POST v1/player/content-proof-of-play`) every 5 minutes,
///   when 200 entries are waiting and when the screen reconnects, removed
///   only once the backend confirms them.
///
/// The Windows player used to send proof of play for ads only, so Windows
/// screens never appeared in content reports.
class ContentProofOfPlay {
  ContentProofOfPlay({
    Future<Directory> Function()? storageDir,
    Future<http.Response> Function(Uri url, String body)? post,
    DateTime Function()? clock,
    this.popKey,
  })  : _storageDir = storageDir ?? getApplicationSupportDirectory,
        _post = post ?? _defaultPost,
        _clock = clock ?? DateTime.now;

  static final ContentProofOfPlay instance =
      ContentProofOfPlay(popKey: PopKey.instance);

  /// Signs batches (proof of play v2) once the screen has a key; without
  /// one, batches go unsigned (v1).
  final PopKey? popKey;

  static const _fileName = 'content_proof_of_play_queue.json';
  static const maxBatch = 200;
  static const _maxAge = Duration(days: 30);
  static const sendEvery = Duration(minutes: 5);
  static const validReasons = {
    'scheduled',
    'trigger',
    'interactivity',
    'on_demand',
    'api',
    'geofence',
    'fallback',
  };
  static const _maxPlayCount = 10000;

  /// Marks entries written by this version; older entries are treated as
  /// sealed (the old build may already have sent them).
  static const _version = 3;

  final Future<Directory> Function() _storageDir;
  final Future<http.Response> Function(Uri url, String body) _post;
  final DateTime Function() _clock;

  /// The screen's player code; nothing is sent while it is empty.
  String Function() playerCode = () => '';

  final List<Map<String, dynamic>> _queue = [];
  bool _loaded = false;
  bool _sending = false;
  Timer? _timer;

  /// Waiting entries (for tests and diagnostics).
  List<Map<String, dynamic>> get pending =>
      List.unmodifiable(_queue.map(Map<String, dynamic>.from));

  /// Starts the 5-minute send loop (idempotent).
  void start() {
    _timer ??= Timer.periodic(sendEvery, (_) => unawaited(flush()));
    unawaited(_load());
  }

  /// One play of a library item or a web app / Photo Wall.
  ///
  /// [itemId] is the item's `item_id` (or the web app instance id with
  /// [entityType] `web_app`); nothing is recorded without it. [playedAt] is
  /// when the play started (now when not given).
  Future<void> record({
    required String? itemId,
    required String status,
    required double seconds,
    String reason = 'scheduled',
    int? completionPercent,
    String? errorMessage,
    int? zoneId,
    String? campaignId,
    String? entityType,
    String? sourcePlaylistId,
    DateTime? playedAt,
  }) async {
    final id = itemId?.trim() ?? '';
    if (id.isEmpty) return;
    if (status != 'completed' && status != 'partial' && status != 'failed') {
      return;
    }
    await _load();
    final at = (playedAt ?? _clock()).toUtc();
    // A clock that has not been set yet would file the play under 1970.
    if (at.year < 2020) return;
    final day = at.toIso8601String().substring(0, 10);
    final playbackReason = validReasons.contains(reason) ? reason : 'scheduled';
    final playSeconds = seconds.isFinite && seconds > 0 ? seconds : 0.0;
    final campaign =
        campaignId != null && campaignId.trim().isNotEmpty ? campaignId.trim() : null;
    final playlist = sourcePlaylistId != null && sourcePlaylistId.trim().isNotEmpty
        ? sourcePlaylistId.trim()
        : null;
    final kind = entityType == 'web_app' ? 'web_app' : null;
    final error = status == 'failed' && errorMessage != null && errorMessage.isNotEmpty
        ? (errorMessage.length > 200 ? errorMessage.substring(0, 200) : errorMessage)
        : null;
    final pct = status == 'partial' && completionPercent != null
        ? completionPercent.clamp(1, 99)
        : null;

    final existing = _queue.where((e) =>
        e['_sealed'] != true &&
        e['_inFlight'] != true &&
        e['content_id'] == id &&
        e['_day'] == day &&
        e['status'] == status &&
        e['playback_reason'] == playbackReason &&
        e['campaign_id'] == campaign &&
        e['source_playlist_id'] == playlist &&
        e['entity_type'] == kind &&
        e['error_message'] == error &&
        (e['play_count'] as int) < _maxPlayCount);
    final iso = at.toIso8601String();
    if (existing.isNotEmpty) {
      // Never sent yet (unsealed): the same id stays.
      final entry = existing.first;
      final count = (entry['play_count'] as int) + 1;
      entry['play_count'] = count;
      entry['playback_time'] =
          _round((entry['playback_time'] as num).toDouble() + playSeconds);
      // The latest play's start.
      if (iso.compareTo('${entry['played_at']}') > 0) entry['played_at'] = iso;
      if (zoneId != null) entry['zone_id'] = zoneId;
      if (pct != null) {
        final sum = ((entry['_pctSum'] as num?) ??
                    (entry['completion_percent'] as num?) ??
                    0)
                .toDouble() +
            pct;
        entry['_pctSum'] = sum;
        entry['completion_percent'] = (sum / count).round().clamp(1, 99);
      }
    } else {
      _queue.add({
        'content_id': id,
        'play_count': 1,
        'playback_time': _round(playSeconds),
        'played_at': iso,
        'status': status,
        'playback_reason': playbackReason,
        'client_event_id': _uuidV4(),
        if (pct != null) 'completion_percent': pct,
        if (error != null) 'error_message': error,
        if (zoneId != null) 'zone_id': zoneId,
        if (campaign != null) 'campaign_id': campaign,
        if (playlist != null) 'source_playlist_id': playlist,
        if (kind != null) 'entity_type': kind,
        if (pct != null) '_pctSum': pct,
        '_day': day,
        '_v': _version,
      });
    }
    await _save();
    if (_queue.length >= maxBatch) unawaited(flush());
  }

  /// Sends what is waiting. Safe to call at any time.
  Future<void> flush() async {
    await _load();
    if (_sending) return;
    final code = playerCode().trim();
    if (code.isEmpty || _queue.isEmpty) return;
    _sending = true;
    try {
      _dropOld();
      final batch = _queue.take(maxBatch).toList();
      if (batch.isEmpty) return;
      // Sealed before it leaves: whatever happens to the reply, these
      // entries never take another play, so a retry after a lost reply is
      // the same message, which the backend stores once.
      for (final e in batch) {
        e['_inFlight'] = true;
        e['_sealed'] = true;
      }
      await _save();
      final contents = batch.map(_wireEntry).toList();
      final key = await popKey?.key(code);
      final String body;
      if (key != null) {
        // v2: the signature covers this exact string.
        final contentsJson = jsonEncode(contents);
        final ts = _clock().millisecondsSinceEpoch ~/ 1000;
        body = jsonEncode({
          'player_code': code,
          'sender': 'windows',
          'ts': ts,
          'contents_json': contentsJson,
          'signature': PopSigning.sign(key, ts, code, contentsJson),
        });
      } else {
        body = jsonEncode(
            {'player_code': code, 'sender': 'windows', 'contents': contents});
      }
      http.Response response;
      try {
        response = await _post(
            Uri.parse('${baseurl}player/content-proof-of-play'), body);
      } catch (e) {
        _log('send failed (${e.runtimeType}); kept for the next try');
        _clearInFlight(batch);
        return;
      }
      _handleResponse(batch, response);
      _log('sent ${batch.length} entr${batch.length == 1 ? 'y' : 'ies'}: HTTP ${response.statusCode}, '
          '${_queue.length} still queued');
      _clearInFlight(batch);
      await _save();
    } finally {
      _sending = false;
    }
  }

  void _handleResponse(List<Map<String, dynamic>> batch, http.Response response) {
    final status = response.statusCode;
    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      decoded = null;
    }
    final results = decoded is Map && decoded['results'] is List
        ? decoded['results'] as List
        : null;

    if ((status == 201 || status == 200 || status == 400) && results != null) {
      // One result per entry, in order (entries are never merged on our side
      // in one message: each has its own client_event_id).
      for (var i = 0; i < batch.length && i < results.length; i++) {
        final r = results[i];
        final error = r is Map ? r['error']?.toString() : null;
        if (error == null || error.isEmpty) {
          _queue.remove(batch[i]);
        } else if (error.contains('Content not found') ||
            error.contains('content_id is required') ||
            error.contains('Web app or Photo Wall not found') ||
            error.contains('is not supported')) {
          _log('dropped ${batch[i]['content_id']}: $error');
          _queue.remove(batch[i]);
        }
        // Anything else is a storage error: retried with the same id.
      }
      return;
    }
    if (status == 401) {
      // bad_signature / signature_required: keep the plays, check the key
      // (bad_signature drops it: the CMS reset it).
      final reason = decoded is Map ? decoded['code']?.toString() : null;
      final keys = popKey;
      if (keys != null) unawaited(keys.rejected(reason));
      _log('signature refused (HTTP 401${reason == null ? '' : ', $reason'}); kept, key re-checked');
      return;
    }
    if (status == 400) {
      final message = decoded is Map ? decoded['message'] : null;
      if (message is List) {
        // Validation error: a payload bug. Retrying it unchanged cannot work.
        _log('batch rejected by validation, dropped: $message');
        for (final e in batch) {
          _queue.remove(e);
        }
      } else {
        // "Player not found" (deleted or unpaired screen): keep the plays and
        // try again once paired; the 30-day limit bounds the queue.
        _log('batch refused ($message); kept');
      }
      return;
    }
    _log('send returned HTTP $status; kept for the next try');
  }

  Map<String, dynamic> _wireEntry(Map<String, dynamic> e) {
    final out = <String, dynamic>{};
    e.forEach((k, v) {
      if (!k.startsWith('_')) out[k] = v;
    });
    return out;
  }

  void _clearInFlight(List<Map<String, dynamic>> batch) {
    for (final e in batch) {
      e.remove('_inFlight');
    }
  }

  void _dropOld() {
    final cutoff = _clock().toUtc().subtract(_maxAge);
    _queue.removeWhere((e) {
      final at = DateTime.tryParse('${e['played_at']}');
      return at == null || at.isBefore(cutoff);
    });
  }

  Future<File> _file() async {
    final dir = await _storageDir();
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$_fileName');
  }

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _file();
      if (!await file.exists()) return;
      final data = jsonDecode(await file.readAsString());
      if (data is List) {
        for (final e in data) {
          if (e is Map && e['content_id'] is String) {
            final entry = Map<String, dynamic>.from(e)..remove('_inFlight');
            // Written by an older build, which may already have sent it:
            // never add to it (it is sent as it is).
            if (entry['_v'] == null) entry['_sealed'] = true;
            _queue.add(entry);
          }
        }
      }
      _dropOld();
    } catch (e) {
      _log('could not read the queue ($e); starting empty');
    }
  }

  // Saves run one after another: two at once could leave no file at all.
  Future<void> _saveChain = Future.value();

  Future<void> _save() {
    final snapshot = jsonEncode(_queue);
    _saveChain = _saveChain.then((_) => _write(snapshot)).catchError((_) {});
    return _saveChain;
  }

  Future<void> _write(String json) async {
    try {
      final file = await _file();
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(json, flush: true);
      // Replaces the old file in one step (on Windows too).
      await tmp.rename(file.path);
    } catch (e) {
      _log('could not save the queue ($e)');
    }
  }

  static double _round(double v) => (v * 10).roundToDouble() / 10;

  static final Random _random = Random.secure();

  static String _uuidV4() {
    final b = List<int>.generate(16, (_) => _random.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    String hex(int from, int to) =>
        b.sublist(from, to).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  static Future<http.Response> _defaultPost(Uri url, String body) => http
      .post(url, headers: {'Content-Type': 'application/json'}, body: body)
      .timeout(const Duration(seconds: 30));

  static void _log(String message) =>
      debug.debugLog('ContentProofOfPlay', message);
}
