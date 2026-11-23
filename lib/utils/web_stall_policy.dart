/// What to do about a web page that may have stopped moving.
enum WebStallAction { none, reload, restartPlayer, reboot }

/// Decides when a loaded web page has frozen: the page stops answering, or
/// answers but its animation frames stop counting while it is visible. A page
/// that is still but healthy (a menu board) keeps counting frames, so it is
/// never treated as frozen.
///
/// First a reload. If the page freezes again soon after, the player restarts
/// (what fixed the LumApps screen by hand). A reboot only follows a restart
/// that did not help, at most once every few hours, so a page that always
/// freezes can never put a screen into a reboot loop.
class WebStallPolicy {
  WebStallPolicy({
    this.deadline = const Duration(seconds: 45),
    this.reloadWindow = const Duration(minutes: 10),
    this.restartWindow = const Duration(minutes: 30),
    this.rebootSpacing = const Duration(hours: 6),
  });

  final Duration deadline;
  final Duration reloadWindow;
  final Duration restartWindow;
  final Duration rebootSpacing;

  String? _frames;
  DateTime? _lastProgress;
  DateTime? _lastReload;

  /// True after a reload until the page is seen moving again.
  bool get recovering => _recovering;
  bool _recovering = false;

  /// A new page started loading: give it a fresh deadline.
  void reset(DateTime now) {
    _frames = null;
    _lastProgress = now;
  }

  /// One probe. [frames] is the page's frame counter, or null when the page
  /// did not answer in time. [visible] is document.visibilityState.
  /// [lastRestart] and [lastReboot] are the last times this player restarted
  /// or rebooted because of a frozen page (kept across restarts).
  WebStallAction sample({
    required DateTime now,
    required String? frames,
    bool visible = true,
    DateTime? lastRestart,
    DateTime? lastReboot,
  }) {
    _lastProgress ??= now;
    final answered = frames != null;
    if (answered && (!visible || frames != _frames)) {
      // A hidden page is allowed to stop drawing; a counting one is alive.
      _frames = frames;
      _lastProgress = now;
      _recovering = false;
      return WebStallAction.none;
    }
    if (now.difference(_lastProgress!) < deadline) return WebStallAction.none;

    // Frozen. Space out further attempts by another deadline.
    _lastProgress = now;
    final reloadedRecently =
        _lastReload != null && now.difference(_lastReload!) < reloadWindow;
    if (!reloadedRecently) {
      _lastReload = now;
      _recovering = true;
      return WebStallAction.reload;
    }
    final restartedRecently =
        lastRestart != null && now.difference(lastRestart) < restartWindow;
    if (!restartedRecently) return WebStallAction.restartPlayer;
    final rebootAllowed =
        lastReboot == null || now.difference(lastReboot) >= rebootSpacing;
    if (rebootAllowed) return WebStallAction.reboot;
    // Out of heavier options for now: keep reloading.
    _lastReload = now;
    _recovering = true;
    return WebStallAction.reload;
  }
}
