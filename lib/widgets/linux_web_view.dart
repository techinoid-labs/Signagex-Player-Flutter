import '../services/screen_handover.dart';
import 'dart:async';
import 'dart:io';
import '../services/linux_configuration.dart';
import '../services/linux_diagnostics.dart';
import '../services/app_sdk.dart';

import 'package:flutter/material.dart';
import 'package:webview_cef/webview_cef.dart' as cef;

import 'package:shared_preferences/shared_preferences.dart';

import '../utils/web_page_retry.dart';
import '../utils/web_stall_policy.dart';

/// Counts animation frames inside the page and answers with the count and
/// whether the page is visible. A hung page never answers; a page whose
/// drawing stopped answers with the same count every time.
const _frameProbe = "(function(){var w=window;if(!w.__sgxFrames){w.__sgxFrames=1;"
    "var t=function(){w.__sgxFrames++;w.requestAnimationFrame(t);};"
    "w.requestAnimationFrame(t);}return w.__sgxFrames+'|'+document.visibilityState;})()";
const _restartKey = 'linux_web_stall_restart_at';
const _rebootKey = 'linux_web_stall_reboot_at';

/// Linux native overrides report main-frame load failures through onLoadEnd.
/// Retry only confirmed failures; healthy live widgets are never reloaded.
/// A loaded page that freezes (stops answering or stops drawing) is reloaded,
/// then the player restarts, see [WebStallPolicy].
class LinuxWebView extends StatefulWidget {
  final String url;

  /// A web app on screen: what it plays as, for its app SDK
  /// (`window.signage`). Null for any other page.
  final AppPlayback Function()? appPlayback;

  /// The app asked to end its item (`stopThisItem`) after [delayMs].
  final void Function(int delayMs, bool stopParent)? onStopRequested;

  const LinuxWebView({super.key, required this.url, this.appPlayback, this.onStopRequested});

  @override
  State<LinuxWebView> createState() => _LinuxWebViewState();
}

class _LinuxWebViewState extends State<LinuxWebView> {
  late final cef.WebViewController _controller;
  final _retry = WebPageRetry();
  Timer? _timer;
  bool _checking = false;
  bool _failed = false;
  final _stall = WebStallPolicy();
  Timer? _stallTimer;
  bool _probing = false;
  bool _escalating = false;
  // Only trusted once the page has answered: a browser that cannot run the
  // probe at all must never look frozen.
  bool _probeWorks = false;

  /// The app SDK host of a web app page (see AppSdkController), and the last
  /// SDK message it handled.
  AppSdkHost? _sdk;
  int _sdkLast = 0;
  Size? _size;

  /// The held picture waits for this page's first load (ScreenHandover).
  int? _handover;

  void _handoverDone({Duration after = Duration.zero}) {
    final token = _handover;
    _handover = null;
    if (token == null) return;
    if (after == Duration.zero) {
      ScreenHandover.instance.done(token);
    } else {
      // Loaded is not yet drawn: give the page a moment for its first frame.
      Timer(after, () => ScreenHandover.instance.done(token));
    }
  }

  /// The page to load: a web app page gets the SDK's title carrier turned on.
  String get _url {
    final appId = webAppInstanceIdOf(widget.url);
    return appId != null && widget.appPlayback != null ? titleHostUrl(widget.url) : widget.url;
  }

  @override
  void initState() {
    super.initState();
    _handover = ScreenHandover.instance.waitFor();
    _controller = cef.WebviewManager().createWebView(
      loading: const Center(child: CircularProgressIndicator()),
    );
    _controller.setWebviewListener(cef.WebviewEventsListener(
      onLoadEnd: (_, url) => _onLoadEnd(url),
      onTitleChanged: _onTitle,
    ));
    _attachSdk();
    unawaited(_initialize());
  }

  void _attachSdk() {
    final appId = webAppInstanceIdOf(widget.url);
    final playback = widget.appPlayback;
    if (appId == null || playback == null) return;
    final host = AppSdkHost(
      instanceId: appId,
      evaluate: (js) {
        if (!mounted || !_controller.value) return;
        unawaited(_controller.evaluateJavascript(js).then((_) {}, onError: (_) {}));
      },
      playback: playback,
      size: () => _size == null ? null : (width: _size!.width, height: _size!.height),
      visible: () => true,
      stopThisItem: (delayMs, stopParent) => widget.onStopRequested?.call(delayMs, stopParent),
    );
    _sdk = host;
    _sdkLast = 0;
    AppSdkController.instance.register(host);
  }

  void _detachSdk() {
    final host = _sdk;
    if (host != null) AppSdkController.instance.unregister(host);
    _sdk = null;
  }

  /// The SDK in the page sets its title to the messages not acknowledged yet.
  void _onTitle(String title) {
    final host = _sdk;
    if (host == null) return;
    final messages = titleHostMessages(title);
    if (messages.isEmpty) return;
    for (final (id, message) in messages) {
      if (id <= _sdkLast) continue;
      _sdkLast = id;
      AppSdkController.instance.onPageMessage(host, message);
    }
    host.evaluate('window.__signagexSdk && window.__signagexSdk.ack && window.__signagexSdk.ack($_sdkLast)');
  }

  Future<void> _initialize() async {
    try {
      await _controller.initialize(_url);
      if (!mounted) return;
      print('[WEB_RECOVERY] browser ready');
      _timer = Timer.periodic(const Duration(seconds: 5), (_) {
        unawaited(_retryFailedPage());
      });
      _stall.reset(DateTime.now());
      _stallTimer = Timer.periodic(const Duration(seconds: 10), (_) {
        unawaited(_checkFrozen());
      });
      await _retryFailedPage();
    } catch (error) {
      print('[WEB_RECOVERY] browser initialization failed: $error');
    }
  }

  void _onLoadEnd(String url) {
    if (!mounted) return;
    // A (re)loaded page numbers its SDK messages from 1 again.
    _sdkLast = 0;
    if (url.startsWith('signagex-load-failed:')) {
      if (!_failed) {
        print('[WEB_RECOVERY] failed page detected');
        unawaited(LinuxConfiguration.instance.event?.call('Web page connection failed; automatic retry active', 'warning') ?? Future.value());
      }
      setState(() => _failed = true);
      _handoverDone();
      unawaited(_retryFailedPage());
    } else {
      _handoverDone(after: const Duration(milliseconds: 300));
      if (_failed) {
        print('[WEB_RECOVERY] page recovered');
        unawaited(LinuxConfiguration.instance.event?.call('Web page recovered', 'info') ?? Future.value());
      }
      if (_failed) setState(() => _failed = false);
      _retry.recovered();
      if (!_stall.recovering) _stall.reset(DateTime.now());
    }
  }

  Future<void> _checkFrozen() async {
    // A page that failed to load is the retry's job, not a freeze.
    if (!mounted || !_controller.value || _failed || _probing || _escalating) return;
    _probing = true;
    try {
      String? frames;
      var visible = true;
      try {
        final answer = await _controller.evaluateJavascript(_frameProbe)
            .timeout(const Duration(seconds: 5));
        if (answer is String && answer.contains('|')) {
          final parts = answer.split('|');
          frames = parts.first;
          visible = parts.last != 'hidden';
        }
      } catch (_) {
        // No answer in time: the page is hung.
      }
      if (!mounted) return;
      if (frames != null) _probeWorks = true;
      if (!_probeWorks) return;
      final wasRecovering = _stall.recovering;
      final prefs = await SharedPreferences.getInstance();
      final action = _stall.sample(
        now: DateTime.now(),
        frames: frames,
        visible: visible,
        lastRestart: _readTime(prefs, _restartKey),
        lastReboot: _readTime(prefs, _rebootKey),
      );
      if (wasRecovering && !_stall.recovering) {
        print('[WEB_RECOVERY] frozen page moving again');
        unawaited(_report('Screen content is moving again after an automatic reload', 'info'));
      }
      await _act(action, prefs);
    } finally {
      _probing = false;
    }
  }

  DateTime? _readTime(SharedPreferences prefs, String key) {
    final value = prefs.getInt(key);
    return value == null ? null : DateTime.fromMillisecondsSinceEpoch(value);
  }

  Future<void> _report(String message, String type, {String? incident}) async {
    try {
      await LinuxDiagnostics.instance.record(message, type, incident: incident);
    } catch (_) {}
  }

  Future<void> _act(WebStallAction action, SharedPreferences prefs) async {
    switch (action) {
      case WebStallAction.none:
        return;
      case WebStallAction.reload:
        print('[WEB_RECOVERY] page froze, reloading');
        unawaited(_report('Screen content froze; reloading the page automatically', 'warning',
            incident: 'web_stall'));
        try {
          await _controller.loadUrl(_url).timeout(const Duration(seconds: 4));
        } catch (error) {
          print('[WEB_RECOVERY] reload unavailable: $error');
        }
        return;
      case WebStallAction.restartPlayer:
      case WebStallAction.reboot:
        _escalating = true;
        final reboot = action == WebStallAction.reboot;
        print(reboot
            ? '[WEB_RECOVERY] still frozen after a restart, rebooting'
            : '[WEB_RECOVERY] still frozen after a reload, restarting the player');
        await prefs.setInt(reboot ? _rebootKey : _restartKey,
            DateTime.now().millisecondsSinceEpoch);
        await _report(
            reboot
                ? 'Screen content froze again after a restart; rebooting the screen'
                : 'Screen content froze again after a reload; restarting the player',
            'error',
            incident: 'web_stall');
        if (reboot) {
          final result = await Process.run('systemctl', ['--no-ask-password', 'reboot']);
          if (result.exitCode == 0) return;
          print('[WEB_RECOVERY] reboot refused: ${result.stderr}');
        }
        // The player service restarts on exit (Restart=always).
        exit(1);
    }
  }

  Future<void> _retryFailedPage() async {
    if (!mounted || !_controller.value || _checking || !_failed) return;
    final now = DateTime.now();
    if (!_retry.shouldRetry(now)) return;
    _retry.attempted(now);
    _checking = true;
    try {
      print('[WEB_RECOVERY] retrying failed page');
      await _controller.loadUrl(_url)
          .timeout(const Duration(seconds: 4));
    } catch (error) {
      print('[WEB_RECOVERY] retry unavailable: $error');
    } finally {
      _checking = false;
    }
  }

  @override
  void didUpdateWidget(covariant LinuxWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _detachSdk();
      _attachSdk();
      _failed = false;
      _retry.recovered();
      _stall.reset(DateTime.now());
      unawaited(_loadUpdatedUrl());
    }
  }

  Future<void> _loadUpdatedUrl() async {
    try {
      await _controller.ready;
      if (mounted) await _controller.loadUrl(_url);
    } catch (error) {
      print('[WEB_RECOVERY] updated page load failed: $error');
    }
  }

  @override
  void dispose() {
    _handoverDone();
    _detachSdk();
    _timer?.cancel();
    _stallTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (_, constraints) {
    final size = Size(constraints.maxWidth, constraints.maxHeight);
    if (size != _size && size.isFinite) {
      _size = size;
      _sdk?.sendState({'size': {'width': size.width.round(), 'height': size.height.round()}});
    }
    return ValueListenableBuilder<bool>(
    valueListenable: _controller,
    builder: (_, ready, __) => ColoredBox(
      color: Colors.black,
      child: Stack(fit: StackFit.expand, children: [
        ready ? _controller.webviewWidget : _controller.loadingWidget,
        if (_failed)
          const Align(
            alignment: Alignment.bottomRight,
            child: Padding(
              padding: EdgeInsets.all(8),
              child: Material(
                color: Colors.black87,
                child: Padding(
                  padding: EdgeInsets.all(8),
                  child: Text('Web content unavailable · retrying',
                    style: TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ),
            ),
          ),
      ]),
    ),
  );
  });
}
