import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A screen position: latitude and longitude in degrees.
class LinuxPosition {
  final double lat;
  final double lng;
  const LinuxPosition(this.lat, this.lng);

  bool get usable => lat.abs() <= 90 && lng.abs() <= 180 && !(lat == 0 && lng == 0);
}

/// Where a Linux screen is, for location rules and the CMS.
///
/// The geolocator plugin has no Linux implementation, so Linux reported no
/// position at all and coordinate rules always passed. A screen now uses, in
/// order: the coordinates set for it in the CMS (player settings), then the
/// system location service (GeoClue, through its `where-am-i` tool) when the
/// image has it. No outside lookup service is used.
class LinuxLocation {
  LinuxLocation._();

  /// Where GeoClue installs its command-line client on common distributions.
  static const whereAmIPaths = [
    '/usr/libexec/geoclue-2.0/demos/where-am-i',
    '/usr/lib/geoclue-2.0/demos/where-am-i',
    '/usr/lib/x86_64-linux-gnu/geoclue-2.0/demos/where-am-i',
    '/usr/lib/aarch64-linux-gnu/geoclue-2.0/demos/where-am-i',
  ];

  static final _latitude = RegExp(r'Latitude:\s*(-?\d+(?:[.,]\d+)?)');
  static final _longitude = RegExp(r'Longitude:\s*(-?\d+(?:[.,]\d+)?)');

  /// The last position in `where-am-i` output ("Latitude: 31.5204°"), or null.
  static LinuxPosition? parseWhereAmI(String output) {
    final lats = _latitude.allMatches(output).toList();
    final lngs = _longitude.allMatches(output).toList();
    if (lats.isEmpty || lngs.isEmpty) return null;
    double? number(RegExpMatch m) => double.tryParse(m.group(1)!.replaceAll(',', '.'));
    final lat = number(lats.last);
    final lng = number(lngs.last);
    if (lat == null || lng == null) return null;
    final position = LinuxPosition(lat, lng);
    return position.usable ? position : null;
  }

  /// Asks GeoClue for the position; null when it is not installed, not
  /// allowed, or has no answer within [timeout].
  static Future<LinuxPosition?> lookup({Duration timeout = const Duration(seconds: 25)}) async {
    String? tool;
    for (final path in whereAmIPaths) {
      if (await File(path).exists()) {
        tool = path;
        break;
      }
    }
    if (tool == null) return null;
    try {
      final process = await Process.start(tool, ['-t', '${(timeout.inSeconds - 5).clamp(5, 60)}', '-a', '8']);
      final out = process.stdout.transform(utf8.decoder).join();
      unawaited(process.stderr.drain<void>());
      await process.exitCode.timeout(timeout, onTimeout: () {
        process.kill();
        return -1;
      });
      return parseWhereAmI(await out);
    } catch (_) {
      return null;
    }
  }
}
