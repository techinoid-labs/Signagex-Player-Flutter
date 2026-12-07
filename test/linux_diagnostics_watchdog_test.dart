import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/services/linux_diagnostics.dart';

void main() {
  test('self-healing watchdog lines stay local', () {
    for (final line in [
      'Screen content froze; reloading the page automatically',
      'Screen content froze again after a reload; restarting the player',
      'Screen content froze again after a restart; rebooting the screen',
      'Screen content is moving again after an automatic reload',
      'Web page connection failed; automatic retry active',
      'Web page recovered',
      'Secure remote-view adapter stopped; reconnect will retry',
      'Secure remote-view adapter unavailable',
      'Video position stopped progressing; attempting decoder recovery',
      'signagex-player.service: Main process exited, code=killed, status=9/KILL',
    ]) {
      expect(LinuxDiagnostics.isWatchdog(line), isTrue, reason: line);
    }
  });

  test('real events still reach the CMS', () {
    for (final line in [
      'Unhandled exception: SocketException: Reading from a closed socket',
      'Player event loop was unresponsive',
      'Managed update rolled_back: 81',
      'Player update failed: no space left',
      'Diagnostic log uploaded',
      'Kiosk: schedule cleared: no kiosk campaigns on this screen',
    ]) {
      expect(LinuxDiagnostics.isWatchdog(line), isFalse, reason: line);
    }
  });
}
