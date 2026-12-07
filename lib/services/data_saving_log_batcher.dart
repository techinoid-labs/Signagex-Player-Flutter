import 'dart:async';
import 'dart:convert';

/// Connectivity > data saving mode: CMS log lines (`player_logs`) wait and go
/// out together every [interval] (CMS help: "sends logs only every 15
/// minutes"), as on Android. Nothing is dropped up to [maxHeld] lines; the
/// oldest go first beyond that. Every other message is untouched.
///
/// [offer] is asked about each publish: true = held here (do not send now).
/// [tick] runs every [tickEvery] while lines wait: the batch goes when the
/// interval has passed, or at once when data saving was turned off. A batch
/// waits while the screen is offline (nothing is lost to a dropped link).
class DataSavingLogBatcher {
  DataSavingLogBatcher({
    required this.send,
    required this.holding,
    required this.canSend,
    this.interval = const Duration(minutes: 15),
    this.tickEvery = const Duration(seconds: 30),
    this.maxHeld = 300,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;

  final void Function(String topic, String message) send;
  final bool Function() holding;
  final bool Function() canSend;
  final Duration interval;
  final Duration tickEvery;
  final int maxHeld;
  final DateTime Function() clock;

  final List<({String topic, String message})> _held = [];
  DateTime? _lastBatch;
  Timer? _timer;

  int get heldCount => _held.length;

  static bool isPlayerLog(String message) {
    if (!message.contains('player_logs')) return false;
    try {
      final decoded = jsonDecode(message);
      return decoded is Map && decoded['action'] == 'player_logs';
    } catch (_) {
      return false;
    }
  }

  bool offer(String topic, String message) {
    if (!isPlayerLog(message)) return false;
    if (!holding()) {
      // Data saving just went off: what waited goes first, in order.
      if (_held.isNotEmpty) flush();
      return false;
    }
    _held.add((topic: topic, message: message));
    while (_held.length > maxHeld) {
      _held.removeAt(0);
    }
    _timer ??= Timer.periodic(tickEvery, (_) => tick());
    return true;
  }

  void tick() {
    if (_held.isEmpty) {
      _stop();
      return;
    }
    final last = _lastBatch;
    if (holding() && last != null && clock().difference(last) < interval) {
      return;
    }
    flush();
  }

  /// Sends what waited (kept when offline, for the next tick).
  void flush() {
    if (_held.isEmpty || !canSend()) return;
    _lastBatch = clock();
    final batch = List.of(_held);
    _held.clear();
    for (final line in batch) {
      send(line.topic, line.message);
    }
    _stop();
  }

  void _stop() {
    if (_held.isNotEmpty) return;
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
