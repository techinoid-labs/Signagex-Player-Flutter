import 'package:media_kit/media_kit.dart';

import 'globle_variable.dart';

/// How long an item without a duration stays on screen. The backend contract
/// (and the Android reference player) use 10 s; Windows used 15 s.
const int kDefaultItemSeconds = 10;

/// Playlist items paused in the CMS editor are skipped. When every item is
/// paused the list is kept as it is (the backend then sends the playlist
/// itself paused, and paused campaigns are already skipped), so a zone is
/// never left empty.
List<T> withoutPausedItems<T>(List<T> items, bool? Function(T item) paused) {
  final playable = items.where((item) => paused(item) != true).toList();
  return playable.isEmpty ? items : playable;
}

/// libmpv decoder for the next video: software ("no") under Player
/// Configuration -> "Safe mode for video playback", else media_kit's default
/// ("auto"). Only touched once safe mode has been used, so players never
/// configured keep exactly the decoder setup they had.
final Expando<bool> _softwareDecoding = Expando<bool>('softwareDecoding');

String? decoderFor({required bool safeMode, required bool wasSoftware}) {
  if (safeMode) return wasSoftware ? null : 'no';
  return wasSoftware ? 'auto' : null;
}

Future<void> applyConfiguredDecoder(Player player) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  final wasSoftware = _softwareDecoding[player] == true;
  final hwdec =
      decoderFor(safeMode: safeVideoMode.value, wasSoftware: wasSoftware);
  if (hwdec == null) return;
  try {
    await platform.setProperty('hwdec', hwdec);
    _softwareDecoding[player] = hwdec == 'no';
  } catch (_) {
    // A player without the property keeps its decoder; video still plays.
  }
}
