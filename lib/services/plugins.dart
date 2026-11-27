import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/widgets.dart';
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
/// Each plugin page runs in a 1x1 WebView that is never shown
/// ([PluginLayer], mounted once under the player's content), which the
/// contract allows. WebView2 refuses headless pages ("Cannot create the
/// HeadlessInAppWebView instance"), so they are not used.
///
/// Windows did not run plugins, so plugins assigned in the CMS never set
/// their attributes on Windows screens.
class PluginRunner {
  PluginRunner._();
  static final PluginRunner instance = PluginRunner._();

  static const _dailyReload = Duration(hours: 24);

  /// What should be running, as [PluginLayer] builds it.
  final ValueNotifier<List<PluginSpec>> running = ValueNotifier(const []);
  Timer? _reloadTimer;

  /// `publish_player_plugins` data: `{plugins: [...]}`.
  Future<void> update(Object? data) async {
    final list = data is Map && data['plugins'] is List ? data['plugins'] as List : const [];
    final current = {for (final p in running.value) p.id: p};
    final next = <PluginSpec>[];
    for (final p in list) {
      if (p is! Map) continue;
      final id = '${p['instance_id'] ?? ''}'.trim();
      final url = '${p['url'] ?? ''}'.trim();
      if (id.isEmpty || !(url.startsWith('https://') || url.startsWith('http://'))) continue;
      final version = '${p['version'] ?? ''}';
      final existing = current[id];
      if (existing != null && existing.url == url && existing.version == version) {
        next.add(existing);
      } else {
        _log(existing == null ? 'plugin $id started' : 'plugin $id changed; reloading');
        next.add(PluginSpec(id, url, version, DateTime.now()));
      }
    }
    for (final id in current.keys) {
      if (!next.any((p) => p.id == id)) _log('plugin $id removed');
    }
    running.value = List.unmodifiable(next);
    _reloadTimer ??= Timer.periodic(const Duration(hours: 1), (_) => _reloadOld());
  }

  /// Unpair: plugins belong to the old pairing.
  Future<void> stopAll() async {
    if (running.value.isNotEmpty) _log('all plugins stopped');
    running.value = const [];
  }

  void _reloadOld() {
    final now = DateTime.now();
    var changed = false;
    final next = running.value.map((p) {
      if (now.difference(p.startedAt) < _dailyReload) return p;
      changed = true;
      _log('plugin ${p.id}: daily reload');
      return PluginSpec(p.id, p.url, p.version, now);
    }).toList();
    if (changed) running.value = List.unmodifiable(next);
  }

  /// A call from a plugin page's `SignageXPlugin` bridge.
  Object? onBridgeCall(String id, List<dynamic> args) {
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
          _log('plugin $id set ${accepted.keys.join(', ')}');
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

  String locationLiteral() {
    final location = AppSdkController.instance.env?.location();
    if (location == null) return '""';
    return jsonEncode(jsonEncode({'lat': location['lat'], 'lng': location['lng']}));
  }

  static void _log(String message) => debug.debugLog('Plugins', message);
}

class PluginSpec {
  const PluginSpec(this.id, this.url, this.version, this.startedAt);
  final String id;
  final String url;
  final String version;
  final DateTime startedAt;
}

/// The plugin pages, each in a 1x1 WebView that is never shown. Mounted once
/// in the player's root stack, under everything else.
class PluginLayer extends StatelessWidget {
  const PluginLayer({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<PluginSpec>>(
      valueListenable: PluginRunner.instance.running,
      builder: (context, plugins, _) {
        if (plugins.isEmpty) return const SizedBox.shrink();
        return Offstage(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final p in plugins)
                SizedBox(
                  // A new key (version or daily reload) means a fresh page.
                  key: ValueKey('plugin_${p.id}_${p.version}_${p.startedAt.millisecondsSinceEpoch}'),
                  width: 1,
                  height: 1,
                  child: InAppWebView(
                    initialUrlRequest: URLRequest(url: WebUri(p.url)),
                    initialSettings: InAppWebViewSettings(
                      javaScriptEnabled: true,
                      domStorageEnabled: true,
                      mediaPlaybackRequiresUserGesture: false,
                    ),
                    initialUserScripts: UnmodifiableListView([
                      UserScript(
                        source: pluginBridgeShim(PluginRunner.instance.locationLiteral()),
                        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                      ),
                    ]),
                    onWebViewCreated: (controller) {
                      controller.addJavaScriptHandler(
                        handlerName: 'SignageXPlugin',
                        callback: (args) => PluginRunner.instance.onBridgeCall(p.id, args),
                      );
                    },
                    onReceivedError: (controller, request, error) {
                      if (request.isForMainFrame != false) {
                        PluginRunner._log('plugin ${p.id} failed to load: ${error.description}');
                      }
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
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
