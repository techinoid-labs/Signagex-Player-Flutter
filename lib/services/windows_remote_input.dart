import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win32;

import '../utils/windows_screen_capture.dart' as capture;
import 'remote_view_v2.dart';
import 'windows_device_control.dart';

/// Remote View v2 input on Windows, straight through user32 (SendInput):
/// no PowerShell per tap, so a click lands within milliseconds.
class WindowsRemoteInput implements RemoteInput {
  WindowsRemoteInput(this.device, {this.kioskBack});
  final WindowsDeviceControl device;

  /// Over a kiosk campaign, Back goes one screen back inside the kiosk
  /// (the kiosk page keeps no browser history, so Alt+Left does nothing
  /// there). Returns true when the kiosk took it.
  final bool Function()? kioskBack;

  void _mouse(int flags) {
    final input = calloc<win32.INPUT>();
    try {
      input.ref.type = win32.INPUT_MOUSE;
      input.ref.mi.dwFlags = flags;
      win32.SendInput(1, input, sizeOf<win32.INPUT>());
    } finally {
      calloc.free(input);
    }
  }

  void _key(int vk, {bool up = false, int scan = 0, bool unicode = false}) {
    final input = calloc<win32.INPUT>();
    try {
      input.ref.type = win32.INPUT_KEYBOARD;
      input.ref.ki.wVk = vk;
      input.ref.ki.wScan = scan;
      input.ref.ki.dwFlags = (up ? win32.KEYEVENTF_KEYUP : 0) |
          (unicode ? win32.KEYEVENTF_UNICODE : 0);
      win32.SendInput(1, input, sizeOf<win32.INPUT>());
    } finally {
      calloc.free(input);
    }
  }

  @override
  Future<void> click(int x, int y) async {
    win32.SetCursorPos(x, y);
    _mouse(win32.MOUSEEVENTF_LEFTDOWN);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    _mouse(win32.MOUSEEVENTF_LEFTUP);
  }

  @override
  Future<void> drag(int x1, int y1, int x2, int y2, Duration hold) async {
    win32.SetCursorPos(x1, y1);
    _mouse(win32.MOUSEEVENTF_LEFTDOWN);
    try {
      const steps = 8;
      final pause = Duration(microseconds: hold.inMicroseconds ~/ steps);
      for (var i = 1; i <= steps; i++) {
        await Future<void>.delayed(pause);
        win32.SetCursorPos(x1 + ((x2 - x1) * i ~/ steps), y1 + ((y2 - y1) * i ~/ steps));
      }
    } finally {
      _mouse(win32.MOUSEEVENTF_LEFTUP);
    }
  }

  @override
  Future<void> type(String text) async {
    // UTF-16 code units as Unicode key events: any language, no clipboard.
    for (final unit in Uint16List.fromList(text.codeUnits)) {
      if (unit == 0x0a || unit == 0x0d) {
        _key(win32.VK_RETURN);
        _key(win32.VK_RETURN, up: true);
        continue;
      }
      _key(0, scan: unit, unicode: true);
      _key(0, scan: unit, unicode: true, up: true);
    }
  }

  @override
  Future<void> back() async {
    if (kioskBack?.call() == true) return;
    // Alt+Left: Back in a web page.
    _key(win32.VK_MENU);
    _key(win32.VK_LEFT);
    _key(win32.VK_LEFT, up: true);
    _key(win32.VK_MENU, up: true);
  }

  @override
  Future<void> front() async {
    final name = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    try {
      final hwnd = win32.FindWindow(name, nullptr);
      if (hwnd == 0) return;
      win32.ShowWindow(hwnd, win32.SW_RESTORE);
      win32.SetForegroundWindow(hwnd);
    } finally {
      calloc.free(name);
    }
  }

  @override
  Future<void> restartPlayer() => device.restartApp();

  @override
  Future<bool> reboot() => device.reboot();
}

/// The whole virtual desktop, as viewers see it, and where it starts.
RemoteFrame? captureRemoteFrame() {
  final image = capture.captureWindowsDesktop();
  if (image == null) return null;
  return RemoteFrame(image,
      left: win32.GetSystemMetrics(win32.SM_XVIRTUALSCREEN),
      top: win32.GetSystemMetrics(win32.SM_YVIRTUALSCREEN));
}

/// DPAPI (current user): the remote-view private key is unreadable to other
/// accounts and other machines even if the file is copied.
Uint8List dpapiProtect(Uint8List data) => _dpapi(data, protect: true);
Uint8List dpapiUnprotect(Uint8List data) => _dpapi(data, protect: false);

Uint8List _dpapi(Uint8List data, {required bool protect}) {
  final input = calloc<win32.CRYPT_INTEGER_BLOB>();
  final output = calloc<win32.CRYPT_INTEGER_BLOB>();
  final buffer = calloc<Uint8>(data.length);
  try {
    buffer.asTypedList(data.length).setAll(0, data);
    input.ref.cbData = data.length;
    input.ref.pbData = buffer;
    final ok = protect
        ? win32.CryptProtectData(input, nullptr, nullptr, nullptr, nullptr, 0, output)
        : win32.CryptUnprotectData(input, nullptr, nullptr, nullptr, nullptr, 0, output);
    if (ok == 0) throw StateError('DPAPI failed: ${win32.GetLastError()}');
    final result = Uint8List.fromList(output.ref.pbData.asTypedList(output.ref.cbData));
    win32.LocalFree(output.ref.pbData);
    return result;
  } finally {
    calloc.free(buffer);
    calloc.free(input);
    calloc.free(output);
  }
}
