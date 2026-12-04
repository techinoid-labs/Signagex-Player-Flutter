import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../services/windows_configuration.dart';
import '../utils/configuration_policy.dart';

/// Outside the working schedule (Player Configuration -> Schedule), the
/// playback screens are replaced by the off-hours screen. Replaced, not
/// hidden: videos, web pages and their audio stop, and nothing counts as a
/// play while the screen is closed. Pairing, stopped and download screens
/// are not affected.
class ConfiguredScheduleGate extends StatelessWidget {
  const ConfiguredScheduleGate(
      {super.key, required this.applySchedule, required this.child});

  final bool applySchedule;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return child;
    final config = WindowsConfiguration.instance;
    return AnimatedBuilder(
      animation: config,
      child: child,
      builder: (context, child) =>
          applySchedule && !config.working ? const OffHoursView() : child!,
    );
  }
}

/// What shows outside working hours: a message with the logo and the next
/// opening time, a picture or video, or black (also under "display off",
/// for displays that ignore the power-off request).
///
/// It listens to the configuration itself. The gate above builds it as a
/// `const` widget, which Flutter never rebuilds on its own, so without this
/// the closed screen kept what it first showed: black while off-hours
/// content was still downloading, and the old mode or message after a new
/// save made while the screen was already closed.
class OffHoursView extends StatelessWidget {
  const OffHoursView({super.key, this.config});

  /// Tests pass their own; the app uses [WindowsConfiguration.instance].
  final WindowsConfiguration? config;

  @override
  Widget build(BuildContext context) {
    final config = this.config ?? WindowsConfiguration.instance;
    return AnimatedBuilder(
      animation: config,
      builder: (context, _) => _closedScreen(config),
    );
  }

  Widget _closedScreen(WindowsConfiguration config) {
    final hours = config.hours;
    switch (hours.mode) {
      case 'message':
        final opens = hours.opensAt;
        return ColoredBox(
          color: Colors.black,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(48),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const ConfiguredPlayerLogo(
                    fallback: SizedBox.shrink(), width: 320, height: 96),
                const SizedBox(height: 32),
                Text(hours.message ?? '',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 40,
                        fontWeight: FontWeight.w600,
                        decoration: TextDecoration.none)),
                if (opens != null) ...[
                  const SizedBox(height: 16),
                  Text(opensAtText(opens, DateTime.now()),
                      style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 24,
                          decoration: TextDecoration.none)),
                ],
              ]),
            ),
          ),
        );
      case 'content':
        final path = config.offHoursMediaPath;
        if (path == null) return const ColoredBox(color: Colors.black);
        return ColoredBox(
          color: Colors.black,
          child: config.offHoursVideo
              ? _OffHoursVideo(key: ValueKey(path), path: path)
              : Image.file(File(path),
                  key: ValueKey(path),
                  fit: BoxFit.contain,
                  width: double.infinity,
                  height: double.infinity,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink()),
        );
      default:
        return const ColoredBox(color: Colors.black);
    }
  }
}

class _OffHoursVideo extends StatefulWidget {
  const _OffHoursVideo({super.key, required this.path});
  final String path;

  @override
  State<_OffHoursVideo> createState() => _OffHoursVideoState();
}

class _OffHoursVideoState extends State<_OffHoursVideo> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);

  @override
  void initState() {
    super.initState();
    () async {
      try {
        await _player.setPlaylistMode(PlaylistMode.single);
        await _player.open(Media(widget.path));
      } catch (_) {
        // Black is the fallback; the closed screen never shows an error.
      }
    }();
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Video(
        controller: _controller,
        controls: NoVideoControls,
        fill: Colors.black,
      );
}

/// The CMS logo (Configuration -> Customization) where the player shows the
/// SignageX logo: start-up, pairing, no-content, stopped and closed screens.
class ConfiguredPlayerLogo extends StatelessWidget {
  const ConfiguredPlayerLogo(
      {super.key, required this.fallback, this.width = 200, this.height = 200});

  final Widget fallback;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return fallback;
    final config = WindowsConfiguration.instance;
    return AnimatedBuilder(
      animation: config,
      builder: (context, _) {
        final path = config.logoPath;
        if (path == null) return fallback;
        return Image.file(File(path),
            key: ValueKey('logo_${config.logoVersion}'),
            width: width,
            height: height,
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => fallback);
      },
    );
  }
}

/// Software brightness for displays with no backlight control (HDMI/DP):
/// darkens the whole player picture. 0% keeps a tenth of the light so the
/// screen never looks switched off.
class SoftwareDimmer extends StatelessWidget {
  const SoftwareDimmer({super.key});

  static double opacityFor(int? percent) {
    if (percent == null || percent >= 100) return 0;
    return ((100 - percent.clamp(0, 100)) / 100) * 0.9;
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return const SizedBox.shrink();
    final config = WindowsConfiguration.instance;
    return AnimatedBuilder(
      animation: config,
      builder: (context, _) {
        final opacity = opacityFor(config.softwareBrightness);
        if (opacity == 0) return const SizedBox.shrink();
        return IgnorePointer(
          child: ColoredBox(color: Colors.black.withValues(alpha: opacity)),
        );
      },
    );
  }
}
