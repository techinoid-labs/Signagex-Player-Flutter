import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Keeps the last picture on screen while new content gets ready (Linux).
///
/// A publish applied in place swaps the content at once. A web page (a Photo
/// Wall, any web app) shows nothing until its browser has loaded and drawn, so
/// the screen went black for one to two seconds at every takeover and
/// handback. Before the swap the screen is captured and drawn over the new
/// content; it fades out when every web page started meanwhile has loaded (or
/// after [settle] when there is none), and never stays longer than [maxHold].
class ScreenHandover extends ChangeNotifier {
  ScreenHandover({
    this.maxHold = const Duration(seconds: 6),
    this.settle = const Duration(milliseconds: 500),
    this.fade = const Duration(milliseconds: 250),
  });

  static final ScreenHandover instance = ScreenHandover();

  /// The longest the old picture stays, whatever the new content does.
  final Duration maxHold;

  /// The new content gets this long to start its web pages before the old
  /// picture may go.
  final Duration settle;

  /// How long the old picture takes to fade out.
  final Duration fade;

  /// Takes the picture of the screen as it is now (set by the app).
  Future<ui.Image?> Function()? capture;

  /// The picture being held, or null.
  ui.Image? get image => _image;

  /// The held picture is fading out.
  bool get fading => _fading;

  ui.Image? _image;
  bool _fading = false;
  int _generation = 0;
  int _pending = 0;
  bool _settled = false;
  Timer? _maxTimer;
  Timer? _settleTimer;
  Timer? _fadeTimer;

  /// Captures the screen and holds it. Call just before the content changes.
  Future<void> hold() async {
    final take = capture;
    if (take == null) return;
    ui.Image? shot;
    try {
      shot = await take().timeout(const Duration(milliseconds: 700));
    } catch (_) {
      shot = null;
    }
    if (shot == null) return;
    _fadeTimer?.cancel();
    _disposeLater(_image);
    _image = shot;
    _fading = false;
    _generation++;
    _pending = 0;
    _settled = false;
    _maxTimer?.cancel();
    _maxTimer = Timer(maxHold, release);
    _settleTimer?.cancel();
    _settleTimer = Timer(settle, () {
      _settled = true;
      _releaseWhenReady();
    });
    notifyListeners();
  }

  /// A web page starting while a picture is held: the picture waits for it.
  /// Returns a token for [done], or null when nothing is held.
  int? waitFor() {
    if (_image == null || _fading) return null;
    _pending++;
    return _generation;
  }

  /// The page behind [token] has loaded (or failed, or gone).
  void done(int? token) {
    if (token == null || token != _generation) return;
    if (_pending > 0) _pending--;
    _releaseWhenReady();
  }

  void _releaseWhenReady() {
    if (_settled && _pending == 0) release();
  }

  /// Fades the held picture out now (also on a real download: its progress
  /// screen is meant to be seen).
  void release() {
    if (_image == null || _fading) return;
    _maxTimer?.cancel();
    _settleTimer?.cancel();
    _fading = true;
    notifyListeners();
    _fadeTimer = Timer(fade, () {
      final gone = _image;
      _image = null;
      _fading = false;
      notifyListeners();
      _disposeLater(gone);
    });
  }

  /// Frees a picture after the frame that stops drawing it.
  void _disposeLater(ui.Image? image) {
    if (image == null) return;
    SchedulerBinding.instance.addPostFrameCallback((_) => image.dispose());
    SchedulerBinding.instance.scheduleFrame();
  }

  @visibleForTesting
  int get pending => _pending;
}

/// Draws the held picture over [child] (see [ScreenHandover]).
class ScreenHandoverSurface extends StatelessWidget {
  const ScreenHandoverSurface({super.key, required this.child, this.handover});

  final Widget child;
  final ScreenHandover? handover;

  @override
  Widget build(BuildContext context) {
    final h = handover ?? ScreenHandover.instance;
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        ListenableBuilder(
          listenable: h,
          builder: (context, _) {
            final image = h.image;
            if (image == null) return const SizedBox.shrink();
            return IgnorePointer(
              child: AnimatedOpacity(
                opacity: h.fading ? 0 : 1,
                duration: h.fade,
                child: RawImage(image: image, fit: BoxFit.fill),
              ),
            );
          },
        ),
      ],
    );
  }
}
