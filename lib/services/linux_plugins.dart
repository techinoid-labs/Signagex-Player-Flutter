import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'player_attributes.dart';
import 'app_sdk.dart';
import 'linux_diagnostics.dart';

/// One entry of `publish_player_plugins` (`{code}/plugins`, retained).
///
/// [url] is kept exactly as the backend sent it, query included (the signed
/// `t=` token the plugin page needs): nothing here parses or rebuilds it.
class PluginSpec {
  final String instanceId;
  final String url;
  final String version;

  /// The plugin's name in the CMS (`name`, else `plugin_key`), for messages.
  final String name;
  const PluginSpec(this.instanceId, this.url, this.version, [this.name = '']);

  /// How Device Events name this plugin.
  String get label => name.isNotEmpty ? name : instanceId;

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
          PluginSpec('${p['instance_id']}', '${p['url']}', '${p['version'] ?? ''}',
              '${p['name'] ?? p['plugin_key'] ?? ''}'.trim())
    ];
  }
}

/// One message from a wrapper page, put back together from its title frames.
class _Frames {
  String session = '';
  int doneMid = 0;
  int mid = 0;
  int total = 0;
  final List<String> parts = [];

  void reset(String newSession) {
    session = newSession;
    doneMid = 0;
    mid = 0;
    total = 0;
    parts.clear();
  }
}

/// Whether a plugin page is running, and its retries.
class _Health {
  PluginSpec spec;
  _Health(this.spec);
  Timer? check;
  Timer? retry;
  bool alive = false;
  int failures = 0;
  bool reported = false;

  void cancel() {
    check?.cancel();
    retry?.cancel();
    check = null;
    retry = null;
  }
}

/// Player plugins on Linux (backend docs/PLAYER_PLUGIN_CONTRACT.md).
///
/// Each plugin page runs in its own hidden webview. CEF here has no way to
/// inject a `SignageXPlugin` object before a page loads, so the page is loaded
/// in an iframe inside a small wrapper page. The plugin runtime posts every
/// `setAttributes` and `log` to `window.parent` as well (player-plugin.scripts
/// `post`), and the wrapper passes each message to the player through its
/// title. Chromium keeps at most 4096 characters of a title, so a message is
/// URI-encoded (no whitespace for the title to collapse) and sent in frames
/// `sxf:<session>:<n>:<message>:<frame>:<frames>:<text>` of at most
/// [frameChars]; the player acknowledges each frame (`__sgxFrameAck`) before
/// the wrapper shows the next, and an unacknowledged frame is shown again.
/// Values go to [PlayerAttributes] and are reported upstream as
/// `player_attributes` (merged per instance for 5 s); error logs go to
/// `player_logs`. A plugin is reloaded when its `version` changes and once
/// every 24 h.
///
/// Health: a page that sends nothing within [healthTimeout] of loading is
/// checked with a plain request to its address. An HTTP error (such as 403
/// for a missing or expired token) or no connection is written to Device
/// Events once per error per hour, and the page is reloaded with backoff
/// ([retryBase] doubling to [retryMax]). A page that answers but stays quiet
/// (outside its active hours, say) is left alone.
class LinuxPlugins extends ChangeNotifier {
  @visibleForTesting
  LinuxPlugins.forTest();
  LinuxPlugins._();
  static final LinuxPlugins instance = LinuxPlugins._();

  static const reportMerge = Duration(seconds: 5);
  static const dailyReload = Duration(hours: 24);

  /// Text per title frame: well under Chromium's 4096 character title limit.
  static const frameChars = 3000;

  /// Frames in one message at most (about 6 MB encoded).
  static const maxFrames = 2000;

  Duration healthTimeout = const Duration(seconds: 90);
  Duration retryBase = const Duration(minutes: 1);
  Duration retryMax = const Duration(minutes: 30);
  static const sameErrorQuiet = Duration(hours: 1);

  /// Requests the plugin page: null when it answers (status below 400), else
  /// the reason (`403`, `no connection`, ...). Never logs the address.
  Future<String?> Function(String url) probe = _httpProbe;

  /// Writes a Device Event (LinuxDiagnostics spool, sent as `player_logs`).
  Future<void> Function(String message, String type) record =
      (message, type) => LinuxDiagnostics.instance.record(message, type);
  DateTime Function() now = DateTime.now;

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
  /// that goes with every message (`sdk`) until the player acknowledges them
  /// (`__sgxAck`), and the player answers through `__signagexSdk.receive`,
  /// which posts into the app. Messages queue (an SDK-only message is sent
  /// once with the outbox as it is then) and go out in acknowledged frames.
  static String wrapperUrl(String pluginUrl) {
    final src = const HtmlEscape(HtmlEscapeMode.attribute).convert(pluginUrl);
    final html = '<!doctype html><html><head><meta charset="utf-8"></head>'
        '<body style="margin:0;overflow:hidden">'
        '<iframe id="p" src="$src" style="border:0;width:1px;height:1px"></iframe>'
        '<script>var outbox=[],next=1,f=document.getElementById("p"),'
        'S=Math.random().toString(36).slice(2,10)||"s",q=[],mid=0,cur=null,k=0,fr=0,at=0;'
        'function split(s){var a=[],i=0,e;while(i<s.length){e=Math.min(i+$frameChars,s.length);'
        'if(e<s.length){if(s.charAt(e-1)==="%")e-=1;else if(s.charAt(e-2)==="%")e-=2;}'
        'a.push(s.slice(i,e));i=e;}if(!a.length)a.push("");return a;}'
        'function frame(){fr++;at=Date.now();document.title="sxf:"+S+":"+fr+":"+mid+":"+k+":"+cur.length+":"+cur[k];}'
        'function pump(){while(!cur&&q.length){var m=q.shift(),t;'
        'try{t=split(encodeURIComponent(JSON.stringify({type:m.t,payload:m.p,sdk:outbox})));}catch(x){continue;}'
        'if(t.length>$maxFrames)continue;cur=t;mid++;k=0;}if(cur)frame();}'
        'function show(t,p){if(t==="sdk"){for(var i=0;i<q.length;i++)if(q[i].t==="sdk")return;}'
        'q.push({t:t,p:p});if(q.length>500)q.shift();if(!cur)pump();}'
        'addEventListener("message",function(e){var d=e.data;if(!d)return;'
        'if(d.source==="signagex-plugin"){show(d.type,d.payload);return;}'
        'if(d.__signagex===1&&e.source===f.contentWindow){outbox.push({i:next++,m:d});show("sdk",null);}});'
        'window.__signagexSdk={receive:function(j){try{f.contentWindow.postMessage(JSON.parse(j),"*");}catch(x){}}};'
        'window.__sgxAck=function(id){while(outbox.length&&outbox[0].i<=id)outbox.shift();};'
        'window.__sgxFrameAck=function(m,i){if(!cur||m!==mid||i!==k)return;k++;if(k>=cur.length)cur=null;pump();};'
        'setInterval(function(){if(cur&&Date.now()-at>2000)frame();},1000);'
        '</script></body></html>';
    return 'data:text/html;base64,${base64Encode(utf8.encode(html))}';
  }

  /// Uploaded plugin apps, by plugin instance: their SDK host and the last
  /// SDK message handled (the wrapper resends unacknowledged ones).
  final Map<String, AppSdkHost> _sdkHosts = {};
  final Map<String, int> _sdkLast = {};
  final Map<String, void Function(String js)> _evaluators = {};
  final Map<String, void Function()> _reloaders = {};
  final Map<String, _Frames> _frames = {};
  final Map<String, _Health> _health = {};
  final Map<String, DateTime> _lastRecorded = {};

  /// The plugin's hidden view is ready to run JavaScript in its wrapper;
  /// [reload] loads its page again (health retries).
  void attachView(String instanceId, void Function(String js) evaluate,
      {void Function()? reload}) {
    _evaluators[instanceId] = evaluate;
    if (reload != null) _reloaders[instanceId] = reload;
    _sdkLast.remove(instanceId);
    _frames.remove(instanceId);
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
    _reloaders.remove(instanceId);
    _sdkLast.remove(instanceId);
    _frames.remove(instanceId);
    _health.remove(instanceId)?.cancel();
    final host = _sdkHosts.remove(instanceId);
    if (host != null) AppSdkController.instance.unregister(host);
  }

  /// The view starts loading [spec]'s page (first open, new version, daily
  /// reload or a health retry): it has [healthTimeout] to send something.
  void viewOpened(PluginSpec spec) {
    final h = _health.putIfAbsent(spec.instanceId, () => _Health(spec));
    h.spec = spec;
    h.cancel();
    h.alive = false;
    h.check = Timer(healthTimeout, () => unawaited(_checkHealth(h)));
  }

  /// A message came from the plugin page: it runs.
  void _markAlive(String instanceId) {
    final h = _health[instanceId];
    if (h == null || h.alive) return;
    h.cancel();
    h.alive = true;
    h.failures = 0;
    if (h.reported) {
      h.reported = false;
      unawaited(record('Plugin ${h.spec.label} is loading again.', 'info').catchError((_) {}));
    }
  }

  Future<void> _checkHealth(_Health h) async {
    h.check = null;
    final id = h.spec.instanceId;
    if (h.alive || _health[id] != h) return;
    String? reason;
    try {
      reason = await probe(h.spec.url);
    } catch (_) {
      reason = 'no connection';
    }
    if (reason == null || h.alive || _health[id] != h) return;
    h.failures++;
    final key = '$id|$reason';
    final at = now();
    final last = _lastRecorded[key];
    if (last == null || at.difference(last) >= sameErrorQuiet) {
      _lastRecorded[key] = at;
      if (_lastRecorded.length > 200) _lastRecorded.remove(_lastRecorded.keys.first);
      h.reported = true;
      unawaited(record('Plugin ${h.spec.label} could not load ($reason). It will retry.', 'warning')
          .catchError((_) {}));
    }
    h.retry = Timer(retryDelay(h.failures), () {
      h.retry = null;
      if (_health[id] != h || h.alive) return;
      final reload = _reloaders[id];
      if (reload != null) {
        reload();
      } else {
        viewOpened(h.spec);
      }
    });
  }

  /// [retryBase] doubling per failure in a row, at most [retryMax].
  Duration retryDelay(int failures) {
    final exponent = math.min(math.max(failures - 1, 0), 20);
    final ms = retryBase.inMilliseconds * math.pow(2, exponent);
    return Duration(milliseconds: math.min(ms, retryMax.inMilliseconds).toInt());
  }

  static Future<String?> _httpProbe(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 20));
      final response = await request.close().timeout(const Duration(seconds: 20));
      await response.drain<void>().catchError((_) {});
      return response.statusCode >= 400 ? '${response.statusCode}' : null;
    } on TimeoutException {
      return 'no answer';
    } catch (_) {
      return 'no connection';
    } finally {
      client.close(force: true);
    }
  }

  /// Values a plugin wrote: stored on the screen and reported, merged for
  /// [reportMerge], as the plugin's (text clipped to the contract's 500).
  void acceptAttributes(String instanceId, Map payload) {
    final accepted = PlayerAttributes.instance.setFromPlugin(instanceId, payload);
    if (accepted.isEmpty) return;
    (_pendingReports[instanceId] ??= {}).addAll(PlayerAttributes.reportable(accepted));
    _reportTimer ??= Timer(reportMerge, flushReports);
  }

  /// A title change from plugin [instanceId]'s wrapper.
  void onTitle(String instanceId, String title) {
    if (title.startsWith('sxf:')) {
      _onFrame(instanceId, title);
      return;
    }
    final msg = parseTitle(title); // an unframed message (older wrapper)
    if (msg != null) _handleMessage(instanceId, msg);
  }

  /// One frame: kept in order, acknowledged (again, if seen before); the
  /// message is handled once its last frame is in.
  void _onFrame(String instanceId, String title) {
    final f = parseFrame(title);
    if (f == null) return;
    final s = _frames.putIfAbsent(instanceId, () => _Frames());
    if (s.session != f.session) {
      // A new wrapper page: its message and SDK ids start over.
      s.reset(f.session);
      _sdkLast.remove(instanceId);
    }
    void ack() => _evaluators[instanceId]
        ?.call('window.__sgxFrameAck && window.__sgxFrameAck(${f.mid},${f.index})');
    if (f.mid <= s.doneMid) return ack();
    if (f.mid != s.mid) {
      if (f.index != 0) return; // its first frame comes again
      s
        ..mid = f.mid
        ..total = f.total
        ..parts.clear();
    }
    if (f.total != s.total) return;
    if (f.index < s.parts.length) return ack();
    if (f.index > s.parts.length) return;
    s.parts.add(f.text);
    if (s.parts.length == s.total) {
      final encoded = s.parts.join();
      s
        ..doneMid = s.mid
        ..mid = 0
        ..parts.clear();
      ack();
      try {
        final msg = jsonDecode(Uri.decodeComponent(encoded));
        if (msg is Map) _handleMessage(instanceId, msg);
      } catch (_) {}
      return;
    }
    ack();
  }

  void _handleMessage(String instanceId, Map msg) {
    _markAlive(instanceId);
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

  /// `sxf:<session>:<n>:<message>:<frame>:<frames>:<text>` -> its parts.
  static ({String session, int mid, int index, int total, String text})? parseFrame(String title) {
    if (!title.startsWith('sxf:')) return null;
    final fields = <String>[];
    var start = 4;
    for (var i = 0; i < 5; i++) {
      final colon = title.indexOf(':', start);
      if (colon < 0) return null;
      fields.add(title.substring(start, colon));
      start = colon + 1;
    }
    final mid = int.tryParse(fields[2]);
    final index = int.tryParse(fields[3]);
    final total = int.tryParse(fields[4]);
    if (fields[0].isEmpty || mid == null || index == null || total == null) return null;
    if (mid < 1 || total < 1 || total > maxFrames || index < 0 || index >= total) return null;
    return (session: fields[0], mid: mid, index: index, total: total, text: title.substring(start));
  }
}
