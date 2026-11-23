import 'dart:async';

import '../services/capmetro_attribute_bridge.dart';
import '../services/linux_configuration.dart';
import '../services/linux_kiosk_campaign.dart';
import '../services/browser_recovery_diagnostics.dart';

import 'package:flutter/material.dart';
import 'package:webview_cef/webview_cef.dart' as cef;

import '../utils/web_page_retry.dart';
import '../utils/browser_recovery_policy.dart';

/// Linux native overrides report main-frame load failures through onLoadEnd.
/// Retry confirmed failures and probe renderer/paint responsiveness. Static
/// content is healthy when it answers; a timer never blindly reloads a page.
class LinuxWebView extends StatefulWidget {
  final String url;
  const LinuxWebView({super.key, required this.url});

  @override
  State<LinuxWebView> createState() => _LinuxWebViewState();
}

class _LinuxWebViewState extends State<LinuxWebView> {
  late cef.WebViewController _controller;
  final _retry = WebPageRetry();
  final _clock = Stopwatch()..start();
  late final BrowserRecoveryPolicy _browserHealth;
  final _browserLogs = BrowserRecoveryDiagnostics();
  int _generation = 0;
  bool _recovering = false;
  bool _stalled = false;
  bool _probeUnsupported = false;
  Timer? _timer;
  Timer? _attributeTimer;
  bool _pushingAttributes = false;
  bool _checking = false;
  bool _failed = false;
  @override
  void initState() {
    super.initState();
    _browserHealth = BrowserRecoveryPolicy(
      DateTime.now().microsecondsSinceEpoch.toRadixString(16),
    );
    _createController();
    unawaited(_initialize(_controller, _generation));
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_retryFailedPage());
      unawaited(_checkBrowser());
    });
    _attributeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_pushAttributes()),
    );
  }

  void _createController() {
    final generation = ++_generation;
    _controller = cef.WebviewManager().createWebView(
      loading: const Center(child: CircularProgressIndicator()),
    );
    _controller.setWebviewListener(
      cef.WebviewEventsListener(
        onLoadEnd: (_, url) {
          if (generation == _generation) _onLoadEnd(url);
        },
        onConsoleMessage: (_, message, __, ___) {
          if (generation == _generation) _onBrowserMessage(message);
        },
      ),
    );
  }

  Future<void> _pushAttributes() async {
    if (!mounted || !_controller.value || _pushingAttributes) return;
    final script = CapmetroAttributeBridge.visibleScript(widget.url);
    if (script.isEmpty) return;
    _pushingAttributes = true;
    try {
      await _controller
          .executeJavaScript(script)
          .timeout(const Duration(seconds: 4));
    } catch (_) {
    } finally {
      _pushingAttributes = false;
    }
  }

  Future<void> _initialize(
      cef.WebViewController controller, int generation) async {
    try {
      await controller
          .initialize(widget.url)
          .timeout(const Duration(seconds: 30));
      if (!mounted || generation != _generation) return;
      _browserHealth.loaded(_clock.elapsedMilliseconds);
      _reportBrowser('Web browser ready', 'info', event: 'browser_ready');
      await _retryFailedPage();
    } catch (error) {
      if (mounted && generation == _generation) {
        _reportBrowser('Web browser initialization failed', 'error',
            event: 'initialization_failed');
      }
    }
  }

  bool get _canProbe =>
      mounted &&
      !_probeUnsupported &&
      !_failed &&
      !_recovering &&
      !_checking &&
      _controller.value &&
      TickerMode.of(context) &&
      LinuxConfiguration.instance.working &&
      !KioskCampaignService.instance.showing &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  void _onBrowserMessage(String message) {
    if (!mounted) return;
    const prefix = 'signagex-browser-painted:';
    const scriptPrefix = 'signagex-browser-script:';
    if (message.startsWith(scriptPrefix)) {
      _browserHealth.scriptResponded(
          message.substring(scriptPrefix.length), _clock.elapsedMilliseconds);
    } else if (message.startsWith(prefix) &&
        _browserHealth.acknowledge(
            message.substring(prefix.length), _clock.elapsedMilliseconds)) {
      if (_stalled) {
        setState(() => _stalled = false);
        _reportBrowser('Web playback responding after browser recovery', 'info',
            event: 'browser_responding', recovered: true);
      }
    } else if (message.startsWith('signagex-browser-probe:')) {
      // An old native plugin forwards rather than consumes the probe. Fail
      // open: never reload every static page when the paint hook is absent.
      _probeUnsupported = true;
      _reportBrowser(
          'Native paint probe unavailable; browser watchdog disabled',
          'warning',
          event: 'probe_unavailable');
    }
  }

  Future<void> _checkBrowser() async {
    if (!mounted) return;
    final now = _clock.elapsedMilliseconds;
    final enabled = _canProbe;
    final check = _browserHealth.tick(
      now,
      enabled: enabled,
    );
    unawaited(_browserLogs.sample(
      url: widget.url,
      browserGeneration: _generation,
      now: now,
      health: _browserHealth.diagnostics(now),
      monitoring: enabled,
    ));
    if (check == null) return;
    if (check.action != BrowserRecoveryAction.probe) {
      await _recoverBrowser(check.action);
      return;
    }
    // executeJavaScript's completion only means CEF accepted the command.
    // A nonce comes back only after JS/rAF ran and native OnPaint delivered
    // a fresh view frame. No evaluateJavascript callbacks accumulate on a
    // hung renderer, and an unchanged static page is explicitly repainted.
    try {
      await _controller
          .executeJavaScript(
            "requestAnimationFrame(function(){console.debug('signagex-browser-probe:${check.token}');});",
          )
          .timeout(const Duration(seconds: 4));
    } catch (_) {
      // A missed native acknowledgement is counted by the monotonic policy.
    }
  }

  void _reportBrowser(String message, String level,
      {required String event, bool stalled = false, bool recovered = false}) {
    final now = _clock.elapsedMilliseconds;
    unawaited(_browserLogs.report(
      event: event,
      message: message,
      level: level,
      url: widget.url,
      browserGeneration: _generation,
      now: now,
      health: _browserHealth.diagnostics(now),
      stalled: stalled,
      recovered: recovered,
    ));
  }

  Future<void> _recoverBrowser(BrowserRecoveryAction action) async {
    if (!_canProbe) return;
    _recovering = true;
    setState(() => _stalled = true);
    _reportBrowser(
        action == BrowserRecoveryAction.reload
            ? 'Web playback unresponsive; reloading affected page'
            : 'Web playback still unresponsive; recreating affected browser',
        'warning',
        event: action == BrowserRecoveryAction.reload
            ? 'reload_requested'
            : 'recreate_requested',
        stalled: true);
    try {
      if (action == BrowserRecoveryAction.reload) {
        await _controller
            .loadUrl(widget.url)
            .timeout(const Duration(seconds: 4));
      } else {
        final previous = _controller;
        _createController();
        setState(() {});
        unawaited(previous
            .dispose()
            .timeout(const Duration(seconds: 4))
            .catchError((_) {}));
        await _initialize(_controller, _generation);
      }
    } catch (_) {
      // Continue bounded escalation; neither the OS nor the whole app restarts.
      if (mounted) {
        _reportBrowser('Web browser recovery command failed', 'warning',
            event: 'recovery_command_failed');
      }
    } finally {
      _recovering = false;
    }
  }

  void _onLoadEnd(String url) {
    if (!mounted) return;
    if (url.startsWith('signagex-load-failed:')) {
      if (!_failed) {
        print('[WEB_RECOVERY] failed page detected');
        unawaited(
          LinuxConfiguration.instance.event?.call(
                'Web page connection failed; automatic retry active',
                'warning',
              ) ??
              Future.value(),
        );
      }
      setState(() => _failed = true);
      unawaited(_retryFailedPage());
    } else {
      if (_failed) {
        print('[WEB_RECOVERY] page recovered');
        unawaited(
          LinuxConfiguration.instance.event?.call(
                'Web page recovered',
                'info',
              ) ??
              Future.value(),
        );
      }
      if (_failed) setState(() => _failed = false);
      _retry.recovered();
      _browserHealth.loaded(_clock.elapsedMilliseconds);
    }
  }

  Future<void> _retryFailedPage() async {
    if (!mounted ||
        !_controller.value ||
        _checking ||
        _recovering ||
        !_failed) {
      return;
    }
    final now = DateTime.now();
    if (!_retry.shouldRetry(now)) return;
    _retry.attempted(now);
    _checking = true;
    try {
      print('[WEB_RECOVERY] retrying failed page');
      await _controller.loadUrl(widget.url).timeout(const Duration(seconds: 4));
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
      _browserHealth.loaded(_clock.elapsedMilliseconds);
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
    _attributeTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: _controller,
        builder: (_, ready, __) => ColoredBox(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ready ? _controller.webviewWidget : _controller.loadingWidget,
              if (_failed || _stalled)
                Align(
                  alignment: Alignment.bottomRight,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Material(
                      color: Colors.black87,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(
                          _stalled
                              ? 'Web playback stalled · recovering'
                              : 'Web content unavailable · retrying',
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
}
