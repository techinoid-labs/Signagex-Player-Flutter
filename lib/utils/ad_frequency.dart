import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// How often an ad may play, from the weekly rules the CMS sends in
/// `ad_slot.schedule.rules` (backend docs/PLAYER_AD_SLOT_CONTRACT.md, and the
/// Android player's AdFrequencyPolicy, which this follows rule for rule).
///
/// Each rule is `{days, from, to, plays_per_hour}`: ISO weekdays (1 = Monday
/// ... 7 = Sunday), the screen's local `HH:mm` (`24:00` = end of day, `to`
/// exclusive), and a cap per clock hour (absent = every loop). The CMS decides
/// WHEN an ad plays and republishes when that changes; the player keeps to
/// the hourly cap and spreads the plays over the hour.
///
/// Windows used to ignore the cap, so a capped ad played on every loop.
class AdFrequencyPolicy {
  AdFrequencyPolicy._();

  /// Plays may come a little early: loops never line up with the ideal gap.
  static const spacingTolerance = 0.9;

  static int? minutesOf(Object? raw) {
    final parts = raw?.toString().trim().split(':');
    if (parts == null || parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    if (h == 24 && m == 0) return 1440;
    if (h < 0 || h > 23 || m < 0 || m > 59) return null;
    return h * 60 + m;
  }

  /// The rules covering [now] (its weekday and time of day).
  static List<Map> rulesCovering(List<Map> rules, DateTime now) {
    final minutes = now.hour * 60 + now.minute;
    return rules.where((rule) {
      final days = (rule['days'] is List ? rule['days'] as List : const [])
          .map((d) => int.tryParse('$d'))
          .whereType<int>()
          .toList();
      final from = minutesOf(rule['from']);
      final to = minutesOf(rule['to']);
      if (from == null || to == null) return false;
      return (days.isEmpty || days.contains(now.weekday)) &&
          minutes >= from &&
          minutes < to;
    }).toList();
  }

  /// The hourly cap right now, or null for no cap. Overlapping rules: the
  /// most generous wins, and a rule without a cap means every loop. Outside
  /// every rule there is no cap here: the CMS stops sending the ad's items
  /// outside its schedule, and a clock a minute off must not blank the zone.
  static int? playsPerHourNow(List<Map> rules, DateTime now) {
    final covering = rulesCovering(rules, now);
    if (covering.isEmpty) return null;
    if (covering.any((r) => r['plays_per_hour'] == null)) return null;
    final caps = covering
        .map((r) => int.tryParse('${r['plays_per_hour']}'))
        .whereType<int>()
        .toList();
    if (caps.isEmpty) return null;
    return caps.reduce((a, b) => a > b ? a : b);
  }

  /// null when the ad may play; otherwise why not.
  static String? blockReason({
    required int? cap,
    required int playsThisHour,
    required DateTime? lastPlayStart,
    required DateTime now,
  }) {
    if (cap == null) return null;
    if (cap <= 0) return 'no_plays_allowed';
    if (playsThisHour >= cap) return 'hourly_cap';
    if (lastPlayStart != null) {
      final gapMs = 3600000 ~/ cap;
      if (now.difference(lastPlayStart).inMilliseconds < (gapMs * spacingTolerance)) {
        return 'spacing';
      }
    }
    return null;
  }
}

/// Plays started per ad space (`slot_timeline_id`) in the current clock hour,
/// and when the last one started. Kept across restarts so a restart cannot
/// reset the hour's count.
class AdPlayCounter {
  AdPlayCounter._();
  static final AdPlayCounter instance = AdPlayCounter._();

  static const _prefsKey = 'ad_play_counter_v1';
  final Map<String, Map<String, dynamic>> _bySlot = {};
  bool _loaded = false;

  static String _hourKey(DateTime t) =>
      '${t.year}-${t.month}-${t.day}-${t.hour}';

  /// Reads the saved counts; call once at start-up. Until it has run the
  /// counts are empty, which only ever lets an ad play.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_prefsKey);
      if (raw == null) return;
      final data = jsonDecode(raw);
      if (data is Map) {
        data.forEach((k, v) {
          if (v is Map) _bySlot['$k'] = Map<String, dynamic>.from(v);
        });
      }
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      await (await SharedPreferences.getInstance())
          .setString(_prefsKey, jsonEncode(_bySlot));
    } catch (_) {}
  }

  int playsThisHour(String slotId, DateTime now) {
    final entry = _bySlot[slotId];
    if (entry == null || entry['hour'] != _hourKey(now)) return 0;
    return (entry['count'] as num?)?.toInt() ?? 0;
  }

  DateTime? lastPlayStart(String slotId) {
    final ms = (_bySlot[slotId]?['last'] as num?)?.toInt();
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  void recordStart(String slotId, DateTime now) {
    final hour = _hourKey(now);
    final entry = _bySlot[slotId];
    final count = entry != null && entry['hour'] == hour
        ? ((entry['count'] as num?)?.toInt() ?? 0) + 1
        : 1;
    _bySlot[slotId] = {'hour': hour, 'count': count, 'last': now.millisecondsSinceEpoch};
    // Keep the last start across the hour boundary (spacing needs it); forget
    // ad spaces that have not played for a couple of hours.
    final cutoff = now.millisecondsSinceEpoch - 2 * 3600000;
    _bySlot.removeWhere((_, v) => ((v['last'] as num?)?.toInt() ?? 0) < cutoff);
    _save();
  }

  /// Whether this ad item may play now (its hourly cap and spacing).
  String? blockReasonFor(String? slotId, List<Map>? rules, DateTime now) {
    if (slotId == null || slotId.isEmpty || rules == null || rules.isEmpty) return null;
    return AdFrequencyPolicy.blockReason(
      cap: AdFrequencyPolicy.playsPerHourNow(rules, now),
      playsThisHour: playsThisHour(slotId, now),
      lastPlayStart: lastPlayStart(slotId),
      now: now,
    );
  }
}
