import 'package:digital_signage/services/windows_device_control.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'self restart waits for this process to end before starting the new '
      'copy (the runner allows one player at a time)', () {
    final args = RealWindowsDeviceControl.selfRelaunchArguments(
        4242, r"C:\Program Files\O'Brien Signage\SignageXPlayer.exe");
    expect(args.take(5), [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-Command',
    ]);
    final script = args.last;
    final wait = script.indexOf('Wait-Process -Id 4242');
    final start = script.indexOf('Start-Process');
    expect(wait, greaterThanOrEqualTo(0));
    expect(start, greaterThan(wait), reason: 'start only after the wait');
    // Paths are single-quoted for PowerShell, quotes doubled.
    expect(script,
        contains(r"-FilePath 'C:\Program Files\O''Brien Signage\SignageXPlayer.exe'"));
    expect(script,
        contains(r"-WorkingDirectory 'C:\Program Files\O''Brien Signage'"));
  });

  test('the working directory is the exe folder on any machine running the '
      'tests (CI runs them on Linux)', () {
    String dirOf(String exe) => RegExp(r"-WorkingDirectory '([^']*)'")
        .firstMatch(RealWindowsDeviceControl.selfRelaunchArguments(1, exe).last)!
        .group(1)!;
    expect(dirOf(r'C:\SignageX\SignageXPlayer.exe'), r'C:\SignageX');
    expect(dirOf(r'C:\SignageXPlayer.exe'), r'C:\');
    expect(dirOf('C:/SignageX/SignageXPlayer.exe'), 'C:/SignageX');
  });
}
