/// Local testing only: `--dart-define=SIGNAGEX_TEST_DEVICE_ID=zz-...` makes a
/// test build identify itself with that id instead of the machine UUID, so it
/// gets its own player code and never takes over the screen code this PC
/// already has on the shared broker. Release builds never set it, so they
/// keep the real machine UUID.
const String testDeviceIdOverride =
    String.fromEnvironment('SIGNAGEX_TEST_DEVICE_ID');

/// The identifier this device reports: the test override when one was set at
/// build time, otherwise the real one.
String selectDeviceIdentity(String real,
    {String override = testDeviceIdOverride}) {
  final o = override.trim();
  return o.isNotEmpty ? o : real;
}
