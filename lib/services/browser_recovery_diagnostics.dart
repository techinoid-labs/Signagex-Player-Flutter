import 'dart:convert';
import 'dart:io';

import '../utils/debug_log.dart' as debug;
import 'linux_diagnostics.dart';

/// Explicitly scoped browser telemetry. Never forward page console contents,
/// URLs with credentials/query strings, probe nonces, or page/customer data.
class BrowserRecoveryDiagnostics {
  BrowserRecoveryDiagnostics({
    Future<void> Function(String, String, String, Map<String, Object?>)? queue,
    Future<void> Function(String)? local,
  })  : _queue = queue ??
            ((message, level, eventId, details) => LinuxDiagnostics.instance
                .record(message, level,
                    incident: 'browser_responsiveness',
                    identity: eventId,
                    details: details)),
        _local = local ?? ((line) => debug.debugLog('BrowserRecovery', line));

  final Future<void> Function(String, String, String, Map<String, Object?>)
      _queue;
  final Future<void> Function(String) _local;
  int _sequence = 0;
  String? _incident;
  int? _lastSample;

  static Map<String, Object?> contentIdentity(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty) {
      return {'content_kind': 'other'};
    }
    final id = RegExp(
      r'^/v1/web-app-instance-offline/([a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12})/?$',
    ).firstMatch(uri.path)?.group(1);
    return {
      'content_kind': id == null ? 'web_page' : 'web_app_instance',
      // Construct from separate fields: Uri.origin can retain user information
      // in some URI implementations. Arbitrary path segments are not logged.
      'content_host': uri.host,
      if (id != null) 'content_instance_id': id,
    };
  }

  Future<void> report({
    required String event,
    required String message,
    required String level,
    required String url,
    required int browserGeneration,
    required int now,
    required Map<String, Object?> health,
    bool stalled = false,
    bool recovered = false,
    bool? monitoring,
  }) async {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    final eventId =
        '$pid-${DateTime.now().microsecondsSinceEpoch}-${++_sequence}';
    if (stalled) _incident ??= eventId;
    final details = <String, Object?>{
      'event': event,
      'browser_generation': browserGeneration,
      'player_host': Platform.localHostname,
      'host_uptime_ms': now,
      ...contentIdentity(url),
      ...health,
      if (_incident != null) 'incident_id': _incident,
      if (monitoring != null) 'monitoring': monitoring,
    };
    if (recovered) _incident = null;
    // Existing CMS versions retain ordinary log text but discard unknown
    // incident/detail fields. Preserve a compact, bounded copy there too;
    // the complete structured event remains in the rotating local log.
    final transportSummary = jsonEncode({
      'event': event,
      'id': eventId,
      if (details['incident_id'] != null) 'incident': details['incident_id'],
      'build': const String.fromEnvironment('APP_BUILD_ID',
          defaultValue: 'linux-config-dev'),
      'pid': pid,
      'browser': browserGeneration,
      if (details['content_instance_id'] != null)
        'content': details['content_instance_id'],
      'stage': health['last_missed_stage'],
      'missed':
          health['last_recovery_missed_probes'] ?? health['missed_probes'],
      'attempt': health['recovery_attempts'],
      'script_ms': health['last_script_response_age_ms'],
      'paint_ms': health['last_response_age_ms'],
      if (monitoring != null) 'monitoring': monitoring,
    });
    final transportMessage = '$message | BrowserRecovery $transportSummary';
    final line = jsonEncode({
      'schema_version': 1,
      'event_id': eventId,
      'date_time': timestamp,
      'app_version': const String.fromEnvironment('APP_BUILD_ID',
          defaultValue: 'linux-config-dev'),
      'process_id': pid,
      'type': level,
      'log': message,
      'details': details,
    });
    // A failed transport/local disk write cannot prevent the other sink or
    // player recovery. Local rotation is bounded by the existing debug logger.
    await Future.wait([
      Future<void>.sync(() => _queue(transportMessage, level, eventId, details))
          .catchError((_) {}),
      Future<void>.sync(() => _local(line)).catchError((_) {}),
    ]);
  }

  Future<void> sample({
    required String url,
    required int browserGeneration,
    required int now,
    required Map<String, Object?> health,
    required bool monitoring,
  }) async {
    if (_lastSample != null && now - _lastSample! < 300000) return;
    _lastSample = now;
    await report(
        event: 'health_sample',
        message: 'Web browser responsiveness sample',
        level: 'info',
        url: url,
        browserGeneration: browserGeneration,
        now: now,
        health: health,
        monitoring: monitoring);
  }
}
