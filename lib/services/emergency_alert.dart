import 'package:flutter/painting.dart';

/// The picture shown beside an alert, drawn on the screen (no download, works
/// offline). Null: no picture, the text takes the space.
enum AlertScene { storm, flood, heat, winter, test }

/// The emergency alert a screen shows, read from the Emergency alerts plugin's
/// player attributes (backend player-plugin catalogue `emergency_alerts`):
/// alert_active, alert_event, alert_level, alert_severity, alert_text,
/// alert_details, alert_area, alert_source, alert_ends, alert_is_test.
class EmergencyAlert {
  final String event;

  /// 0 unknown, 1 minor, 2 moderate, 3 severe, 4 extreme.
  final int level;
  final String severity;

  /// What to do (the alert's instruction, or its description when it has none).
  final String instruction;

  /// What happened (empty when [instruction] already is the description).
  final String details;
  final String area;
  final String source;
  final DateTime? ends;
  final bool test;

  const EmergencyAlert({
    required this.event,
    required this.level,
    required this.severity,
    required this.instruction,
    required this.details,
    required this.area,
    required this.source,
    required this.ends,
    required this.test,
  });

  /// The alert to show now, or null. An alert past its end time is never shown,
  /// even when the screen is offline and the plugin could not clear it.
  static EmergencyAlert? fromAttributes(Map<String, Object> values, DateTime now) {
    final active = values['alert_active'];
    if (active != true && active != 'true') return null;
    String text(String key) => '${values[key] ?? ''}'.trim();
    final ends = DateTime.tryParse(text('alert_ends'));
    if (ends != null && !ends.isAfter(now)) return null;
    final level = values['alert_level'];
    final test = values['alert_is_test'] == true || values['alert_is_test'] == 'true';
    final event = text('alert_event');
    return EmergencyAlert(
      event: event.isEmpty ? 'Emergency Alert' : event,
      level: level is num ? level.toInt().clamp(0, 4) : int.tryParse('$level')?.clamp(0, 4) ?? 0,
      severity: text('alert_severity'),
      instruction: text('alert_text'),
      details: text('alert_details'),
      area: text('alert_area'),
      source: text('alert_source'),
      ends: ends,
      test: test,
    );
  }

  /// Band colour: red extreme, orange severe, amber moderate, slate otherwise.
  Color get color {
    if (test) return const Color(0xFF1F2937);
    if (level >= 4) return const Color(0xFFB91C1C);
    if (level == 3) return const Color(0xFFC2410C);
    if (level == 2) return const Color(0xFFB45309);
    return const Color(0xFF334155);
  }

  /// The "What to do" label colour, readable on white.
  Color get accent => test ? const Color(0xFF92400E) : color;

  /// The pill in the band: EXTREME, SEVERE, ... or TEST.
  String get badge {
    if (test) return 'TEST';
    final s = severity.trim();
    return s.isEmpty || s.toLowerCase() == 'unknown' ? 'ALERT' : s.toUpperCase();
  }

  AlertScene? get scene {
    if (test) return AlertScene.test;
    final e = event.toLowerCase();
    bool has(List<String> words) => words.any(e.contains);
    if (has(['flood', 'surge', 'tsunami'])) return AlertScene.flood;
    if (has(['tornado', 'thunderstorm', 'hurricane', 'tropical', 'wind', 'storm warning', 'storm watch'])) {
      // "Winter Storm" and "Ice Storm" are winter, below.
      if (!has(['winter', 'ice storm', 'snow', 'blizzard'])) return AlertScene.storm;
    }
    if (RegExp(r'\bice\b').hasMatch(e) || has(['winter', 'snow', 'blizzard', 'freeze', 'frost', 'cold', 'chill', 'sleet'])) return AlertScene.winter;
    if (has(['heat', 'excessive temperature'])) return AlertScene.heat;
    return null;
  }

  /// "1:00 PM", or "Fri 1:00 PM" when it ends on another day (screen's local time).
  String untilText(DateTime now) {
    final e = ends;
    if (e == null) return 'Until further notice';
    final local = e.toLocal();
    final n = now.toLocal();
    final h = local.hour % 12 == 0 ? 12 : local.hour % 12;
    final time = '$h:${local.minute.toString().padLeft(2, '0')} ${local.hour < 12 ? 'AM' : 'PM'}';
    final sameDay = local.year == n.year && local.month == n.month && local.day == n.day;
    if (sameDay) return time;
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return '${days[local.weekday - 1]} $time';
  }

  /// The source line: "National Weather Service" instead of an office name.
  String get sourceText {
    if (test) return 'SignageX';
    final s = source.trim();
    if (s.isEmpty || s.toUpperCase().startsWith('NWS')) return 'National Weather Service';
    return s;
  }

  /// Same alert as [other] (no repaint when nothing changed).
  bool same(EmergencyAlert? other) =>
      other != null &&
      other.event == event &&
      other.level == level &&
      other.severity == severity &&
      other.instruction == instruction &&
      other.details == details &&
      other.area == area &&
      other.source == source &&
      other.ends == ends &&
      other.test == test;
}
