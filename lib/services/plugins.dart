import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../utils/debug_log.dart' as debug;
import 'app_sdk.dart';
import 'player_attributes.dart';

/// Player plugins (backend docs/PLAYER_PLUGIN_CONTRACT.md; Android
/// PluginRunner): small hidden pages that call an outside API on their own
/// timer (weather, for example) and hand the result to the player as
/// attributes through a `SignageXPlugin` bridge.
///
/// `{code}/plugins` (`publish_player_plugins`) is the complete list: new
/// plugins start, removed ones stop, a changed `version` reloads, and every
/// page is reloaded once a day as a safety net.
///
/// Windows did not run plugins, so plugins assigned in the CMS never set
/// their attributes on Windows screens.
class PluginRunner {
  PluginRunner._();
  static final PluginRunner instance = PluginRunner._();

  static const _dailyReload = Duration(hours: 24);

  final Map<String, _RunningPlugin> _running = {};
  Timer? _reloadTimer;

  int get running => _running.length;

  /// `publish_player_plugins` data: `{plugins: [...]}`.
  Future<void> update(Object? data) async {
    final list = data is Map && data['plugins'] is List ? data['plugins'] as List : const [];
    final wanted = <String, Map>{};
    for (final p in list) {
      if (p is! Map) continue;
      final id = '${p['instance_id'] ?? ''}'.trim();
      final url = '${p['url'] ?? ''}'.trim();
      if (id.isEmpty || !(url.startsWith('https://') || url.startsWith('http://'))) continue;
      wanted[id] = p;
    }
    for (final id in _running.keys.toList()) {
      if (!wanted.containsKey(id)) {
        _log('plugin $id removed');
        await _stop(id);
      }
    }
    for (final entry in wanted.entries) {
      final running = _running[entry.key];
      final version = '${entry.value['version'] ?? ''}';
      final url = '${entry.value['url']}';
      if (running == null) {
        await _start(entry.key, url, version);
      } else if (running.version != version || running.url != url) {
        _log('plugin ${entry.key} changed; reloading');
        await _stop(entry.key);
        await _start(entry.key, url, version);
      }
    }
    _reloadTimer ??= Timer.periodic(const Duration(hours: 1), (_) => _reloadOld());
  }

  /// Unpair: plugins belong to the old pairing.
  Future<void> stopAll() async {
    for (final id in _running.keys.toList()) {
      await _stop(id);
    }
  }

  Future<void> _start(String id, String url, String version) async {
    final view = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        mediaPlaybackRequiresUserGesture: false,
      ),
      initialUserScripts: UnmodifiableListView([
        UserScript(
          source: pluginBridgeShim(_locationJson()),
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        ),
      ]),
      onWebViewCreated: (controller) {
        controller.addJavaScriptHandler(
          handlerName: 'SignageXPlugin',
          callback: (args) => _onBridgeCall(id, args),
        );
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame != false) {
          _log('plugin $id failed to load: ${error.description}');
        }
      },
    );
    final running = _RunningPlugin(view, url, version, DateTime.now());
    _running[id] = running;
    try {
      await view.run();
      _log('plugin $id started');
    } catch (e) {
      _log('plugin $id could not start: $e');
      _running.remove(id);
    }
  }

  Future<void> _stop(String id) async {
    final running = _running.remove(id);
    if (running == null) return;
    try {
      await running.view.dispose();
    } catch (_) {}
  }

  Future<void> _reloadOld() async {
    final now = DateTime.now();
    for (final entry in _running.entries.toList()) {
      if (now.difference(entry.value.startedAt) < _dailyReload) continue;
      _log('plugin ${entry.key}: daily reload');
      await _stop(entry.key);
      await _start(entry.key, entry.value.url, entry.value.version);
    }
  }

  Object? _onBridgeCall(String id, List<dynamic> args) {
    if (args.isEmpty) return null;
    final method = '${args[0]}';
    switch (method) {
      case 'setAttributes':
        try {
          final payload = jsonDecode('${args.length > 1 ? args[1] : ''}');
          final attrs = payload is Map ? payload['attrs'] : null;
          if (attrs is! Map) return null;
          // The plugin is identified by its own instance, whatever it claims.
          final accepted = PlayerAttributes.instance.setFromPlugin(id, attrs);
          AppSdkController.instance.reportAttributes(id, accepted);
        } catch (e) {
          _log('plugin $id setAttributes ignored: $e');
        }
        return null;
      case 'log':
        final level = args.length > 1 ? '${args[1]}' : 'info';
        final message = args.length > 2 ? '${args[2]}' : '';
        _log('plugin $id [$level] $message');
        if (level == 'error') {
          AppSdkController.instance.env?.publish({
            'action': 'player_logs',
            'log': 'Plugin error: $message',
            'type': 'error',
            'date_time': DateTime.now().toIso8601String(),
          });
        }
        return null;
    }
    return null;
  }

  String _locationJson() {
    final location = AppSdkController.instance.env?.location();
    if (location == null) return '""';
    return jsonEncode(jsonEncode({'lat': location['lat'], 'lng': location['lng']}));
  }

  static void _log(String message) => debug.debugLog('Plugins', message);
}

class _RunningPlugin {
  _RunningPlugin(this.view, this.url, this.version, this.startedAt);
  final HeadlessInAppWebView view;
  final String url;
  final String version;
  final DateTime startedAt;
}

/// The `SignageXPlugin` bridge in a plugin page: `setAttributes(json)`,
/// `getLocation()` (answered at once from the location known when the page
/// started, `""` when unknown) and `log(level, message)`.
String pluginBridgeShim(String locationJsonLiteral) => '''
(function () {
  if (window.SignageXPlugin) return;
  var location = $locationJsonLiteral;
  var queue = [];
  function flush() {
    if (!(window.flutter_inappwebview && window.flutter_inappwebview.callHandler)) return false;
    while (queue.length) window.flutter_inappwebview.callHandler.apply(null, ['SignageXPlugin'].concat(queue.shift()));
    return true;
  }
  window.addEventListener('flutterInAppWebViewPlatformReady', flush);
  var timer = setInterval(function () { if (flush()) clearInterval(timer); }, 50);
  setTimeout(function () { clearInterval(timer); }, 30000);
  function send(args) { queue.push(args); flush(); }
  window.SignageXPlugin = {
    setAttributes: function (json) { send(['setAttributes', String(json)]); },
    getLocation: function () { return location; },
    log: function (level, message) { send(['log', String(level), String(message)]); }
  };
})();
''';
