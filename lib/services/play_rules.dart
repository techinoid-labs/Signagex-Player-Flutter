import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart' as win32;

import '../models/compaign_model.dart';

/// What a finished play is worth (backend docs/PLAYER_PROOF_OF_PLAY_V3.md
/// sect. 4.1, decision D1). The same rules as Android's PlayRules
/// (signagex-player-android data/pop/PlayRules.kt) and Chrome's
/// (signagex-chrome public/playback.js), so every player reports a play the
/// same way.
class PlayRules {
  /// D1: an item alone in a zone with no turn length sends one completed
  /// play per slice.
  static const alwaysOnSliceSeconds = 300;

  /// Under this on screen, a cut-short image or web app is not a play.
  static const minShownMs = 1000;

  /// Under this on screen, a cut-short video is not a play.
  static const minVideoShownMs = 2000;

  /// A zone taken down within this of its turn's end left at the end of
  /// its turn.
  static const turnEndGraceMs = 3000;

  /// How an item alone in its zone is counted (nothing replaces it, so it
  /// stays up for its layout's whole time):
  /// - no turn length (the screen's only campaign, an endless on-demand
  ///   run): always on, one play per 300 s slice;
  /// - a turn no longer than the item: one play for the turn;
  /// - a turn that holds several showings: one play per showing.
  static SingleItemTiming singleItemTiming(int? itemSeconds, int? turnSeconds) {
    if (turnSeconds == null) {
      return const SingleItemTiming(null, alwaysOnSliceSeconds);
    }
    if (itemSeconds == null || itemSeconds <= 0 || itemSeconds >= turnSeconds) {
      return SingleItemTiming(turnSeconds, null);
    }
    return SingleItemTiming(itemSeconds, itemSeconds);
  }

  /// [ending]: `natural` (its own time ran out), `cut` (taken off early) or
  /// `turn_over` (its turn's time ran out and took it along). Null: not a
  /// play.
  static PlayOutcome? decide({
    required String ending,
    required int elapsedMs,
    required int? expectedSeconds,
    bool isVideo = false,
  }) {
    final shown = elapsedMs < 0 ? 0 : elapsedMs;
    final minimum = isVideo ? minVideoShownMs : minShownMs;
    final full = expectedSeconds == null ? alwaysOnSliceSeconds : expectedSeconds;
    final fullMs = (full < 1 ? 1 : full) * 1000;
    if (ending == 'natural') return const PlayOutcome.completed();
    if (shown < minimum) return null;
    if (ending == 'turn_over' &&
        (expectedSeconds == null || shown + turnEndGraceMs >= fullMs)) {
      return const PlayOutcome.completed();
    }
    if (shown >= fullMs) return const PlayOutcome.completed();
    return PlayOutcome.partial(percent(shown, fullMs));
  }

  /// `turn_over` at (or just before) the end of its turn; `cut` before that
  /// or with no end.
  static String endingAtTeardown(DateTime now, DateTime? turnEndsAt) =>
      turnEndsAt != null &&
              !now.isBefore(
                  turnEndsAt.subtract(const Duration(milliseconds: turnEndGraceMs)))
          ? 'turn_over'
          : 'cut';

  /// 1-99: a partial play is never 0 % (it passed the minimum) nor 100 %
  /// (it was cut).
  static int percent(int shownMs, int fullMs) {
    final p = (shownMs * 100) ~/ (fullMs < 1 ? 1 : fullMs);
    return p < 1 ? 1 : (p > 99 ? 99 : p);
  }

  static final _videoExt = RegExp(r'\.(mp4|webm|mov|mkv|avi|m4v)(\?|#|$)', caseSensitive: false);

  /// Video and audio share the stricter minimum (also a "content" item on a
  /// layout canvas whose file is a video).
  static bool isVideoItem(MediaItem item) {
    var t = (item.mediaType ?? '').trim().toLowerCase();
    if (t == 'content' || t == 'unknown' || t.isEmpty) {
      final kind = (item.settings?.kind ?? '').trim().toLowerCase();
      if (kind.isNotEmpty) t = kind;
    }
    if (t == 'video' || t.startsWith('video/') || t.startsWith('audio/')) return true;
    return _videoExt.hasMatch(item.mediaUrl ?? '');
  }
}

class SingleItemTiming {
  const SingleItemTiming(this.expectedSeconds, this.sliceSeconds);

  /// One play's length (null = an always-on slice).
  final int? expectedSeconds;

  /// How often a play is closed while the item stays up (null = at its
  /// turn's end).
  final int? sliceSeconds;
}

class PlayOutcome {
  const PlayOutcome.completed()
      : status = 'completed',
        percent = null;
  const PlayOutcome.partial(this.percent) : status = 'partial';
  final String status;
  final int? percent;
}

/// What a play is reported under.
class PopTarget {
  const PopTarget(this.contentId, this.entityType);
  final String contentId;

  /// `web_app` for a web app or Photo Wall, null for a library item.
  final String? entityType;

  static const _webAppPath = '/web-app-instance-offline/';

  /// `…/v1/web-app-instance-offline/<id>[/download][?v=…]` -> `<id>`.
  static String? webAppInstanceIdFrom(String? url) {
    final path = (url ?? '').split('?').first.split('#').first;
    final i = path.indexOf(_webAppPath);
    if (i < 0) return null;
    final rest = path.substring(i + _webAppPath.length).replaceFirst(RegExp(r'^/+'), '');
    final id = rest.split('/').first;
    return id.isEmpty ? null : id;
  }

  /// A library item (content_id = its item_id), or a web app / Photo Wall
  /// (entity_type "web_app", content_id = the instance id; the server decides
  /// whether it is a Photo Wall), also one placed on a screen layout's
  /// canvas (settings.kind "web-app-iframe", URL in settings.iframeSrc).
  /// Null: not reported (text, shapes, ads, nested layouts as a whole).
  static PopTarget? of(MediaItem item, String? campaignId) {
    final type = (item.mediaType ?? '').trim().toLowerCase();
    // Ads (the slot and the creative shown in it) go as ad proof of play.
    if (type == 'ad_slot' || item.isAd || item.isAdPlaybackCreative) return null;
    if (item.zones != null && item.zones!.isNotEmpty) return null;
    if (type == 'campaign' || type == 'composition') return null;
    final settings = item.settings;
    final kind = (settings?.kind ?? '').trim().toLowerCase();
    final canvasFrame = kind == 'web-app-iframe' ||
        (type == 'content' && (kind.contains('web-app') || kind.contains('web_app')));
    final fromUrl = webAppInstanceIdFrom(
        canvasFrame ? (settings?.iframeSrc ?? item.mediaUrl) : item.mediaUrl);
    final itemId = item.itemId?.trim() ?? '';
    if (type == 'web_app_instance' || canvasFrame || (fromUrl != null && itemId.isEmpty)) {
      final cid = campaignId ?? '';
      final contentId = settings?.contentId?.trim();
      final id = fromUrl ??
          (canvasFrame && contentId != null && contentId.isNotEmpty ? contentId : null) ??
          (cid.startsWith('web_app_instance_') ? cid.substring('web_app_instance_'.length) : null);
      return id == null || id.isEmpty ? null : PopTarget(id, 'web_app');
    }
    return itemId.isEmpty ? null : PopTarget(itemId, null);
  }
}

/// Trigger content helpers.
class TriggerPlays {
  static final _uuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

  static bool isUuid(String? s) => s != null && _uuid.hasMatch(s.trim());

  /// The play reason from how a trigger fired (as Android and Chrome): the
  /// CMS "Run now" is on_demand, the local HTTP API is api, the clock (a time
  /// of day, an idle timeout) is trigger, a person (touch, key) is
  /// interactivity.
  static String reason(String condition) {
    final source = condition.trim().split(' ').first.toLowerCase();
    if (source == 'on_demand') return 'on_demand';
    if (source == 'local_api' || source == 'api') return 'api';
    if (source == 'specific_time' || source == 'interactivity_timeout') return 'trigger';
    return 'interactivity';
  }

  /// Trigger payloads (create_interactivity) carry each library item's id as
  /// `id` and no `item_id`, so nothing could be reported for them: the id is
  /// copied to `item_id` (UUIDs only; never web app instances or ad slots,
  /// which are reported their own way). Works on the raw JSON, nested zones
  /// included.
  static void nameLibraryItems(dynamic zones) {
    if (zones is! List) return;
    for (final zone in zones) {
      if (zone is! Map) continue;
      final items = zone['mediaItems'];
      if (items is! List) continue;
      for (final item in items) {
        if (item is! Map) continue;
        final nested = item['zones'];
        if (nested is List && nested.isNotEmpty) {
          nameLibraryItems(nested);
          continue;
        }
        final existing = item['item_id']?.toString().trim() ?? '';
        if (existing.isNotEmpty) continue;
        final type = (item['mediaType'] ?? '').toString().trim().toLowerCase();
        if (type == 'web_app_instance' || type == 'ad_slot') continue;
        final id = item['id']?.toString().trim();
        if (isUuid(id)) item['item_id'] = id;
      }
    }
  }

  /// `interactivity_<uuid>_<trigger>_<content>` -> `<uuid>`: trigger plays
  /// are filed under the interactivity (as Android).
  static String? interactivityIdFrom(String? campaignId) {
    const prefix = 'interactivity_';
    if (campaignId == null || !campaignId.startsWith(prefix)) return null;
    final rest = campaignId.substring(prefix.length);
    if (rest.length < 36) return null;
    final id = rest.substring(0, 36);
    return isUuid(id) ? id : null;
  }
}

/// A turn on screen: the loop's current campaign, or trigger content.
class PlayTurn {
  PlayTurn({required this.campaignId, required this.seconds, this.reason, DateTime? startedAt})
      : startedAt = startedAt ?? DateTime.now();
  final String? campaignId;

  /// Null: no turn length (the only campaign in the rotation, an endless
  /// on-demand run): items alone in a zone count in 300 s slices.
  final int? seconds;

  /// Trigger content: the play reason (on_demand, api, trigger,
  /// interactivity).
  final String? reason;
  final DateTime startedAt;

  DateTime? get endsAt => seconds == null ? null : startedAt.add(Duration(seconds: seconds!));
}

/// The loop's current turn and trigger content on screen, for proof of play:
/// zones read their turn length here, and nothing of the loop is counted
/// while trigger content covers it.
class PlayTurns extends ChangeNotifier {
  PlayTurns._();
  static final PlayTurns instance = PlayTurns._();

  PlayTurn? _main;
  PlayTurn? _trigger;

  PlayTurn? get main => _main;
  PlayTurn? get trigger => _trigger;

  /// Trigger content is on screen (full screen, over the loop).
  bool get triggerShowing => _trigger != null;

  void startMain(String? campaignId, int? seconds, {String reason = 'scheduled'}) {
    _main = PlayTurn(campaignId: campaignId, seconds: seconds, reason: reason);
    notifyListeners();
  }

  void startTrigger(int seconds, String reason) {
    _trigger = PlayTurn(campaignId: null, seconds: seconds > 0 ? seconds : null, reason: reason);
    notifyListeners();
  }

  void endTrigger() {
    if (_trigger == null) return;
    _trigger = null;
    notifyListeners();
  }

  @visibleForTesting
  void reset() {
    _main = null;
    _trigger = null;
  }
}

/// Whether the player's window is minimised (nothing on screen is seen, so
/// nothing is counted). Polled, since a borderless Win32 window gives no
/// lifecycle event Flutter reports reliably.
class WindowVisibility extends ChangeNotifier {
  WindowVisibility._();
  static final WindowVisibility instance = WindowVisibility._();

  bool _minimised = false;
  Timer? _timer;

  bool get minimised => _minimised;

  void start() {
    if (!Platform.isWindows || _timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _check());
  }

  void _check() {
    bool now = false;
    final name = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    try {
      final hwnd = win32.FindWindow(name, nullptr);
      now = hwnd != 0 && win32.IsIconic(hwnd) != 0;
    } catch (_) {
      now = false;
    } finally {
      calloc.free(name);
    }
    set(now);
  }

  @visibleForTesting
  void set(bool value) {
    if (value == _minimised) return;
    _minimised = value;
    notifyListeners();
  }
}
