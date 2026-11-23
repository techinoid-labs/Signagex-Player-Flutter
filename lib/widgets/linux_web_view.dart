import 'dart:async';
import 'dart:io';
import '../services/linux_configuration.dart';
import '../services/linux_diagnostics.dart';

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
  const LinuxWebView({super.key, required this.url});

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
  @override
  void initState() {
    super.initState();
    _controller = cef.WebviewManager().createWebView(
      loading: const Center(child: CircularProgressIndicator()),
    );
    _controller.setWebviewListener(cef.WebviewEventsListener(
      onLoadEnd: (_, url) => _onLoadEnd(url),
    ));
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      await _controller.initialize(widget.url);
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
    if (url.startsWith('signagex-load-failed:')) {
      if (!_failed) {
        print('[WEB_RECOVERY] failed page detected');
        unawaited(LinuxConfiguration.instance.event?.call('Web page connection failed; automatic retry active', 'warning') ?? Future.value());
      }
      setState(() => _failed = true);
      unawaited(_retryFailedPage());
    } else {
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
          await _controller.loadUrl(widget.url).timeout(const Duration(seconds: 4));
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
      await _controller.loadUrl(widget.url)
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
      _failed = false;
      _retry.recovered();
      _stall.reset(DateTime.now());
      unawaited(_loadUpdatedUrl());
    }
  }

  Future<void> _loadUpdatedUrl() async {
    try {
      await _controller.ready;
      if (mounted) await _controller.loadUrl(widget.url);
    } catch (error) {
      print('[WEB_RECOVERY] updated page load failed: $error');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _stallTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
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
}
