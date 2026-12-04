import 'package:digital_signage/utils/test_device_identity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('release builds (no override) keep the real machine id', () {
    expect(testDeviceIdOverride, isEmpty);
    expect(selectDeviceIdentity('4C4C4544-REAL'), '4C4C4544-REAL');
    expect(selectDeviceIdentity('4C4C4544-REAL', override: '   '),
        '4C4C4544-REAL');
  });

  test('a test build uses its own id instead of the machine id', () {
    expect(
        selectDeviceIdentity('4C4C4544-REAL',
            override: ' zz-windows-live-x '),
        'zz-windows-live-x');
  });
}
