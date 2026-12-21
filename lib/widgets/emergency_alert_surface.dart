import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/emergency_alert.dart';
import '../services/player_attributes.dart';
import 'emergency_alert_scene.dart';

/// Bundled with the player (pubspec fonts), so alerts read the same offline.
const alertFontFamily = 'AtkinsonHyperlegible';

/// Shows an emergency alert over everything on the screen (content, kiosks,
/// triggers) within moments of the Emergency alerts plugin setting
/// alert_active, and takes it away when the alert ends. The content keeps
/// running underneath, so it carries on exactly where it was.
class EmergencyAlertSurface extends StatefulWidget {
  final Widget child;

  /// Called when an alert starts (true) or ends (false): the player mutes
  /// content audio while an alert shows.
  final void Function(bool showing)? onShowingChanged;
  final PlayerAttributes? attributes;
  final DateTime Function()? clock;

  const EmergencyAlertSurface({
    super.key,
    required this.child,
    this.onShowingChanged,
    this.attributes,
    this.clock,
  });

  @override
  State<EmergencyAlertSurface> createState() => _EmergencyAlertSurfaceState();
}

class _EmergencyAlertSurfaceState extends State<EmergencyAlertSurface> {
  EmergencyAlert? _alert;
  Timer? _timer;

  PlayerAttributes get _attributes => widget.attributes ?? PlayerAttributes.instance;
  DateTime _now() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _attributes.listeners.add(_check);
    // Also on a timer: an alert past its end time goes even with no new values.
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _check());
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    _attributes.listeners.remove(_check);
    _timer?.cancel();
    if (_alert != null) widget.onShowingChanged?.call(false);
    super.dispose();
  }

  void _check() {
    if (!mounted) return;
    final next = EmergencyAlert.fromAttributes(_attributes.plainValues(), _now());
    final was = _alert;
    if (next == null && was == null) return;
    if (next != null && next.same(was)) return;
    setState(() => _alert = next);
    if ((next != null) != (was != null)) widget.onShowingChanged?.call(next != null);
  }

  @override
  Widget build(BuildContext context) {
    final alert = _alert;
    return Stack(
      fit: StackFit.expand,
      textDirection: TextDirection.ltr,
      children: [
        widget.child,
        if (alert != null)
          Positioned.fill(
            // Touches stop here: nothing underneath can be pressed by accident.
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: EmergencyAlertView(alert: alert, now: _now()),
            ),
          ),
      ],
    );
  }
}

/// One alert, full screen. Landscape: text, picture panel on the right.
/// Portrait: text, then the picture across the width. The instruction is the
/// largest text and is sized to fill the space; alerts with no picture give
/// the text the whole width.
class EmergencyAlertView extends StatelessWidget {
  final EmergencyAlert alert;
  final DateTime now;
  const EmergencyAlertView({super.key, required this.alert, required this.now});

  static const _ink = Color(0xFF111827);
  static const _muted = Color(0xFF4B5563);
  static const _label = Color(0xFF6B7280);
  static const _strip = Color(0xFFF3F4F6);

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery.withNoTextScaling(
        child: DefaultTextStyle(
          style: const TextStyle(fontFamily: alertFontFamily, color: _ink, decoration: TextDecoration.none),
          child: ColoredBox(
            color: Colors.white,
            child: LayoutBuilder(builder: (context, box) {
              if (!box.hasBoundedWidth || !box.hasBoundedHeight || box.maxWidth <= 0 || box.maxHeight <= 0) {
                return const SizedBox.shrink();
              }
              return box.maxWidth >= box.maxHeight
                  ? _landscape(box.maxWidth, box.maxHeight)
                  : _portrait(box.maxWidth, box.maxHeight);
            }),
          ),
        ),
      ),
    );
  }

  IconData get _icon {
    switch (alert.scene) {
      case AlertScene.storm:
        return Icons.tornado;
      case AlertScene.flood:
        return Icons.flood;
      case AlertScene.heat:
        return Icons.thermostat;
      case AlertScene.winter:
        return Icons.ac_unit;
      default:
        return Icons.warning_amber_rounded;
    }
  }

  /// Design sizes are for 840 x 472 (landscape) and 266 x 472 (portrait).
  Widget _landscape(double w, double h) {
    final s = math.min(w / 840, h / 472);
    final scene = alert.scene;
    return Column(children: [
      _band(s, height: 70, pad: 28, icon: 30, title: 30, badge: true),
      Expanded(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 28 * s, vertical: 22 * s),
              child: _Words(alert: alert, s: s, label: 13, maxSize: scene == null ? 56 : 46, minSize: 18, details: 17),
            ),
          ),
          if (scene != null) SizedBox(width: w * 300 / 840, child: EmergencyAlertScene(scene: scene)),
        ]),
      ),
      _footer(s, height: 64, pad: 28, label: 12, value: 17, three: true),
    ]);
  }

  Widget _portrait(double w, double h) {
    final s = math.min(w / 266, h / 472);
    final scene = alert.scene;
    return Column(children: [
      _band(s, height: 50, pad: 16, icon: 22, title: 18, badge: false),
      Expanded(
        child: Padding(
          padding: EdgeInsets.all(16 * s),
          child: _Words(alert: alert, s: s, label: 11, maxSize: scene == null ? 34 : 28, minSize: 12, details: 12.5),
        ),
      ),
      if (scene != null) SizedBox(width: w, height: w * 150 / 266, child: EmergencyAlertScene(scene: scene)),
      _footer(s, height: 50, pad: 16, label: 11, value: 14, three: false),
    ]);
  }

  Widget _band(double s, {required double height, required double pad, required double icon, required double title, required bool badge}) {
    return Container(
      height: height * s,
      color: alert.color,
      padding: EdgeInsets.symmetric(horizontal: pad * s),
      child: Row(children: [
        Icon(_icon, color: Colors.white, size: icon * s),
        SizedBox(width: 12 * s),
        Expanded(
          child: Text(
            alert.event,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: Colors.white, fontSize: title * s, fontWeight: FontWeight.w700),
          ),
        ),
        if (badge || alert.test)
          Container(
            margin: EdgeInsets.only(left: 12 * s),
            padding: EdgeInsets.symmetric(horizontal: 12 * s, vertical: 5 * s),
            decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(999)),
            child: Text(
              alert.badge,
              style: TextStyle(color: Colors.white, fontSize: (badge ? 13 : 10) * s, fontWeight: FontWeight.w700, letterSpacing: 0.8 * s),
            ),
          ),
      ]),
    );
  }

  Widget _footer(double s, {required double height, required double pad, required double label, required double value, required bool three}) {
    Widget cell(String name, String text, {int flex = 1}) => Expanded(
          flex: flex,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: pad * s),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name, style: TextStyle(fontSize: label * s, color: _label)),
              SizedBox(height: 2 * s),
              Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: value * s, fontWeight: FontWeight.w700, color: _ink)),
            ]),
          ),
        );
    final until = alert.test && alert.ends != null
        ? 'in ${math.max(1, alert.ends!.difference(now).inMinutes)} min'
        : alert.untilText(now);
    return Container(
      height: height * s,
      color: _strip,
      child: Row(children: [
        cell('Area', alert.area.isEmpty ? 'This area' : alert.area, flex: three ? 10 : 12),
        cell(alert.test ? 'Ends by itself' : 'Until', until, flex: 10),
        if (three) cell('From', alert.sourceText, flex: 13),
      ]),
    );
  }
}

/// "What to do", the instruction (as large as fits) and what happened.
class _Words extends StatelessWidget {
  final EmergencyAlert alert;
  final double s, label, maxSize, minSize, details;
  const _Words({required this.alert, required this.s, required this.label, required this.maxSize, required this.minSize, required this.details});

  @override
  Widget build(BuildContext context) {
    final instruction = alert.instruction.isEmpty ? 'Follow directions from local officials.' : alert.instruction;
    return LayoutBuilder(builder: (context, box) {
      final labelStyle = TextStyle(fontSize: label * s, fontWeight: FontWeight.w700, letterSpacing: 1.2 * s, color: alert.accent);
      final detailStyle = TextStyle(fontSize: details * s, height: 1.45, color: EmergencyAlertView._muted);
      final size = fitInstructionSize(
        instruction: instruction,
        details: alert.details,
        width: box.maxWidth,
        height: box.maxHeight,
        labelHeight: label * s * 1.4 + 8 * s,
        detailStyle: detailStyle,
        gap: 12 * s,
        maxSize: maxSize * s,
        minSize: minSize * s,
      );
      return Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('WHAT TO DO', style: labelStyle),
        SizedBox(height: 8 * s),
        Flexible(
          child: Text(
            instruction,
            overflow: TextOverflow.ellipsis,
            maxLines: 12,
            style: instructionStyle(size),
          ),
        ),
        if (alert.details.isNotEmpty) ...[
          SizedBox(height: 12 * s),
          Flexible(child: Text(alert.details, style: detailStyle, overflow: TextOverflow.ellipsis, maxLines: 6)),
        ],
      ]);
    });
  }
}

TextStyle instructionStyle(double size) =>
    TextStyle(fontFamily: alertFontFamily, fontSize: size, height: 1.18, fontWeight: FontWeight.w600, color: EmergencyAlertView._ink);

/// The largest instruction size (between [minSize] and [maxSize]) at which the
/// instruction and up to 3 lines of details fit in [width] x [height].
double fitInstructionSize({
  required String instruction,
  required String details,
  required double width,
  required double height,
  required double labelHeight,
  required TextStyle detailStyle,
  required double gap,
  required double maxSize,
  required double minSize,
}) {
  if (width <= 0 || height <= 0) return minSize;
  var detailHeight = 0.0;
  if (details.isNotEmpty) {
    final painter = TextPainter(
      text: TextSpan(text: details, style: detailStyle),
      textDirection: TextDirection.ltr,
      maxLines: 3,
    )..layout(maxWidth: width);
    detailHeight = painter.height + gap;
  }
  final room = height - labelHeight - detailHeight;
  double lo = minSize, hi = math.max(minSize, maxSize);
  bool fits(double size) {
    final painter = TextPainter(
      text: TextSpan(text: instruction, style: instructionStyle(size)),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: width);
    return painter.height <= room;
  }

  if (fits(hi)) return hi;
  for (var i = 0; i < 10; i++) {
    final mid = (lo + hi) / 2;
    if (fits(mid)) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return lo;
}
