import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'player_attributes.dart';
import 'app_sdk.dart';

/// One entry of `publish_player_plugins` (`{code}/plugins`, retained).
class PluginSpec {
  final String instanceId;
  final String url;
  final String version;
  const PluginSpec(this.instanceId, this.url, this.version);

  static List<PluginSpec> listFrom(Object? data) {
    final list = data is Map ? data['plugins'] : null;
    if (list is! List) return const [];
    final seen = <String>{};
    return [
      for (final p in list)
        if (p is Map &&
            '${p['instance_id'] ?? ''}'.isNotEmpty &&
            '${p['url'] ?? ''}'.startsWith('http') &&
            seen.add('${p['instance_id']}'))
          PluginSpec('${p['instance_id']}', '${p['url']}', '${p['version'] ?? ''}')
    ];
  }
}

/// Player plugins on Linux (backend docs/PLAYER_PLUGIN_CONTRACT.md).
///
/// Each plugin page runs in its own hidden webview. CEF here has no way to
/// inject a `SignageXPlugin` object before a page loads, so the page is loaded
/// in an iframe inside a small wrapper page. The plugin runtime posts every
/// `setAttributes` and `log` to `window.parent` as well (player-plugin.scripts
/// `post`), and the wrapper turns each message into a title change
/// `sxp:<n>:<json>`, which the player reads. Values go to [PlayerAttributes]
/// and are reported upstream as `player_attributes` (merged per instance for
/// 5 s); error logs go to `player_logs`. A plugin is reloaded when its
/// `version` changes and once every 24 h.
class LinuxPlugins extends ChangeNotifier {
  LinuxPlugins._();
  static final LinuxPlugins instance = LinuxPlugins._();

  static const reportMerge = Duration(seconds: 5);
  static const dailyReload = Duration(hours: 24);

  List<PluginSpec> plugins = const [];
  void Function(String message)? publish;
  bool Function()? connected;

  final Map<String, Map<String, Object>> _pendingReports = {};
  Timer? _reportTimer;
  Timer? _reloadTimer;
  int reloadGeneration = 0;

  void update(Object? data) {
    plugins = PluginSpec.listFrom(data);
    _reloadTimer ??= Timer.periodic(dailyReload, (_) {
      reloadGeneration++;
      notifyListeners();
    });
    notifyListeners();
  }

  /// The wrapper page: the plugin in a 1x1 iframe, messages to the title.
  ///
  /// It is also the parent frame of an uploaded plugin app, so it hosts the
  /// app SDK (`window.signage`): the app's SDK messages wait in an outbox
  /// that goes with every title (`sdk`) until the player acknowledges them
  /// (`__sgxAck`), so none is lost when titles change quickly, and the
  /// player answers through `__signagexSdk.receive`, which posts into the app.
  static String wrapperUrl(String pluginUrl) {
    final src = const HtmlEscape(HtmlEscapeMode.attribute).convert(pluginUrl);
    final html = '<!doctype html><html><head><meta charset="utf-8"></head>'
        '<body style="margin:0;overflow:hidden">'
        '<iframe id="p" src="$src" style="border:0;width:1px;height:1px"></iframe>'
        '<script>var n=0,outbox=[],next=1,f=document.getElementById("p");'
        'function show(t,p){n++;document.title="sxp:"+n+":"+JSON.stringify({type:t,payload:p,sdk:outbox});}'
        'addEventListener("message",function(e){var d=e.data;if(!d)return;'
        'if(d.source==="signagex-plugin"){show(d.type,d.payload);return;}'
        'if(d.__signagex===1&&e.source===f.contentWindow){outbox.push({i:next++,m:d});show("sdk",null);}});'
        'window.__signagexSdk={receive:function(j){try{f.contentWindow.postMessage(JSON.parse(j),"*");}catch(x){}}};'
        'window.__sgxAck=function(id){while(outbox.length&&outbox[0].i<=id)outbox.shift();};'
        '</script></body></html>';
    return 'data:text/html;base64,${base64Encode(utf8.encode(html))}';
  }

  /// Uploaded plugin apps, by plugin instance: their SDK host and the last
  /// SDK message handled (the wrapper resends unacknowledged ones).
  final Map<String, AppSdkHost> _sdkHosts = {};
  final Map<String, int> _sdkLast = {};
  final Map<String, void Function(String js)> _evaluators = {};

  /// The plugin's hidden view is ready to run JavaScript in its wrapper.
  void attachView(String instanceId, void Function(String js) evaluate) {
    _evaluators[instanceId] = evaluate;
    _sdkLast.remove(instanceId);
    final host = AppSdkHost(
      instanceId: instanceId,
      evaluate: evaluate,
      playback: () => AppPlayback(startedAt: DateTime.now(), reasonType: 'plugin'),
      size: () => (width: 1.0, height: 1.0),
      visible: () => true,
      stopThisItem: (_, __) {},
      onSetAttributes: (attrs) => acceptAttributes(instanceId, attrs),
    );
    final old = _sdkHosts[instanceId];
    if (old != null) AppSdkController.instance.unregister(old);
    _sdkHosts[instanceId] = host;
    AppSdkController.instance.register(host);
  }

  /// The wrapper page loaded (again): its SDK message ids start over.
  void pageLoaded(String instanceId) => _sdkLast.remove(instanceId);

  /// The plugin's view is gone.
  void detachView(String instanceId) {
    _evaluators.remove(instanceId);
    _sdkLast.remove(instanceId);
    final host = _sdkHosts.remove(instanceId);
    if (host != null) AppSdkController.instance.unregister(host);
  }

  /// Values a plugin wrote: stored on the screen and reported, merged for
  /// [reportMerge], as the plugin's.
  void acceptAttributes(String instanceId, Map payload) {
    final accepted = PlayerAttributes.instance.setFromPlugin(instanceId, payload);
    if (accepted.isEmpty) return;
    (_pendingReports[instanceId] ??= {}).addAll(accepted);
    _reportTimer ??= Timer(reportMerge, flushReports);
  }

  /// A title change from plugin [instanceId]'s wrapper.
  void onTitle(String instanceId, String title) {
    final msg = parseTitle(title);
    if (msg == null) return;
    _handleSdk(instanceId, msg['sdk']);
    final type = msg['type'];
    final payload = msg['payload'];
    if (type == 'attributes' && payload is Map) {
      acceptAttributes(instanceId, payload);
    } else if (type == 'log' && payload is Map && '${payload['level']}' == 'error') {
      if (connected?.call() == true) {
        publish?.call(jsonEncode({
          'action': 'player_logs',
          'log': 'Plugin error',
          'name': '${payload['message'] ?? ''}'.substring(0, min300('${payload['message'] ?? ''}')),
          'type': 'error',
          'date_time': DateTime.now().toIso8601String(),
        }));
      }
    }
  }

  /// The plugin app's SDK messages not handled yet, then the acknowledgement.
  void _handleSdk(String instanceId, Object? outbox) {
    if (outbox is! List || outbox.isEmpty) return;
    final host = _sdkHosts[instanceId];
    var last = _sdkLast[instanceId] ?? 0;
    for (final entry in outbox) {
      if (entry is! Map || entry['i'] is! num) continue;
      final id = (entry['i'] as num).toInt();
      if (id <= last) continue; // handled, waiting for its acknowledgement
      last = id;
      if (host != null) AppSdkController.instance.onPageMessage(host, entry['m']);
    }
    _sdkLast[instanceId] = last;
    _evaluators[instanceId]?.call('window.__sgxAck && window.__sgxAck($last)');
  }

  static int min300(String s) => s.length < 300 ? s.length : 300;

  /// Sends the merged values; kept for the next connect when offline.
  void flushReports() {
    _reportTimer = null;
    if (_pendingReports.isEmpty) return;
    if (connected?.call() != true || publish == null) {
      _reportTimer = Timer(const Duration(seconds: 30), flushReports);
      return;
    }
    _pendingReports.forEach((id, attrs) {
      publish!(jsonEncode({
        'action': 'player_attributes',
        'sender': 'player',
        'instance_id': id,
        'attrs': attrs,
      }));
    });
    _pendingReports.clear();
  }

  /// `sxp:<n>:<json>` -> the message, else null.
  static Map? parseTitle(String title) {
    if (!title.startsWith('sxp:')) return null;
    final rest = title.substring(4);
    final colon = rest.indexOf(':');
    if (colon < 0) return null;
    try {
      final v = jsonDecode(rest.substring(colon + 1));
      return v is Map ? v : null;
    } catch (_) {
      return null;
    }
  }
}
