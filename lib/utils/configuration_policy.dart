// Player Configuration time rules, pure so they are unit tested.
//
// Ported from the Android reference player (data/settings/ScheduleWindow.kt,
// WorkingHours.kt, PlayerConfigRuntime.brightnessFor, RebootSchedule) and
// checked against the CMS form (signageX-frontend settingsForm.ts):
// - days are a Sunday-first string of seven 0/1 flags, stored as `"0111110"`
//   or a one-element list `["0111110"]`;
// - times are "HH:mm" in the device's local time ("24:00" is end of day);
// - a range whose end is not after its start runs past midnight and belongs
//   to the day it STARTS on ("Fri 22:00-06:00" covers Saturday 03:00);
// - malformed rows and rows with no day ticked are dropped (they never apply).

class ScheduleRange {
  ScheduleRange(this.days, this.fromMinute, this.toMinute);

  /// Indexed Sunday = 0 .. Saturday = 6.
  final List<bool> days;
  final int fromMinute;
  final int toMinute;

  bool get overnight => toMinute <= fromMinute;
}

const _minutesPerDay = 24 * 60;

/// "HH:mm" -> minutes since midnight; null when malformed. "24:00" = 1440.
int? parseScheduleTime(Object? value) {
  final parts = value?.toString().trim().split(':');
  if (parts == null || parts.length != 2) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null) return null;
  if (h == 24 && m == 0) return _minutesPerDay;
  if (h < 0 || h > 23 || m < 0 || m > 59) return null;
  return h * 60 + m;
}

/// `"0111110"`, `["0111110"]` or null. Anything else ticks no day.
List<bool> parseScheduleDays(Object? value, {bool nullMeansEveryDay = false}) {
  if (value == null && nullMeansEveryDay) return List.filled(7, true);
  final raw = (value is List
          ? (value.isEmpty ? null : value.first?.toString())
          : value?.toString())
      ?.trim();
  if (raw == null || !RegExp(r'^[01]{7}$').hasMatch(raw)) {
    return List.filled(7, false);
  }
  return [for (var i = 0; i < 7; i++) raw[i] == '1'];
}

/// Ranges that can ever apply. Brightness rows carry no days: every day.
List<ScheduleRange> parseScheduleRanges(Object? rows,
    {bool rowsWithoutDaysAreDaily = false}) {
  if (rows is! List) return const [];
  final ranges = <ScheduleRange>[];
  for (final row in rows) {
    if (row is! Map) continue;
    final from = parseScheduleTime(row['from']);
    final to = parseScheduleTime(row['to']);
    if (from == null || to == null) continue;
    final days = parseScheduleDays(row['days'],
        nullMeansEveryDay: rowsWithoutDaysAreDaily);
    if (!days.contains(true)) continue;
    ranges.add(ScheduleRange(days, from, to));
  }
  return ranges;
}

int _dayIndex(DateTime now) => now.weekday % 7; // Sunday = 0
int _minuteOfDay(DateTime now) => now.hour * 60 + now.minute;

bool isInsideRange(ScheduleRange range, DateTime now) {
  final day = _dayIndex(now);
  final minute = _minuteOfDay(now);
  if (!range.overnight) {
    return range.days[day] &&
        minute >= range.fromMinute &&
        minute < range.toMinute;
  }
  final yesterday = (day + 6) % 7;
  return (range.days[day] && minute >= range.fromMinute) ||
      (range.days[yesterday] && minute < range.toMinute);
}

bool isInsideAnyRange(List<ScheduleRange> ranges, DateTime now) =>
    ranges.any((range) => isInsideRange(range, now));

/// The next moment any range starts after [now], within a week; null when none.
DateTime? nextScheduleStart(List<ScheduleRange> ranges, DateTime now) {
  if (ranges.isEmpty) return null;
  DateTime? best;
  for (var offset = 0; offset <= 7; offset++) {
    final day = DateTime(now.year, now.month, now.day + offset);
    final index = _dayIndex(day);
    for (final range in ranges) {
      if (!range.days[index] || range.fromMinute >= _minutesPerDay) continue;
      final start = DateTime(day.year, day.month, day.day,
          range.fromMinute ~/ 60, range.fromMinute % 60);
      if (start.isAfter(now) && (best == null || start.isBefore(best))) {
        best = start;
      }
    }
    if (best != null) return best;
  }
  return best;
}

/// Outside-working-hours modes the CMS offers (Android WorkingHours.Mode).
const offHoursModes = <String>{
  'display_off',
  'black_screen',
  'message',
  'content',
  'continue',
};

/// Where the working schedule puts the screen right now.
class WorkingHoursState {
  const WorkingHoursState.open()
      : open = true,
        mode = null,
        message = null,
        contentUrl = null,
        contentKind = null,
        opensAt = null;

  const WorkingHoursState.closed({
    required String this.mode,
    this.message,
    this.contentUrl,
    this.contentKind,
    this.opensAt,
  }) : open = false;

  final bool open;

  /// display_off, black_screen, message or content (never continue).
  final String? mode;
  final String? message;
  final String? contentUrl;
  final String? contentKind;
  final DateTime? opensAt;

  @override
  bool operator ==(Object other) =>
      other is WorkingHoursState &&
      other.open == open &&
      other.mode == mode &&
      other.message == message &&
      other.contentUrl == contentUrl &&
      other.contentKind == contentKind &&
      other.opensAt == opensAt;

  @override
  int get hashCode =>
      Object.hash(open, mode, message, contentUrl, contentKind, opensAt);

  @override
  String toString() => open ? 'open' : 'closed($mode)';
}

/// Android WorkingHours.evaluate: an unknown mode is black (never keep
/// playing by accident); a custom schedule with no usable range stays open
/// (a blank fleet is worse than a lit one); message/content with nothing to
/// show degrade to black.
WorkingHoursState evaluateWorkingHours(Object? schedule, DateTime now) {
  if (schedule is! Map) return const WorkingHoursState.open();
  final ranges = parseScheduleRanges(schedule['schedule']);
  final type = schedule['type']?.toString().trim().toLowerCase();
  final custom = type == 'always'
      ? false
      : type == 'custom'
          ? true
          : ranges.isNotEmpty;
  if (!custom || ranges.isEmpty) return const WorkingHoursState.open();
  if (isInsideAnyRange(ranges, now)) return const WorkingHoursState.open();

  final off = schedule['off_hours'] is Map ? schedule['off_hours'] as Map : {};
  final rawMode = off['mode']?.toString().trim().toLowerCase();
  var mode = offHoursModes.contains(rawMode) ? rawMode! : 'black_screen';
  if (mode == 'continue') return const WorkingHoursState.open();
  final message = off['message']?.toString().trim();
  final content = off['content'] is Map ? off['content'] as Map : null;
  final url = content?['url']?.toString().trim() ?? '';
  if (mode == 'message' && (message == null || message.isEmpty)) {
    mode = 'black_screen';
  }
  final validUrl = url.startsWith('https://') || url.startsWith('http://');
  if (mode == 'content' && !validUrl) mode = 'black_screen';
  return WorkingHoursState.closed(
    mode: mode,
    message: (message == null || message.isEmpty) ? null : message,
    contentUrl: mode == 'content' ? url : null,
    contentKind: mode == 'content' && content != null ? content['kind']?.toString() : null,
    opensAt: nextScheduleStart(ranges, now),
  );
}

/// A whole percentage 0-100, or null when absent/invalid ("leave it alone").
int? configurationPercent(Object? raw) {
  if (raw == null) return null;
  final value = raw is num ? raw : num.tryParse(raw.toString());
  if (value == null || !value.isFinite) return null;
  return value.round().clamp(0, 100).toInt();
}

/// The brightness for [now]: a scheduled range's level, else the default
/// value. Null means "not set": leave the screen alone.
int? brightnessFor(Object? brightness, DateTime now) {
  if (brightness is! Map) return null;
  if (brightness['mode']?.toString().toLowerCase() == 'schedule') {
    final rows = brightness['schedule'];
    if (rows is List) {
      for (final row in rows) {
        if (row is! Map) continue;
        final ranges = parseScheduleRanges([row], rowsWithoutDaysAreDaily: true);
        if (ranges.isNotEmpty && isInsideRange(ranges.first, now)) {
          final level = configurationPercent(row['value']);
          if (level != null) return level;
        }
      }
    }
  }
  return configurationPercent(brightness['value']);
}

const _weekdays = [
  'sunday',
  'monday',
  'tuesday',
  'wednesday',
  'thursday',
  'friday',
  'saturday',
];

/// A scheduled reboot falls due this minute: `daily` or a weekday name at
/// "HH:mm" (Android RebootSchedule.isDue).
bool rebootDue(Object? reboot, DateTime now) {
  if (reboot is! Map) return false;
  final day = reboot['day']?.toString().trim().toLowerCase() ?? '';
  if (day.isEmpty || day == 'none') return false;
  final minute = parseScheduleTime(reboot['time']);
  if (minute == null) return false;
  if (day != 'daily' && day != _weekdays[_dayIndex(now)]) return false;
  return _minuteOfDay(now) == minute;
}

/// The once-per-minute key a due reboot is recorded under, so a box that is
/// back up within the same minute does not reboot again.
String rebootStamp(DateTime now) =>
    '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
    '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

/// Download window (Connectivity -> Download schedule): with no usable
/// range, downloads run at any time.
bool insideDownloadWindow(Object? policy, DateTime now) {
  if (policy is! Map) return true;
  final ranges = parseScheduleRanges(policy['schedule']);
  return ranges.isEmpty || isInsideAnyRange(ranges, now);
}

/// Why new content may not be downloaded right now, or null when it may.
/// [networkType] is 'wifi', 'wired', 'other' or null (unknown).
String? downloadBlockReasonFor(Object? policy, DateTime now,
    {String? networkType}) {
  if (policy is! Map) return null;
  if (policy['data_saving_mode'] == true) return 'data saving mode is on';
  if (!insideDownloadWindow(policy, now)) {
    return 'outside the download schedule';
  }
  final restriction = policy['download_restrictions']?.toString() ?? '';
  if (restriction == 'wifi' && networkType != 'wifi') {
    return 'downloads are limited to Wi-Fi (network: ${networkType ?? 'unknown'})';
  }
  if (restriction == 'wired' && networkType != 'wired') {
    return 'downloads are limited to wired Ethernet (network: ${networkType ?? 'unknown'})';
  }
  return null;
}

/// "Opens today at 09:00" for the closed message.
String opensAtText(DateTime opens, DateTime now) {
  final time =
      '${opens.hour.toString().padLeft(2, '0')}:${opens.minute.toString().padLeft(2, '0')}';
  final today = DateTime(now.year, now.month, now.day);
  final days =
      DateTime(opens.year, opens.month, opens.day).difference(today).inDays;
  if (days == 0) return 'Opens today at $time';
  if (days == 1) return 'Opens tomorrow at $time';
  const names = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday'
  ];
  return 'Opens on ${names[opens.weekday - 1]} at $time';
}

/// Whether a new publish waits for the download policy. Only new downloads
/// wait: with no restriction (the default) or with every file already on
/// disk, the publish applies at once, exactly as before.
bool holdPublishForDownloadPolicy(
        {required String? blockReason, required bool allMediaCached}) =>
    blockReason != null && !allMediaCached;
