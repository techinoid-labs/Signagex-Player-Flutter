import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win32;

import '../utils/debug_log.dart' as debug;
import '../view_models/system_apply_settings_vm.dart';

/// Everything Player Configuration asks of the Windows machine itself, behind
/// one interface so WindowsConfiguration is tested with a fake.
abstract class WindowsDeviceControl {
  Future<bool> setMute(bool mute);
  Future<bool> setVolume(int percent);

  /// Null when the level cannot be read.
  Future<int?> readVolume();

  /// Backlight through WMI: null = this display has no backlight control
  /// (HDMI/DP monitor), false = failed, true = set.
  Future<bool?> setBacklight(int percent);
  Future<int?> readBacklight();

  /// Monitor power (SC_MONITORPOWER). Many HDMI displays ignore it.
  Future<void> setDisplayPower(bool on);

  /// Time since the last keyboard, mouse or touch input in this session
  /// (GetLastInputInfo), or null when it cannot be read.
  Future<Duration?> idleTime();

  /// False when Windows refused the restart.
  Future<bool> reboot();

  /// Restarts the player app (the reboot fallback).
  Future<void> restartApp();

  /// Starts (or stops starting) the player at sign-in. Returns the state
  /// actually in effect afterwards.
  Future<bool> setLaunchOnBoot(bool enabled);

  /// 'wifi', 'wired', 'other', or null when unknown.
  Future<String?> networkType();
}

class RealWindowsDeviceControl implements WindowsDeviceControl {
  RealWindowsDeviceControl([DeviceSettingsViewModel? settings])
      : _settings = settings ?? DeviceSettingsViewModel();
  final DeviceSettingsViewModel _settings;

  void _log(String message) => debug.debugLog('WindowsDevice', message);

  @override
  Future<bool> setMute(bool mute) => mute
      ? _settings.muteVolumeForWindows()
      : _settings.unmuteVolumeForWindows();

  @override
  Future<bool> setVolume(int percent) =>
      _settings.changeVolumeForWindows(percent);

  @override
  Future<int?> readVolume() => _settings.readVolumeForWindows();

  @override
  Future<bool?> setBacklight(int percent) =>
      _settings.setBacklightForWindows(percent);

  @override
  Future<int?> readBacklight() => _settings.readBacklightForWindows();

  @override
  Future<void> setDisplayPower(bool on) async {
    if (!Platform.isWindows) return;
    try {
      // PostMessage, not SendMessage: a hung window elsewhere on the
      // desktop must not hang the player. DefWindowProc does the work.
      win32.PostMessage(win32.HWND_BROADCAST, win32.WM_SYSCOMMAND,
          win32.SC_MONITORPOWER, on ? -1 : 2);
      if (on) _nudgeMouse();
    } catch (error) {
      _log('display power ${on ? 'on' : 'off'} failed: $error');
    }
  }

  /// SC_MONITORPOWER -1 alone does not wake every display on Windows 10/11;
  /// a zero-distance mouse move does, without moving the pointer.
  void _nudgeMouse() {
    final input = calloc<win32.INPUT>();
    try {
      input.ref.type = win32.INPUT_MOUSE;
      input.ref.mi.dx = 0;
      input.ref.mi.dy = 0;
      input.ref.mi.dwFlags = win32.MOUSEEVENTF_MOVE;
      win32.SendInput(1, input, sizeOf<win32.INPUT>());
    } finally {
      calloc.free(input);
    }
  }

  @override
  Future<Duration?> idleTime() async {
    if (!Platform.isWindows) return null;
    final info = calloc<win32.LASTINPUTINFO>();
    try {
      info.ref.cbSize = sizeOf<win32.LASTINPUTINFO>();
      if (win32.GetLastInputInfo(info) == 0) return null;
      // Both are 32-bit millisecond tick counts; the mask keeps the
      // difference right when GetTickCount wraps (every 49.7 days).
      final ms = (win32.GetTickCount() - info.ref.dwTime) & 0xFFFFFFFF;
      return Duration(milliseconds: ms);
    } catch (error) {
      _log('idle time unavailable: $error');
      return null;
    } finally {
      calloc.free(info);
    }
  }

  @override
  Future<bool> reboot() => _settings.tryRebootWindows();

  @override
  Future<void> restartApp() async {
    // Under the watchdog (the normal install), a non-zero exit is restarted
    // by it within seconds. Launched directly, nothing would restart us, so
    // a fresh copy is started once this one has gone.
    final supervised = _watchdogRunning();
    await debug.debugLog('WindowsDevice',
        'restarting the player app (${supervised ? 'watchdog' : 'self'})');
    if (!supervised) {
      // Normal mode, not detached: the helper outlives us either way (a
      // Windows child is not ended with its parent), and in the live run a
      // detached child of the player never ran at all.
      await Process.start('powershell',
          selfRelaunchArguments(pid, Platform.resolvedExecutable));
    }
    exit(supervised ? 75 : 0);
  }

  /// A hidden PowerShell that waits for process [pid] to end, then starts
  /// [exe] again.
  ///
  /// Starting the new copy straight away (as before) never worked: the
  /// runner allows one player at a time (a named mutex), so the new copy
  /// found this one still running and quit, then this one exited and the
  /// screen was left with no player at all. Found in the live run on a PC
  /// (Remote View "Restart player" with no watchdog running).
  static List<String> selfRelaunchArguments(int pid, String exe) {
    // Cut at the last separator ourselves: File.parent follows the platform
    // running the code, so on the Linux CI machine a Windows path had no
    // parent and the working directory came out as ".".
    final cut = exe.lastIndexOf(RegExp(r'[\\/]'));
    var dir = cut > 0 ? exe.substring(0, cut) : exe;
    // C:\Player.exe -> C:\ (not "C:", which means "current folder on C:").
    if (dir.endsWith(':')) dir = '$dir\\';
    return [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-Command',
      'Wait-Process -Id $pid -Timeout 60 -ErrorAction SilentlyContinue; '
          'Start-Process -FilePath ${_psQuote(exe)} '
          '-WorkingDirectory ${_psQuote(dir)}',
    ];
  }

  bool _watchdogRunning() {
    final name = 'SignageXWatchdog'.toNativeUtf16();
    try {
      return win32.FindWindow(name, nullptr) != 0;
    } catch (_) {
      return false;
    } finally {
      calloc.free(name);
    }
  }

  static String _psQuote(String value) => "'${value.replaceAll("'", "''")}'";

  @override
  Future<bool> setLaunchOnBoot(bool enabled) async {
    final dir = File(Platform.resolvedExecutable).parent.path;
    final watchdog = File('$dir\\SignageXWatchdog.exe');
    final target =
        watchdog.existsSync() ? watchdog.path : Platform.resolvedExecutable;
    // The installer's sign-in shortcut ("Launch automatically when Windows
    // starts") or our own HKCU Run value, either of which starts this
    // install. Shortcuts of another SignageX install are left alone.
    final script = '''
\$ErrorActionPreference = 'Stop'
\$dir = ${_psQuote(dir)}
\$run = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run'
\$name = 'SignageX Player'
\$shell = New-Object -ComObject WScript.Shell
\$startup = [Environment]::GetFolderPath('Startup')
\$links = @(Get-ChildItem -LiteralPath \$startup -Filter *.lnk -ErrorAction SilentlyContinue | Where-Object { \$shell.CreateShortcut(\$_.FullName).TargetPath -like (\$dir + '\\*') })
if (${enabled ? '\$true' : '\$false'}) {
  if (\$links.Count -eq 0) {
    New-Item -Path \$run -Force | Out-Null
    Set-ItemProperty -Path \$run -Name \$name -Value ('"' + ${_psQuote(target)} + '"')
  }
} else {
  \$links | Remove-Item -Force
  Remove-ItemProperty -Path \$run -Name \$name -ErrorAction SilentlyContinue
}
\$value = (Get-ItemProperty -Path \$run -Name \$name -ErrorAction SilentlyContinue).\$name
\$links = @(Get-ChildItem -LiteralPath \$startup -Filter *.lnk -ErrorAction SilentlyContinue | Where-Object { \$shell.CreateShortcut(\$_.FullName).TargetPath -like (\$dir + '\\*') })
if (\$links.Count -gt 0 -or \$value) { 'enabled' } else { 'disabled' }
''';
    final result = await Process.run(
            'powershell', ['-NoProfile', '-NonInteractive', '-Command', script])
        .timeout(const Duration(seconds: 30));
    final out = result.stdout.toString().trim();
    if (result.exitCode != 0 || (out != 'enabled' && out != 'disabled')) {
      throw StateError(
          'Startup registration failed: ${result.stderr.toString().trim()}');
    }
    return out == 'enabled';
  }

  @override
  Future<String?> networkType() async {
    try {
      // The adapter carrying the default route (the one downloads use).
      const script = r'''
$r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
if (-not $r) { 'none'; exit 0 }
(Get-NetAdapter -InterfaceIndex $r.ifIndex -ErrorAction Stop).PhysicalMediaType
''';
      final result = await Process.run(
              'powershell', ['-NoProfile', '-NonInteractive', '-Command', script])
          .timeout(const Duration(seconds: 20));
      if (result.exitCode != 0) return null;
      return classifyMediaType(result.stdout.toString());
    } catch (error) {
      _log('network type check failed: $error');
      return null;
    }
  }

  /// Get-NetAdapter PhysicalMediaType -> wifi / wired / other.
  static String classifyMediaType(String raw) {
    final value = raw.trim().toLowerCase();
    if (value.contains('802.11') || value.contains('wireless lan')) {
      return 'wifi';
    }
    if (value.contains('802.3')) return 'wired';
    return 'other';
  }
}
