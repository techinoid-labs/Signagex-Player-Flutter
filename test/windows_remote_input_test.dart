import 'package:digital_signage/services/windows_device_control.dart';
import 'package:digital_signage/services/windows_remote_input.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoDevice implements WindowsDeviceControl {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('Remote View Back over a kiosk goes one screen back inside the kiosk', () async {
    var kioskBacks = 0;
    final input = WindowsRemoteInput(_NoDevice(), kioskBack: () {
      kioskBacks++;
      return true; // the kiosk took it: no Alt+Left is sent
    });
    await input.back();
    expect(kioskBacks, 1);
  });
}
