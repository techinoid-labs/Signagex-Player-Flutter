/// Pieces of restriction evaluation that do not need the player's state, so
/// they can be tested on their own. MqttViewModel.checkRestrictions uses them.
///
/// Date rules carry the meanings the backend writes them in (it rewrites
/// "don't play before / after / between" into these, see the backend's
/// campaign-restriction-player.formatter.ts), the same as on Android:
///   on      -- today is one of the listed days
///   not-on  -- today is none of the listed days
///   is-before / is-after -- strictly before / after the day
library;

/// The calendar day of a rule value ("2026-11-27" or an ISO date-time), or
/// null when it is not a date.
DateTime? ruleDay(String value) {
  final parsed = DateTime.tryParse(value.trim());
  if (parsed == null) return null;
  return DateTime(parsed.year, parsed.month, parsed.day);
}

DateTime _today(DateTime now) => DateTime(now.year, now.month, now.day);

/// `on`: today is one of [values].
bool dateIsOneOf(List<String> values, DateTime now) {
  final today = _today(now);
  return values.any((value) {
    final day = ruleDay(value);
    return day != null && day == today;
  });
}

/// `is-before`: today is strictly before the day in [value].
bool dateIsBefore(String value, DateTime now) {
  final day = ruleDay(value);
  return day != null && _today(now).isBefore(day);
}

/// `is-after`: today is strictly after the day in [value].
bool dateIsAfter(String value, DateTime now) {
  final day = ruleDay(value);
  return day != null && _today(now).isAfter(day);
}

/// A "don't play when" rule the backend could not rewrite into the opposite
/// operator (device attribute, location, long date ranges) arrives with
/// logic_operator NOT, and its result is negated -- as on Android.
bool applyLogicOperator(String? logicOperator, bool result) =>
    (logicOperator ?? '').trim().toUpperCase() == 'NOT' ? !result : result;

/// Time `is-between`: [now] is inside the window from [start] to [end], both
/// on today's date. When the end is before the start the window runs past
/// midnight (22:00 to 06:00): at/after the start OR at/before the end.
bool timeIsBetween(DateTime start, DateTime end, DateTime now) {
  final atOrAfterStart = !now.isBefore(start);
  final atOrBeforeEnd = !now.isAfter(end);
  return end.isBefore(start)
      ? (atOrAfterStart || atOrBeforeEnd)
      : (atOrAfterStart && atOrBeforeEnd);
}
