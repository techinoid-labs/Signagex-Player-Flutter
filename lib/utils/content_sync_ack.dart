/// The `content_synced` answer to a content push (see the backend's
/// docs/PLAYER_SYNC_CONTRACT.md).
///
/// [held]: the push was received but waits for the Connectivity download
/// rules (data saving, download schedule, Wi-Fi/wired only). The CMS then
/// shows Syncing instead of Sync Issue; the usual "ok" (or "error") follows
/// when it is applied.
Map<String, dynamic> contentSyncedAck(Map<String, dynamic> push,
    {String? error, bool held = false}) {
  return <String, dynamic>{
    "action": "content_synced",
    "status": error != null
        ? "error"
        : held
            ? "held"
            : "ok",
    "received_action": push["action"],
    if (push["sync_id"] != null) "sync_id": push["sync_id"],
    if (error != null)
      "error": error.length > 500 ? error.substring(0, 500) : error,
  };
}

/// The playback line the backend counts as "playing"
/// (PlayerLogsService.PLAYBACK_LOG): "Playing campaign: <name> (<id>)", or
/// without the id when there is none (a playlist item).
String playingCampaignLine(String? name, String? id) {
  final label = (name ?? '').trim();
  final ref = (id ?? '').trim();
  return ref.isEmpty ? 'Playing campaign: $label' : 'Playing campaign: $label ($ref)';
}
