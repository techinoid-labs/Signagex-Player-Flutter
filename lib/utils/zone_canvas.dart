import 'dart:ui' show Size;

import '../models/compaign_model.dart';
import 'globle_variable.dart';

/// The coordinate space a campaign's zones are drawn in, which the player
/// scales to the screen (or, for a nested campaign, to the zone it sits in).
///
/// The backend sends two sizes with a campaign:
/// - `canvas`: the layout's real canvas, the space its zones are stored in.
///   A portrait 1080 layout is 1080x1920.
/// - `resolution`: the older value. For preset layouts it is always the
///   landscape preset (1920x1080), whatever the orientation.
///
/// Scaling from `resolution` alone put a portrait layout's 1080x1920 zones on
/// a 1920x1080 space: they sat squeezed to one side with their lower half off
/// the screen. Nested campaigns had no size at all, so the furthest zone edge
/// stood in for it, which shifts any layout whose zones do not reach its edges.
///
/// Same rules as the Android player (ZoneCanvas.kt):
/// 1. `canvas`, when every zone fits inside it (what the CMS preview uses).
/// 2. The [fallback] (the campaign's `resolution`, or a linked composition's
///    size), when every zone fits inside it.
/// 3. Otherwise the first usable size grown to the furthest zone edge, so
///    nothing is cut off; with no usable size, the furthest zone edge.
/// Returns null only when there is no size and no zone to measure.
class ZoneCanvas {
  ZoneCanvas._();

  /// Editors round zone edges; a zone this far past the edge still fits.
  static const double _edgeToleranceRatio = 0.01;
  static const int _edgeTolerancePx = 2;

  static Resolution? resolve({
    Resolution? canvas,
    Resolution? fallback,
    List<CampaignZone>? zones,
  }) {
    var right = 0;
    var bottom = 0;
    for (final zone in zones ?? const <CampaignZone>[]) {
      final r = (zone.x ?? 0) + (zone.width ?? 0);
      final b = (zone.y ?? 0) + (zone.height ?? 0);
      if (r > right) right = r;
      if (b > bottom) bottom = b;
    }

    final usableCanvas = _usable(canvas);
    final usableFallback = _usable(fallback);

    if (usableCanvas != null && _fits(usableCanvas, right, bottom)) {
      return usableCanvas;
    }
    if (usableFallback != null && _fits(usableFallback, right, bottom)) {
      return usableFallback;
    }
    final base = usableCanvas ?? usableFallback;
    if (base != null) {
      return Resolution(
        width: base.width! > right ? base.width : right,
        height: base.height! > bottom ? base.height : bottom,
      );
    }
    if (right > 0 && bottom > 0) {
      return Resolution(width: right, height: bottom);
    }
    return null;
  }

  static Resolution? _usable(Resolution? size) {
    if (size == null) return null;
    final w = size.width;
    final h = size.height;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return size;
  }

  static bool _fits(Resolution size, int right, int bottom) =>
      right <= size.width! + _tolerance(size.width!) &&
      bottom <= size.height! + _tolerance(size.height!);

  static int _tolerance(int edge) {
    final byRatio = (edge * _edgeToleranceRatio).floor();
    return byRatio > _edgeTolerancePx ? byRatio : _edgeTolerancePx;
  }
}

/// The size the player's content is laid out in: the window, with width and
/// height swapped while the CMS screen rotation is 90 or 270 degrees.
///
/// main.dart turns the whole player with a RotatedBox. MediaQuery still
/// reports the unrotated window, so anything that maps positions with it (the
/// touch hit-test) has to swap the sides itself. Layout code should prefer the
/// real constraints (LayoutBuilder), which already are the rotated size.
Size playbackAreaSize(Size window, [int? degrees]) {
  final d = (((degrees ?? screenRotationDegrees.value) % 360) + 360) % 360;
  return (d == 90 || d == 270) ? Size(window.height, window.width) : window;
}
