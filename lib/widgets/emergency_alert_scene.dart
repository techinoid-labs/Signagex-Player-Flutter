import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/emergency_alert.dart';

/// The picture beside an emergency alert, drawn to the exact size of its
/// panel: never cropped, never stretched, no file to download.
class EmergencyAlertScene extends StatelessWidget {
  final AlertScene scene;
  const EmergencyAlertScene({super.key, required this.scene});

  @override
  Widget build(BuildContext context) =>
      CustomPaint(painter: AlertScenePainter(scene), child: const SizedBox.expand());
}

class AlertScenePainter extends CustomPainter {
  final AlertScene scene;
  AlertScenePainter(this.scene);

  @override
  bool shouldRepaint(AlertScenePainter old) => old.scene != scene;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    switch (scene) {
      case AlertScene.storm:
        _storm(canvas, size);
      case AlertScene.flood:
        _flood(canvas, size);
      case AlertScene.heat:
        _heat(canvas, size);
      case AlertScene.winter:
        _winter(canvas, size);
      case AlertScene.test:
        _test(canvas, size);
    }
    canvas.restore();
  }

  static Paint _fill(Color c) => Paint()..color = c;

  static void _vertical(Canvas canvas, Size size, List<Color> colors, [List<double>? stops]) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: colors, stops: stops)
            .createShader(Offset.zero & size),
    );
  }

  /// The scene's unit: the shorter side, so shapes keep their proportions in
  /// a wide strip or a tall panel.
  static double _u(Size s) => math.min(s.width, s.height);

  void _storm(Canvas canvas, Size s) {
    final w = s.width, h = s.height, u = _u(s);
    _vertical(canvas, s, const [Color(0xFF1F2937), Color(0xFF4B5563), Color(0xFF9CA3AF)], const [0, .6, 1]);
    canvas.drawOval(
      Rect.fromCenter(center: Offset(w / 2, h * 0.1), width: w * 1.4, height: h * 0.44),
      _fill(const Color(0xD9111827)),
    );
    final g = h * 0.86;
    final cx = w * 0.55;
    final top = h * 0.2;
    final half = u * 0.38;
    final funnel = Path()
      ..moveTo(cx - half, top)
      ..quadraticBezierTo(cx, top + u * 0.06, cx + half, top)
      ..lineTo(cx + u * 0.22, top + (g - top) * 0.24)
      ..quadraticBezierTo(cx + u * 0.02, top + (g - top) * 0.55, cx + u * 0.08, top + (g - top) * 0.85)
      ..quadraticBezierTo(cx + u * 0.09, top + (g - top) * 0.95, cx + u * 0.03, g)
      ..lineTo(cx - u * 0.02, g)
      ..quadraticBezierTo(cx, top + (g - top) * 0.85, cx - u * 0.08, top + (g - top) * 0.6)
      ..quadraticBezierTo(cx - u * 0.18, top + (g - top) * 0.33, cx - half, top)
      ..close();
    canvas.drawPath(
      funnel,
      Paint()
        ..shader = const LinearGradient(colors: [Color(0xFF374151), Color(0xFF6B7280), Color(0xFF374151)])
            .createShader(Rect.fromLTWH(cx - half, top, half * 2, g - top)),
    );
    canvas.drawRect(Rect.fromLTWH(0, g, w, h - g), _fill(const Color(0xFF3F6212)));
    // A house on the left, a tree on the right.
    final hx = w * 0.08;
    canvas.drawRect(Rect.fromLTWH(hx, g - u * 0.11, u * 0.22, u * 0.11), _fill(const Color(0xFFE5E7EB)));
    canvas.drawPath(
      Path()
        ..moveTo(hx - u * 0.02, g - u * 0.1)
        ..lineTo(hx + u * 0.11, g - u * 0.2)
        ..lineTo(hx + u * 0.24, g - u * 0.1)
        ..close(),
      _fill(const Color(0xFF991B1B)),
    );
    canvas.drawCircle(Offset(w * 0.87, g - u * 0.11), u * 0.06, _fill(const Color(0xFF14532D)));
  }

  void _flood(Canvas canvas, Size s) {
    final w = s.width, h = s.height, u = _u(s);
    canvas.drawRect(Offset.zero & s, _fill(const Color(0xFF64748B)));
    final r = h * 0.5;
    canvas.drawPath(
      Path()
        ..moveTo(0, r - h * 0.02)
        ..lineTo(w, r - h * 0.09)
        ..lineTo(w, r + h * 0.02)
        ..lineTo(0, r + h * 0.09)
        ..close(),
      _fill(const Color(0xFF334155)),
    );
    canvas.drawRect(Rect.fromLTWH(0, r + h * 0.06, w, h), _fill(const Color(0xFF78716C)));
    final wave = Paint()
      ..color = const Color(0xB3A8A29E)
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.5, u * 0.012);
    for (final y in [0.68, 0.84]) {
      final p = Path()..moveTo(0, h * y);
      for (double x = 0; x <= w; x += u * 0.3) {
        p.relativeQuadraticBezierTo(u * 0.075, -u * 0.03, u * 0.15, 0);
        p.relativeQuadraticBezierTo(u * 0.075, u * 0.03, u * 0.15, 0);
      }
      canvas.drawPath(p, wave);
    }
    // A bus caught in the water.
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(w * 0.18, r - h * 0.02, u * 0.42, u * 0.11), Radius.circular(u * 0.02)),
      _fill(const Color(0xFFC8102E)),
    );
    // A HIGH WATER sign on a post.
    final sx = w * 0.72;
    canvas.drawRect(Rect.fromLTWH(sx, h * 0.3, u * 0.025, h * 0.4), _fill(const Color(0xFF1F2937)));
    final sign = Rect.fromLTWH(sx - u * 0.15, h * 0.3 - u * 0.18, u * 0.32, u * 0.2);
    canvas.drawRRect(RRect.fromRectAndRadius(sign, Radius.circular(u * 0.015)), _fill(const Color(0xFFFACC15)));
    final tp = TextPainter(
      text: TextSpan(
        text: 'HIGH\nWATER',
        style: TextStyle(color: const Color(0xFF111827), fontSize: u * 0.065, fontWeight: FontWeight.w700, height: 1.1),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: sign.width);
    tp.paint(canvas, Offset(sign.center.dx - tp.width / 2, sign.center.dy - tp.height / 2));
  }

  void _heat(Canvas canvas, Size s) {
    final w = s.width, h = s.height, u = _u(s);
    _vertical(canvas, s, const [Color(0xFFF97316), Color(0xFFFDE68A)]);
    canvas.drawCircle(Offset(w * 0.74, h * 0.3), u * 0.17, _fill(const Color(0xFFFFF7ED)));
    final city = _fill(const Color(0x8C9A3412));
    canvas.drawRect(Rect.fromLTWH(w * 0.06, h * 0.48, u * 0.2, h * 0.52), city);
    canvas.drawRect(Rect.fromLTWH(w * 0.06 + u * 0.23, h * 0.34, u * 0.17, h * 0.66), city);
    canvas.drawRect(Rect.fromLTWH(w * 0.06 + u * 0.43, h * 0.56, u * 0.25, h * 0.44), city);
    canvas.drawRect(Rect.fromLTWH(0, h * 0.87, w, h * 0.13), _fill(const Color(0x9978350F)));
  }

  void _winter(Canvas canvas, Size s) {
    final w = s.width, h = s.height, u = _u(s);
    canvas.drawRect(Offset.zero & s, _fill(const Color(0xFFCBD5E1)));
    final g = h * 0.74;
    canvas.drawRect(Rect.fromLTWH(0, g, w, h - g), _fill(const Color(0xFFF8FAFC)));
    void mountain(double x, double peak) {
      final half = u * 0.22;
      canvas.drawPath(
        Path()
          ..moveTo(x - half, g)
          ..lineTo(x, g - peak)
          ..lineTo(x + half, g)
          ..close(),
        _fill(const Color(0xFF64748B)),
      );
      canvas.drawPath(
        Path()
          ..moveTo(x - half * 0.27, g - peak * 0.73)
          ..lineTo(x, g - peak)
          ..lineTo(x + half * 0.27, g - peak * 0.73)
          ..close(),
        _fill(const Color(0xFFF8FAFC)),
      );
    }

    mountain(w * 0.24, u * 0.36);
    mountain(w * 0.56, u * 0.42);
    final flake = _fill(Colors.white);
    final rnd = math.Random(7);
    for (var i = 0; i < 18; i++) {
      canvas.drawCircle(Offset(rnd.nextDouble() * w, rnd.nextDouble() * g * 0.9), u * (0.008 + rnd.nextDouble() * 0.008), flake);
    }
  }

  void _test(Canvas canvas, Size s) {
    final w = s.width, h = s.height, u = _u(s);
    canvas.drawRect(Offset.zero & s, _fill(const Color(0xFF1F2937)));
    final strip = u * 0.08;
    canvas.drawRect(Rect.fromLTWH(0, 0, w, strip), _fill(const Color(0xFFFACC15)));
    final dark = _fill(const Color(0xFF111827));
    for (double x = -strip; x < w + strip; x += strip * 1.5) {
      canvas.drawPath(
        Path()
          ..moveTo(x, 0)
          ..lineTo(x + strip * 0.75, 0)
          ..lineTo(x - strip * 0.1, strip)
          ..lineTo(x - strip * 0.85, strip)
          ..close(),
        dark,
      );
    }
    final c = w / 2, top = strip + (h - strip) * 0.2, bottom = h * 0.84;
    final half = (bottom - top) * 0.58;
    final stroke = Paint()
      ..color = const Color(0xFFFACC15)
      ..style = PaintingStyle.stroke
      ..strokeWidth = u * 0.04
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      Path()
        ..moveTo(c, top)
        ..lineTo(c + half, bottom)
        ..lineTo(c - half, bottom)
        ..close(),
      stroke,
    );
    final mark = bottom - top;
    canvas.drawLine(Offset(c, top + mark * 0.33), Offset(c, top + mark * 0.61), stroke);
    canvas.drawCircle(Offset(c, top + mark * 0.79), u * 0.022, _fill(const Color(0xFFFACC15)));
  }
}
