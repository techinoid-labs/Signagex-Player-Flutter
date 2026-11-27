import 'dart:async';
import 'dart:convert';

import '../utils/debug_log.dart' as debug;
import 'player_attributes.dart';

/// The web app JavaScript API host (`window.signage`), as in the backend's
/// docs/APP_SDK_CONTRACT.md and the Android player's AppSdkController.
///
/// The SDK is already inside every web app page the backend serves. The page
/// talks to the player through a `SignageXHost` object; Android injects a
/// native one. WebView2 has no synchronous native objects, so
/// [appSdkHostShim] defines `SignageXHost.postMessage` in the page and
/// forwards it to the player. The SDK then sends `hello` through it and waits
/// up to a second for the `welcome` that [AppSdkHost] sends back through
/// `window.__signagexSdk.receive`.
///
/// Before this, web apps on Windows ran standalone: `playbackInfo()` had no
/// screen or campaign, and calls such as `stopThisItem`, `sendEvent` or
/// `triggerInteractivity` went nowhere.
class AppSdkEnvironment {
  AppSdkEnvironment({
    required this.playerId,
    required this.playerName,
    required this.playerVersion,
    required this.playerTags,
    required this.location,
    required this.publish,
    required this.connected,
    required this.stopCurrentCampaign,
    required this.triggerLocalApi,
  });

  final String Function() playerId;
  final String Function() playerName;
  final String Function() playerVersion;
  final List<String> Function() playerTags;

  /// `{lat, lng, src}` or null when unknown.
  final Map<String, Object>? Function() location;

  /// Publishes one non-retained message on the screen's own topic.
  final void Function(Map<String, dynamic> message) publish;
  final bool Function() connected;
  final void Function() stopCurrentCampaign;

  /// Runs the local API triggers matching the value; true if any fired.
  final bool Function(String value, Object? params) triggerLocalApi;
}

/// What a web app is playing as (its `playbackInfo`).
class AppPlayback {
  const AppPlayback({
    this.campaignId,
    this.campaignName,
    this.campaignTags = const [],
    this.durationSeconds,
    this.reasonType = 'time',
    required this.startedAt,
  });

  final String? campaignId;
  final String? campaignName;
  final List<String> campaignTags;
  final int? durationSeconds;
  final String reasonType;
  final DateTime startedAt;
}

/// One web app page on screen (one per WebView).
class AppSdkHost {
  AppSdkHost({
    required this.instanceId,
    required this.evaluate,
    required this.playback,
    required this.size,
    required this.visible,
    required this.stopThisItem,
  });

  /// The last path segment of /v1/web-app-instance-offline/<instanceId>.
  final String instanceId;

  /// Runs JavaScript in the page.
  final void Function(String js) evaluate;
  final AppPlayback Function() playback;

  /// The zone size in logical (CSS) pixels, or null when not laid out yet.
  final ({double width, double height})? Function() size;
  final bool Function() visible;

  /// Ends this app's item [delayMs] from now; [stopParent] ends its campaign too.
  final void Function(int delayMs, bool stopParent) stopThisItem;

  bool _welcomed = false;
  bool _stopRequested = false;

  String get attributeSource => 'app:$instanceId';

  void post(Map<String, dynamic> message) {
    message['__signagex'] = 1;
    final quoted = jsonEncode(jsonEncode(message));
    evaluate('window.__signagexSdk && window.__signagexSdk.receive($quoted)');
  }

  void sendState(Map<String, dynamic> state) {
    if (!_welcomed) return;
    post({'type': 'state', 'state': state});
  }

  void sendResult(int id, Object? value) =>
      post({'type': 'result', 'id': id, 'value': value});

  void sendError(int id, String error) =>
      post({'type': 'result', 'id': id, 'error': error});

  /// The same app plays again without a reload (back to back in a zone).
  void restart() {
    if (!_welcomed) return;
    _stopRequested = false;
    post({'type': 'event', 'name': 'restart'});
    sendState({
      'playbackInfo': AppSdkController.instance.playbackInfo(this),
      'visible': visible(),
    });
  }
}

class AppSdkController {
  AppSdkController._();
  static final AppSdkController instance = AppSdkController._();

  /// The optional methods this build implements (welcome `methods`).
  static const methods = [
    'stopThisItem',
    'stopCurrentCampaign',
    'sendEvent',
    'log',
    'getGeoLocation',
    'getCurrentPosition',
    'triggerInteractivity',
    'getPlayerAttribute',
    'setPlayerAttribute',
    'setPlayerAttributes',
  ];

  static const _maxEventsPerHour = 200;
  static final _codePattern = RegExp(r'^[_a-zA-Z][-_0-9a-zA-Z]{0,127}$');
  static const _levels = {'debug', 'info', 'warning', 'error', 'fatal'};

  AppSdkEnvironment? env;
  final Set<AppSdkHost> _hosts = {};
  final List<Map<String, dynamic>> _pendingEvents = [];
  final List<DateTime> _eventTimes = [];
  final Map<String, Map<String, Object>> _pendingAttributes = {};
  Timer? _attributeTimer;
  bool _listening = false;

  int get openApps => _hosts.length;

  void register(AppSdkHost host) {
    _hosts.add(host);
    if (!_listening) {
      _listening = true;
      PlayerAttributes.instance.listeners.add(_onAttributesChanged);
    }
  }

  void unregister(AppSdkHost host) => _hosts.remove(host);

  /// A message from a page (the JSON string the SDK passed to postMessage).
  void onPageMessage(AppSdkHost host, Object? raw) {
    Map msg;
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! Map) return;
      msg = decoded;
    } catch (_) {
      return;
    }
    if (msg['__signagex'] != 1) return;
    switch (msg['type']) {
      case 'hello':
        host._welcomed = true;
        host.post(welcome(host));
        _log('welcome sent to app ${host.instanceId}');
        return;
      case 'call':
        final args = msg['args'] is List ? msg['args'] as List : const [];
        final id = msg['id'] is num ? (msg['id'] as num).toInt() : null;
        _log('app ${host.instanceId} called ${msg['method']}');
        try {
          _onCall(host, '${msg['method']}', args, id);
        } catch (e) {
          _log('call ${msg['method']} failed: $e');
          if (id != null) host.sendError(id, 'Failed');
        }
        return;
    }
  }

  Map<String, dynamic> welcome(AppSdkHost host) {
    final e = env;
    final size = host.size();
    final location = e?.location();
    return {
      'type': 'welcome',
      'platform': 'windows',
      'playerVersion': e?.playerVersion() ?? '',
      'methods': methods,
      'state': {
        'visible': host.visible(),
        if (size != null) 'size': {'width': size.width.round(), 'height': size.height.round()},
        'playbackInfo': playbackInfo(host),
        'attrs': PlayerAttributes.instance.plainValues(),
        if (location != null)
          'position': {
            'coords': {
              'latitude': location['lat'],
              'longitude': location['lng'],
              'accuracy': null,
              'altitude': null,
              'altitudeAccuracy': null,
              'heading': null,
              'speed': null,
            },
            'timestamp': DateTime.now().millisecondsSinceEpoch,
          },
      },
    };
  }

  Map<String, dynamic> playbackInfo(AppSdkHost host) {
    final p = host.playback();
    final e = env;
    return {
      'reason': {
        'type': p.reasonType,
        'timestamp': p.startedAt.millisecondsSinceEpoch ~/ 1000,
      },
      'campaign': {
        'id': p.campaignId,
        'name': p.campaignName,
        'duration': p.durationSeconds,
        'tags': p.campaignTags,
        'attrs': <String, Object>{},
      },
      'player': {
        'id': e?.playerId() ?? '',
        'name': e?.playerName() ?? '',
        'version': e?.playerVersion() ?? '',
        'tags': e?.playerTags() ?? const <String>[],
        'attrs': <String, Object>{},
      },
    };
  }

  void _onCall(AppSdkHost host, String method, List args, int? id) {
    final e = env;
    switch (method) {
      case 'shown':
        return;
      case 'stopThisItem':
        if (host._stopRequested) return; // at most once per playback
        host._stopRequested = true;
        final delay = args.isNotEmpty && args[0] is num ? (args[0] as num).toInt() : 0;
        final stopParent = args.length > 1 && args[1] == true;
        host.stopThisItem(delay < 0 ? 0 : delay, stopParent);
        return;
      case 'stopCurrentCampaign':
        e?.stopCurrentCampaign();
        return;
      case 'sendEvent':
        _sendEvent(host, args);
        return;
      case 'log':
        _log('app ${host.instanceId} '
            '[${args.isNotEmpty ? args[0] : ''}] ${args.length > 2 ? args[2] : ''}');
        return;
      case 'getGeoLocation':
        if (id == null) return;
        final location = e?.location();
        if (location == null) {
          host.sendError(id, 'No location available');
        } else {
          host.sendResult(id, location);
        }
        return;
      case 'triggerInteractivity':
        final value = args.isNotEmpty ? '${args[0]}' : '';
        if (value.isEmpty) return;
        final fired = e?.triggerLocalApi(value, args.length > 1 ? args[1] : null) ?? false;
        _log('app ${host.instanceId} triggerInteractivity("$value") -> ${fired ? 'fired' : 'no match'}');
        if (id != null) host.sendResult(id, fired);
        return;
      case 'setPlayerAttributes':
        final attrs = args.isNotEmpty && args[0] is Map ? args[0] as Map : null;
        if (attrs == null) return;
        final accepted =
            PlayerAttributes.instance.setFromPlugin(host.attributeSource, attrs);
        reportAttributes(host.instanceId, accepted);
        if (id != null) host.sendResult(id, true);
        return;
      default:
        if (id != null) host.sendError(id, 'Not supported');
    }
  }

  void _sendEvent(AppSdkHost host, List args) {
    final level = args.isNotEmpty ? '${args[0]}'.toLowerCase() : '';
    final code = args.length > 1 ? '${args[1]}' : '';
    if (!_levels.contains(level) || !_codePattern.hasMatch(code)) return;
    var message = args.length > 2 ? '${args[2] ?? ''}' : '';
    if (message.length > 1024) message = message.substring(0, 1024);
    final extra = args.length > 3 && args[3] is Map ? args[3] as Map : null;
    if (extra != null && jsonEncode(extra).length > 16 * 1024) return;

    final now = DateTime.now();
    _eventTimes.removeWhere((t) => now.difference(t) > const Duration(hours: 1));
    if (_eventTimes.length >= _maxEventsPerHour) return;
    _eventTimes.add(now);
    _pendingEvents.add({
      'action': 'app_event',
      'sender': 'player',
      'level': level,
      'code': code,
      'message': message,
      if (extra != null) 'extra': extra,
      'app_instance_id': host.instanceId,
      'date_time': now.toUtc().toIso8601String(),
    });
    if (_pendingEvents.length > _maxEventsPerHour) {
      _pendingEvents.removeRange(0, _pendingEvents.length - _maxEventsPerHour);
    }
    flush();
  }

  /// Values a plugin or app set: reported upstream as `player_attributes`,
  /// merged per instance for 5 seconds, kept while offline.
  void reportAttributes(String instanceId, Map<String, Object> accepted) {
    if (accepted.isEmpty) return;
    (_pendingAttributes[instanceId] ??= {}).addAll(accepted);
    _attributeTimer ??= Timer(const Duration(seconds: 5), () {
      _attributeTimer = null;
      flush();
    });
  }

  /// Sends what waits (events, attribute reports). Called on reconnect too.
  void flush() {
    final e = env;
    if (e == null || !e.connected()) return;
    while (_pendingEvents.isNotEmpty) {
      e.publish(_pendingEvents.removeAt(0));
    }
    if (_attributeTimer != null) return; // still merging
    for (final entry in _pendingAttributes.entries.toList()) {
      e.publish({
        'action': 'player_attributes',
        'sender': 'player',
        'instance_id': entry.key,
        'attrs': entry.value,
      });
      _pendingAttributes.remove(entry.key);
    }
  }

  void _onAttributesChanged(Map<String, Object?> changed, {String? except}) {
    for (final host in List.of(_hosts)) {
      if (except != null && host.attributeSource == except) continue;
      host.sendState({'attrs': changed});
    }
  }

  static void _log(String message) => debug.debugLog('AppSdk', message);
}

/// Defines `SignageXHost.postMessage` in a web app page and forwards it to
/// the player (handler `SignageXHost`). Web app pages only.
const String appSdkHostShim = r'''
(function () {
  if (window.SignageXHost) return;
  if (location.pathname.indexOf('/web-app-instance-offline/') < 0) return;
  var queue = [];
  function bridge() {
    return window.flutter_inappwebview && window.flutter_inappwebview.callHandler;
  }
  function flush() {
    if (!bridge()) return false;
    while (queue.length) window.flutter_inappwebview.callHandler('SignageXHost', queue.shift());
    return true;
  }
  window.addEventListener('flutterInAppWebViewPlatformReady', flush);
  var timer = setInterval(function () { if (flush()) clearInterval(timer); }, 20);
  setTimeout(function () { clearInterval(timer); }, 15000);
  window.SignageXHost = {
    postMessage: function (json) {
      queue.push(String(json));
      flush();
    }
  };
})();
''';

/// The app instance id of a web app page URL, or null for any other page.
String? webAppInstanceIdOf(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final segments = uri.pathSegments;
  final i = segments.indexOf('web-app-instance-offline');
  if (i < 0 || i + 1 >= segments.length) return null;
  final id = segments[i + 1].trim();
  return id.isEmpty ? null : id;
}
