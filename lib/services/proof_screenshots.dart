import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../utils/constants.dart' show baseurl;
import '../utils/debug_log.dart' as debug;
import 'pop_signing.dart';

/// Proof-of-play screenshots for Reports (backend
/// docs/PLAYER_PROOF_OF_PLAY_V2.md §4, ported from the Linux player):
/// `capture_proof_screenshot` {request_id, campaign_id} takes one now;
/// `proof_screenshot_schedule` {interval_minutes, until, campaign_id} takes
/// one every interval until `until` (0 stops), and survives a restart.
/// Each JPEG (longest edge 1280 px, at most 2 MB) goes to
/// `POST player/screenshot` (multipart), signed when the screen has a
/// proof-of-play key, with up to 3 attempts.
class ProofScreenshots {
  ProofScreenshots({
    Future<Directory> Function()? storageDir,
    PopKey? popKey,
    Future<int?> Function(http.MultipartRequest request)? send,
    this.retryDelay = const Duration(seconds: 20),
  })  : _storageDir = storageDir ?? getApplicationSupportDirectory,
        _popKey = popKey,
        _send = send ?? _defaultSend;

  static final ProofScreenshots instance =
      ProofScreenshots(popKey: PopKey.instance);

  static const maxEdge = 1280;
  static const maxBytes = 2 * 1024 * 1024;
  static const maxAttempts = 3;
  static const _scheduleFile = 'proof_screenshot_schedule.json';

  final Future<Directory> Function() _storageDir;
  final PopKey? _popKey;
  final Future<int?> Function(http.MultipartRequest request) _send;
  final Duration retryDelay;

  /// What the viewers see (GDI desktop capture on Windows).
  img.Image? Function()? capture;
  String Function() playerCode = () => '';

  /// False outside working hours and while stopped: nothing to prove.
  bool Function() allowed = () => true;

  Timer? _timer;
  bool _started = false;

  /// Resumes a saved schedule (idempotent).
  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      final f = await _file();
      if (await f.exists()) {
        final s = jsonDecode(await f.readAsString());
        if (s is Map) _run(ScreenshotSchedule.fromJson(s));
      }
    } catch (_) {}
  }

  Future<File> _file() async =>
      File('${(await _storageDir()).path}${Platform.pathSeparator}$_scheduleFile');

  /// capture_proof_screenshot
  Future<bool> takeNow(Object? data) async {
    final d = data is Map ? data : const {};
    return _shoot('requested', d['request_id']?.toString(),
        d['campaign_id']?.toString());
  }

  /// proof_screenshot_schedule
  Future<void> applySchedule(Object? data) async {
    final d = data is Map ? data : const {};
    final s = ScreenshotSchedule.fromMessage(d);
    final f = await _file();
    if (s == null) {
      _timer?.cancel();
      _timer = null;
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
      return;
    }
    try {
      await f.parent.create(recursive: true);
      await f.writeAsString(jsonEncode(s.toJson()), flush: true);
    } catch (_) {}
    _run(s);
  }

  bool get scheduled => _timer?.isActive == true;

  void _run(ScreenshotSchedule s) {
    _timer?.cancel();
    _timer = null;
    if (s.isOver(DateTime.now())) return;
    _timer = Timer.periodic(Duration(minutes: s.intervalMinutes), (t) {
      if (s.isOver(DateTime.now())) {
        t.cancel();
        return;
      }
      unawaited(_shoot('interval', null, s.campaignId));
    });
  }

  Future<bool> _shoot(
      String reason, String? requestId, String? campaignId) async {
    final code = playerCode();
    final take = capture;
    if (take == null || code.isEmpty) return false;
    if (!allowed()) {
      debug.debugLog('ProofScreenshots', '$reason screenshot skipped: screen closed or stopped');
      return false;
    }
    img.Image? image;
    try {
      image = take();
    } catch (error) {
      debug.debugLog('ProofScreenshots', 'capture failed: $error');
    }
    if (image == null) return false;
    final jpeg = shrink(image);
    if (jpeg == null) return false;
    return _upload(code, jpeg, reason, requestId, campaignId);
  }

  /// Longest edge at most 1280 px, JPEG at most 2 MB (quality steps down).
  static Uint8List? shrink(img.Image image) {
    var out = image;
    final edge = out.width > out.height ? out.width : out.height;
    if (edge > maxEdge) {
      out = out.width >= out.height
          ? img.copyResize(out, width: maxEdge)
          : img.copyResize(out, height: maxEdge);
    }
    for (var q = 85; q >= 25; q -= 15) {
      final bytes = Uint8List.fromList(img.encodeJpg(out, quality: q));
      if (bytes.length <= maxBytes) return bytes;
    }
    return null;
  }

  Future<bool> _upload(String code, Uint8List jpeg, String reason,
      String? requestId, String? campaignId) async {
    final sha = PopSigning.sha256Hex(jpeg);
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      final key = await _popKey?.key(code);
      final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final req =
          http.MultipartRequest('POST', Uri.parse('${baseurl}player/screenshot'))
            ..fields['player_code'] = code
            ..fields['reason'] = reason;
      if (key != null) {
        req.fields['ts'] = '$ts';
        req.fields['signature'] = PopSigning.sign(key, ts, code, sha);
      }
      if (requestId != null && requestId.isNotEmpty) {
        req.fields['request_id'] = requestId;
      }
      if (campaignId != null && campaignId.isNotEmpty && campaignId != 'null') {
        req.fields['campaign_id'] = campaignId;
      }
      req.files.add(
          http.MultipartFile.fromBytes('image', jpeg, filename: 'proof.jpg'));
      int? status;
      try {
        status = await _send(req);
      } catch (_) {}
      debug.debugLog('ProofScreenshots',
          '$reason screenshot upload attempt $attempt: HTTP ${status ?? 'error'}');
      if (status == 200 || status == 201) return true;
      if (status == 400 || status == 413) return false;
      if (status == 401) _popKey?.recheck();
      if (attempt < maxAttempts) await Future<void>.delayed(retryDelay * attempt);
    }
    return false;
  }

  static Future<int?> _defaultSend(http.MultipartRequest request) async =>
      (await request.send().timeout(const Duration(seconds: 60))).statusCode;
}

class ScreenshotSchedule {
  final int intervalMinutes;
  final DateTime? until;
  final String? campaignId;
  const ScreenshotSchedule(this.intervalMinutes, this.until, this.campaignId);

  /// Null when the message turns screenshots off (interval 0 or missing).
  static ScreenshotSchedule? fromMessage(Map d) {
    final minutes = int.tryParse('${d['interval_minutes'] ?? 0}') ?? 0;
    if (minutes <= 0) return null;
    final until =
        d['until'] == null ? null : DateTime.tryParse('${d['until']}');
    return ScreenshotSchedule(minutes, until, d['campaign_id']?.toString());
  }

  static ScreenshotSchedule fromJson(Map d) => ScreenshotSchedule(
        int.tryParse('${d['interval_minutes'] ?? 5}') ?? 5,
        d['until'] == null ? null : DateTime.tryParse('${d['until']}'),
        d['campaign_id']?.toString(),
      );

  Map<String, dynamic> toJson() => {
        'interval_minutes': intervalMinutes,
        'until': until?.toUtc().toIso8601String(),
        'campaign_id': campaignId,
      };

  bool isOver(DateTime now) => until != null && !now.isBefore(until!);
}
