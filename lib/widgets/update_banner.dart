// Small, unobtrusive "update available" notification -- the VS Code/Cursor
// style the CMS team asked for: check quietly in the background, surface a
// corner banner when something newer exists, let a human tap it to install.
// With Player Configuration -> "Automatically apply available app updates"
// on, it installs by itself (see _autoInstall); see UpdateCheckService for
// the actual check/download/install mechanics.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:digital_signage/services/update_check_service.dart';
import 'package:digital_signage/services/windows_configuration.dart';

class UpdateBanner extends StatefulWidget {
  const UpdateBanner({super.key});

  @override
  State<UpdateBanner> createState() => _UpdateBannerState();
}

enum _BannerPhase { hidden, available, downloading, installing, failed }

class _UpdateBannerState extends State<UpdateBanner> {
  final _service = UpdateCheckService();
  Timer? _pollTimer;
  UpdateInfo? _available;
  _BannerPhase _phase = _BannerPhase.hidden;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    if (!Platform.isWindows) return;
    // Give the app time to get through pairing/downloading its own content
    // before this competes for bandwidth with an update check.
    Timer(const Duration(seconds: 30), _check);
    _pollTimer = Timer.periodic(const Duration(hours: 6), (_) => _check());
    WindowsConfiguration.instance.addListener(_onConfiguration);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    WindowsConfiguration.instance.removeListener(_onConfiguration);
    super.dispose();
  }

  // "Automatically apply available app updates" switched on while an update
  // is already offered: install it now rather than at the next check.
  void _onConfiguration() => unawaited(_autoInstall());

  Future<void> _check() async {
    if (_phase == _BannerPhase.available) {
      await _autoInstall();
      return;
    }
    if (_phase != _BannerPhase.hidden) return; // already showing something
    final info = await _service.checkForUpdate();
    if (mounted && info != null) {
      setState(() {
        _available = info;
        _phase = _BannerPhase.available;
      });
      await _autoInstall();
    }
  }

  /// Player Configuration -> "Automatically apply available app updates":
  /// installs silently with nobody at the screen (the same verified,
  /// retry-bounded path as a tap). Held while the download policy
  /// (schedule, Wi-Fi/wired only, data saving) forbids downloads; the next
  /// check tries again.
  bool _autoInstalling = false;
  Future<void> _autoInstall() async {
    final config = WindowsConfiguration.instance;
    if (!mounted || _autoInstalling || !config.autoUpdate) return;
    if (_phase != _BannerPhase.available || _available == null) return;
    _autoInstalling = true;
    try {
      final blocked = await config.downloadBlockReason();
      if (blocked != null) {
        await config.event?.call('App update waits: $blocked', 'info');
        return;
      }
      await config.event
          ?.call('Installing app update ${_available!.version}', 'info');
      await _install();
    } finally {
      _autoInstalling = false;
    }
  }

  Future<void> _install() async {
    final info = _available;
    if (info == null || _phase != _BannerPhase.available) return;

    setState(() {
      _phase = _BannerPhase.downloading;
      _progress = 0;
    });

    final path = await _service.downloadInstaller(info.downloadUrl, (p) {
      if (mounted) setState(() => _progress = p);
    });

    if (path == null) {
      if (mounted) setState(() => _phase = _BannerPhase.failed);
      return;
    }

    if (mounted) setState(() => _phase = _BannerPhase.installing);
    final launched = await _service.runInstallerSilently(
      path,
      info.version,
      expectedSha256: info.sha256,
    );
    // On success the installer is about to close this process (setup.iss's
    // CloseApplications) and relaunch it (RestartApplications) -- nothing
    // left to do here. Only handle the failure case; there's no "installed"
    // state to show since the app won't be around to show it.
    if (!launched && mounted) {
      setState(() => _phase = _BannerPhase.failed);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows || _phase == _BannerPhase.hidden) {
      return const SizedBox.shrink();
    }

    final (icon, label, tappable) = switch (_phase) {
      _BannerPhase.available => (
          Icons.system_update,
          'Update available — tap to install',
          true,
        ),
      _BannerPhase.downloading => (
          Icons.downloading,
          'Downloading update… ${(_progress * 100).round()}%',
          false,
        ),
      _BannerPhase.installing => (
          Icons.settings,
          'Installing update…',
          false,
        ),
      _BannerPhase.failed => (
          Icons.error_outline,
          'Update failed — tap to retry',
          true,
        ),
      _BannerPhase.hidden => (Icons.system_update, '', false),
    };

    return Positioned(
      right: 16,
      bottom: 16,
      child: Material(
        color: Colors.transparent,
        child: GestureDetector(
          onTap: tappable
              ? () {
                  if (_phase == _BannerPhase.failed) {
                    setState(() => _phase = _BannerPhase.available);
                  }
                  _install();
                }
              : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xE6202020),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white24),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: Colors.white, size: 18),
                const SizedBox(width: 10),
                Text(
                  label,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
