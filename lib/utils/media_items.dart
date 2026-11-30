import 'dart:convert';

import '../models/compaign_model.dart';

/// Whether two zone item lists hold the same items.
///
/// Compared by content, not by list identity: nested zones get a freshly
/// built list on every rebuild of their parent, so the identity check
/// restarted every nested campaign's zones from their first item whenever the
/// screen rebuilt (every few seconds, on any status update). A real change (a
/// republish with other items or settings) still differs and restarts.
bool sameMediaItems(List<MediaItem> a, List<MediaItem> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (identical(a[i], b[i])) continue;
    if (jsonEncode(a[i].toJson()) != jsonEncode(b[i].toJson())) return false;
  }
  return true;
}
