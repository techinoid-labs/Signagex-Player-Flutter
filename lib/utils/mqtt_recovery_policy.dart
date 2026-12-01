/// When a Linux player that cannot get its MQTT connection back restarts
/// itself (the presence watchdog's last resort).
///
/// After the 29 Nov network outage one screen never reconnected and another
/// took 9 hours, although the network came back within minutes. A player
/// process that has been disconnected for [restartAfter] while the server
/// answers over HTTPS is stuck, not offline: a fresh process connects in
/// under a second. It restarts only when systemd will start it again
/// (`Restart=always`, the .deb install), and at most once per [minGap], so a
/// real outage never turns into a restart loop.
class MqttRecoveryPolicy {
  MqttRecoveryPolicy._();

  static const restartAfter = Duration(minutes: 5);
  static const minGap = Duration(minutes: 30);

  /// A connect attempt that has not finished in this long is stuck; the
  /// watchdog stops waiting for it.
  static const stuckConnect = Duration(minutes: 3);

  static bool shouldRestart({
    required DateTime now,
    required DateTime? disconnectedSince,
    required DateTime? lastRestart,
    required bool supervised,
    required bool serverReachable,
  }) {
    if (!supervised || !serverReachable || disconnectedSince == null) return false;
    if (now.difference(disconnectedSince) < restartAfter) return false;
    return lastRestart == null || now.difference(lastRestart) >= minGap;
  }

  static bool connectIsStuck(DateTime now, DateTime? connectingSince) =>
      connectingSince != null && now.difference(connectingSince) >= stuckConnect;

  /// Started by systemd (it sets INVOCATION_ID for every unit it runs).
  static bool supervisedBy(Map<String, String> environment) =>
      (environment['INVOCATION_ID'] ?? '').isNotEmpty;
}
