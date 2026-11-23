enum BrowserRecoveryAction { probe, reload, recreate }

class BrowserRecoveryCheck {
  final BrowserRecoveryAction action;
  final String? token;
  const BrowserRecoveryCheck(this.action, [this.token]);
}

/// Uses monotonic host time and acknowledgements from a JS + native paint probe.
/// No screenshot comparison: an unchanged static page can still be healthy.
class BrowserRecoveryPolicy {
  static const probeInterval = 15000;
  static const loadGrace = 60000;
  static const stablePeriod = 300000;
  final String generation;
  BrowserRecoveryPolicy(this.generation);

  String? _pending;
  int _serial = 0;
  int _sentAt = 0;
  int _nextProbe = 0;
  int _graceUntil = 0;
  int _recoverNotBefore = 0;
  int _misses = 0;
  int _recoveries = 0;
  int? _healthySince;
  bool _started = false;
  int? _lastResponseAt;
  int? _lastResponseLatency;
  int? _lastScriptResponseAt;
  int? _lastScriptLatency;
  bool _pendingScriptResponded = false;
  int? _lastRecoveryMisses;
  String? _lastMissedStage;

  Map<String, Object?> diagnostics(int now) => {
        'missed_probes': _misses,
        'recovery_attempts': _recoveries,
        'pending_response': _pending != null,
        'pending_response_age_ms': _pending == null ? null : now - _sentAt,
        'last_response_age_ms':
            _lastResponseAt == null ? null : now - _lastResponseAt!,
        'last_response_latency_ms': _lastResponseLatency,
        'pending_script_responded': _pendingScriptResponded,
        'last_script_response_age_ms':
            _lastScriptResponseAt == null ? null : now - _lastScriptResponseAt!,
        'last_script_latency_ms': _lastScriptLatency,
        'last_recovery_missed_probes': _lastRecoveryMisses,
        'last_missed_stage': _lastMissedStage,
        'cooldown_remaining_ms': (_recoverNotBefore - now).clamp(0, 600000),
      };

  void loaded(int now) {
    _started = true;
    _pending = null;
    _misses = 0;
    _healthySince = null;
    _lastResponseAt = null;
    _lastResponseLatency = null;
    _lastScriptResponseAt = null;
    _lastScriptLatency = null;
    _pendingScriptResponded = false;
    _nextProbe = now;
    _graceUntil = now + loadGrace;
    // A successful load alone does not reset escalation. Require sustained
    // successful probes, otherwise a reload/stall loop never escalates.
  }

  bool scriptResponded(String token, int now) {
    if (token != _pending) return false;
    _pendingScriptResponded = true;
    _lastScriptResponseAt = now;
    _lastScriptLatency = now - _sentAt;
    return true;
  }

  bool acknowledge(String token, int now) {
    if (token != _pending) return false;
    _lastResponseAt = now;
    _lastResponseLatency = now - _sentAt;
    _pending = null;
    _pendingScriptResponded = false;
    _misses = 0;
    _healthySince ??= now;
    if (now - _healthySince! >= stablePeriod) {
      _recoveries = 0;
      _recoverNotBefore = 0;
    }
    return true;
  }

  BrowserRecoveryCheck? tick(int now, {required bool enabled}) {
    if (!enabled) {
      _pending = null;
      _pendingScriptResponded = false;
      _misses = 0;
      _healthySince = null;
      _graceUntil = now + loadGrace;
      _nextProbe = now;
      return null;
    }
    if (!_started) loaded(now);
    if (_pending != null) {
      if (now - _sentAt < probeInterval) return null;
      _lastMissedStage =
          _pendingScriptResponded ? 'native_paint' : 'script_or_renderer';
      _pending = null;
      _pendingScriptResponded = false;
      _healthySince = null;
      if (now >= _graceUntil && now >= _recoverNotBefore) _misses++;
    }
    if (_misses >= 3) {
      _lastRecoveryMisses = _misses;
      _misses = 0;
      _recoveries++;
      _healthySince = null;
      // Bounded exponential cooldown: persistent failures cannot create a
      // rapid reload/recreation loop. No full-app restart from this policy.
      final cooldown =
          (60000 * (1 << (_recoveries - 1).clamp(0, 4))).clamp(60000, 600000);
      _recoverNotBefore = now + cooldown;
      _nextProbe = now;
      return BrowserRecoveryCheck(_recoveries == 1
          ? BrowserRecoveryAction.reload
          : BrowserRecoveryAction.recreate);
    }
    if (now < _nextProbe) return null;
    final token = '$generation-${(++_serial).toRadixString(16)}';
    _pending = token;
    _pendingScriptResponded = false;
    _sentAt = now;
    _nextProbe = now + probeInterval;
    return BrowserRecoveryCheck(BrowserRecoveryAction.probe, token);
  }
}
