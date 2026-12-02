import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/configuration_policy.dart';
import '../utils/globle_variable.dart';
import 'windows_device_control.dart';

typedef ConfigurationEvent = Future<void> Function(String message, String type);
typedef ConfigurationFetch = Future<List<int>> Function(Uri url, int maxBytes);

/// Every Player Configuration key the CMS form sends (signageX-frontend
/// settingsForm.ts toSettingsInput). Each one is answered in
/// `settings_applied` with what really happened on this screen.
const windowsConfigurationKeys = <String>[
  'manual_location',
  'launch_on_boot',
  'apply_app_updates',
  'hide_no_campaign_messages',
  'touch_feedback',
  'use_html5_webview',
  'safe_video_mode',
  'disable_transitions',
  'mute_audio',
  'volume_timeout',
  'volume',
  'screen_rotation',
  'reboot',
  'brightness',
  'logo',
  'working_schedule',
  'content_update_interval',
];

/// Keys whose null means "use the default", not "leave alone".
const _objectKeys = {
  'working_schedule',
  'content_update_interval',
  'brightness',
  'logo',
  'reboot',
  'manual_location',
};

/// "Turn display off" outside working hours waits for this long without
/// keyboard, mouse or touch input before it powers the display down (again),
/// like Windows' own screen timeout, so a PC someone is using stays usable.
const displayOffIdleGrace = Duration(minutes: 5);

/// Player Configuration on Windows: the desired state from the CMS,
/// applied for real, persisted so it survives a restart, kept in force by a
/// tick (working hours, scheduled brightness, volume and brightness
/// timeouts, scheduled reboot, download window) and reported back honestly
/// (`settings_applied` + `capabilities`).
///
/// Semantics follow the CMS help text and, where it is silent, the Android
/// player (docs/WINDOWS_CMS_PARITY_DECISIONS.md).
class WindowsConfiguration extends ChangeNotifier {
  static final instance = WindowsConfiguration();

  WindowsConfiguration({
    WindowsDeviceControl? device,
    DateTime Function()? clock,
    Future<Directory> Function()? storage,
    ConfigurationFetch? fetch,
  })  : _device = device,
        clock = clock ?? DateTime.now,
        _storage = storage,
        _fetch = fetch ?? _httpFetch;

  WindowsDeviceControl? _device;
  WindowsDeviceControl get device => _device ??= RealWindowsDeviceControl();
  final DateTime Function() clock;
  final Future<Directory> Function()? _storage;
  final ConfigurationFetch _fetch;

  static const prefsKey = 'windows_configuration';
  static const rebootPrefsKey = 'windows_last_scheduled_reboot';

  Map<String, dynamic> values = {};
  Map<String, dynamic> results = {};
  int revision = 0;
  String? _registrationScope;

  /// Where the working schedule puts the screen now.
  WorkingHoursState hours = const WorkingHoursState.open();
  bool get working => hours.open;

  /// The off-hours picture or video once downloaded; null shows black.
  String? offHoursMediaPath;
  bool offHoursVideo = false;
  String? _offHoursMediaUrl;
  bool _displayForcedOff = false;

  /// The image dimming level (0-100) when brightness is done in software
  /// (HDMI/DP displays); null when the image is not dimmed.
  int? softwareBrightness;

  /// 'backlight' (built-in panel through WMI) or 'software' (dims the image).
  String brightnessKind = 'software';
  bool? _backlightAvailable;
  int? _lastBrightness;
  DateTime? _brightnessDriftSince;
  DateTime? _volumeDriftSince;
  DateTime? _lastVolumeCheck;
  DateTime? _lastBrightnessCheck;

  /// When the app started: a scheduled reboot never fires in the first five
  /// minutes, so a box back up within the same minute cannot loop.
  final DateTime _startedAt = DateTime.now();
  @visibleForTesting
  Duration minUptimeBeforeReboot = const Duration(minutes: 5);

  bool get hideMessages => values['hide_no_campaign_messages'] == true;
  bool get touchFeedback => values['touch_feedback'] == true;
  bool get disableTransitions => values['disable_transitions'] == true;
  bool get safeVideo => values['safe_video_mode'] == true;
  bool get autoUpdate => values['apply_app_updates'] == true;
  Map? get contentPolicy => values['content_update_interval'] as Map?;

  /// Data saving mode (Connectivity): pauses new downloads and
  /// resource-usage reports.
  bool get dataSaving => contentPolicy?['data_saving_mode'] == true;

  /// The place picked in the CMS ("Player Location Name"); null = the
  /// device's own location.
  ({String? name, double? lat, double? lng})? get manualLocation {
    final raw = values['manual_location'];
    if (raw is! Map) return null;
    double? number(Object? v) =>
        v is num ? v.toDouble() : double.tryParse('${v ?? ''}');
    final name = raw['name']?.toString().trim();
    final lat = number(raw['latitude'] ?? raw['lat']);
    final lng = number(raw['longitude'] ?? raw['lng']);
    final validCoords = lat != null &&
        lng != null &&
        lat.abs() <= 90 &&
        lng.abs() <= 180 &&
        !(lat == 0 && lng == 0);
    if ((name == null || name.isEmpty) && !validCoords) return null;
    return (
      name: (name == null || name.isEmpty) ? null : name,
      lat: validCoords ? lat : null,
      lng: validCoords ? lng : null,
    );
  }

  String? _logoPath;
  String? get logoPath => removeLogo ? null : _logoPath;
  bool get removeLogo => (values['logo'] as Map?)?['remove'] == true;

  /// Log lines for the CMS Events tab (player_logs).
  ConfigurationEvent? event;

  /// Sends a fresh `settings_applied` when a result changes on its own
  /// (off-hours content finished downloading, logo fetched).
  Future<void> Function(Map<String, dynamic> ack)? report;

  /// The download window opened, data saving was turned off, or the
  /// network now matches: deferred content can be fetched.
  void Function()? onDownloadsAllowed;

  /// Working hours opened or closed.
  void Function(WorkingHoursState state)? onWorkingHoursChanged;

  bool _started = false;
  bool _ticking = false;
  bool _closed = false;
  Timer? _timer;
  Future<void> _queue = Future.value();
  bool? _downloadsWereAllowed;
  String? _networkType;
  DateTime? _networkCheckedAt;

  Map<String, dynamic> get capabilities => {
        'protocol': 1,
        'platform': 'windows',
        'settings': {
          for (final key in windowsConfigurationKeys)
            key: key == 'use_html5_webview' ? 'unsupported' : 'supported',
        },
        'off_hours_modes': offHoursModes.toList(),
        'display_off': 'sc_monitorpower_with_black_fallback',
        'brightness_kind': brightnessKind,
        'schedule_timezone': 'device-local',
      };

  Map<String, dynamic> get acknowledgement => {
        'action': 'settings_applied',
        'revision': revision,
        'results': results,
        'sender': 'windows',
      };

  Future<Directory> _dir() async {
    final base = _storage != null
        ? await _storage()
        : Directory(
            '${Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path}\\SignageX\\configuration');
    if (!await base.exists()) await base.create(recursive: true);
    return base;
  }

  /// Loads the last configuration and puts it back in force: rotation,
  /// touch feedback, hidden messages, transitions and video mode at once,
  /// volume and mute on the device, then the first tick.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    final prefs = await SharedPreferences.getInstance();
    try {
      final stored = jsonDecode(prefs.getString(prefsKey) ?? '{}') as Map;
      values = Map<String, dynamic>.from(stored['values'] ?? {});
      results = Map<String, dynamic>.from(stored['results'] ?? {});
      revision = (stored['revision'] as num?)?.toInt() ?? 0;
      _registrationScope = stored['registration_scope'] as String?;
    } catch (_) {
      values = {};
      results = {};
      revision = 0;
    }
    _publishGlobals();
    // Runs alongside the rest (a WMI query can take seconds): the audio
    // re-apply and the first schedule tick must not wait for it. Awaited at
    // the end so the capabilities read after start() are already right.
    final probe = _probeBacklight();
    try {
      final logo = File('${(await _dir()).path}\\custom-logo');
      if (values['logo'] is Map && await logo.exists()) _logoPath = logo.path;
    } catch (_) {}
    for (final key in ['mute_audio', 'volume']) {
      if (values[key] == null) continue;
      try {
        await _applyKey(key, values[key]);
      } catch (error) {
        await event?.call('Re-applying $key at start failed: $error', 'warning');
      }
    }
    final schedule = values['working_schedule'];
    if (schedule is Map) unawaited(_prepareOffHoursMedia(schedule));
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(tick()));
    await tick();
    await probe;
  }

  void _publishGlobals() {
    final rotation = int.tryParse('${values['screen_rotation'] ?? ''}');
    if (rotation != null) {
      screenRotationDegrees.value = ((rotation % 360) + 360) % 360;
    }
    touchFeedbackEnabled.value = touchFeedback;
    hideNoCampaignMessages.value = hideMessages;
    disableConfiguredTransitions.value = disableTransitions;
    safeVideoMode.value = safeVideo;
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        prefsKey,
        jsonEncode({
          'values': values,
          'results': results,
          'revision': revision,
          'registration_scope': _registrationScope,
        }));
  }

  /// The player was unpaired: a new pairing starts a new revision count.
  /// What is on the screen now (rotation, volume) stays until new settings.
  Future<void> forget() async {
    revision = 0;
    _registrationScope = null;
    results = {};
    await _persist();
  }

  /// Applies a settings document (MQTT `action_setup_player` or the
  /// `player/connection` response) and returns the acknowledgement to send.
  /// [registrationScope] identifies the CMS player record; a new one starts
  /// the revision counter again (re-pairing, transfer).
  Future<Map<String, dynamic>> apply(Map<String, dynamic> settings,
      {String? registrationScope}) {
    final completer = Completer<Map<String, dynamic>>();
    _queue = _queue.catchError((_) {}).then((_) async {
      try {
        completer.complete(await _apply(settings, registrationScope));
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  Future<Map<String, dynamic>> _apply(
      Map<String, dynamic> settings, String? registrationScope) async {
    await start();
    if (registrationScope != null &&
        registrationScope.isNotEmpty &&
        registrationScope != _registrationScope) {
      _registrationScope = registrationScope;
      revision = 0;
    }
    final incoming =
        num.tryParse('${settings['configuration_revision'] ?? ''}')?.toInt() ??
            0;
    // Already applied: the same revision again (status poll, retained
    // message after a reconnect). Answer, do not re-run.
    if (incoming > 0 && incoming <= revision) return acknowledgement;

    for (final key in windowsConfigurationKeys) {
      if (!settings.containsKey(key)) continue;
      // The stored document carries null scalars for settings never set.
      // They are not commands ("leave the device alone").
      if (settings[key] == null && !_objectKeys.contains(key)) {
        if (!values.containsKey(key)) results.remove(key);
        continue;
      }
      final value = settings[key] ?? _defaultFor(key);
      final previous = values[key];
      if (results[key] is Map &&
          results[key]['status'] == 'applied' &&
          jsonEncode(previous) == jsonEncode(value)) {
        continue;
      }
      try {
        final outcome = await _applyKey(key, value);
        values[key] = value;
        results[key] = {
          'status': outcome.status,
          'message': outcome.message,
          'value': _reportedValue(key, value),
        };
      } on UnsupportedError catch (error) {
        values[key] = value;
        results[key] = {
          'status': 'unsupported',
          'message': _short(error.message ?? 'Not available on Windows'),
        };
      } catch (error) {
        results[key] = {'status': 'failed', 'message': _short('$error')};
      }
    }
    if (incoming > 0) revision = incoming;
    _publishGlobals();
    // New settings: re-evaluate the timeouts from now.
    _volumeDriftSince = null;
    _brightnessDriftSince = null;
    _lastBrightness = null;
    _lastVolumeCheck = null;
    _lastBrightnessCheck = null;
    await _persist();
    await tick();
    notifyListeners();
    return acknowledgement;
  }

  static Object? _defaultFor(String key) {
    switch (key) {
      case 'working_schedule':
        return {'type': 'always', 'schedule': []};
      case 'content_update_interval':
        return {'interval': 'realtime', 'schedule': []};
      case 'brightness':
        return {'mode': 'manual'};
      case 'reboot':
        return {'day': 'none'};
      case 'logo':
        return {'remove': true};
      default:
        return null;
    }
  }

  static Object? _reportedValue(String key, Object? value) {
    if (key == 'logo' && value is Map) {
      return {'remove': value['remove'] == true};
    }
    return value;
  }

  static String _short(String text) =>
      text.length > 300 ? text.substring(0, 300) : text;

  Future<({String status, String message})> _applyKey(
      String key, Object? value) async {
    const applied = (status: 'applied', message: '');
    switch (key) {
      case 'launch_on_boot':
        final want = _bool(value);
        final now = await device.setLaunchOnBoot(want);
        if (now != want) {
          throw StateError(want
              ? 'Windows did not keep the sign-in startup entry'
              : 'A startup entry outside this install still starts the player');
        }
        return (
          status: 'applied',
          message: want
              ? 'Starts when the signage user signs in to Windows'
              : 'Removed from Windows startup'
        );
      case 'apply_app_updates':
        return (
          status: 'applied',
          message: _bool(value)
              ? 'New releases install silently when found (checked every 6 hours)'
              : 'Updates install only when someone taps the update banner'
        );
      case 'hide_no_campaign_messages':
      case 'touch_feedback':
      case 'disable_transitions':
        _bool(value);
        return applied;
      case 'use_html5_webview':
        if (_bool(value)) {
          throw UnsupportedError(
              'Windows renders web content with WebView2 (Chromium) only; there is no legacy web view');
        }
        return applied;
      case 'safe_video_mode':
        _bool(value);
        return (status: 'applied', message: 'Applies from the next video');
      case 'mute_audio':
        if (!await device.setMute(_bool(value))) {
          throw StateError('Windows audio endpoint refused the mute change');
        }
        return applied;
      case 'volume':
        final percent = configurationPercent(value);
        if (percent == null) throw const FormatException('Expected 0-100');
        if (!await device.setVolume(percent)) {
          throw StateError('Windows audio endpoint refused the volume');
        }
        return applied;
      case 'volume_timeout':
        final minutes = num.tryParse('$value');
        if (minutes == null || minutes < 0 || minutes > 1000) {
          throw const FormatException('Timeout must be 0-1000 minutes');
        }
        return (
          status: 'applied',
          message: minutes == 0
              ? 'A volume change made on the device is kept'
              : 'A volume change made on the device returns to the global level after ${minutes.round()} min'
        );
      case 'screen_rotation':
        final degrees = int.tryParse(
            '$value'.toLowerCase() == 'landscape' ? '0' : '$value');
        if (degrees == null || degrees % 90 != 0) {
          throw const FormatException('Rotation must be 0, 90, 180 or 270');
        }
        return (status: 'applied', message: 'Rotates the player picture');
      case 'reboot':
        final map = value is Map ? value : const {};
        final day = '${map['day'] ?? 'none'}'.toLowerCase();
        if (day == 'none' || day.isEmpty) return applied;
        if (parseScheduleTime(map['time']) == null) {
          throw const FormatException('Reboot time must be HH:mm');
        }
        return (
          status: 'applied',
          message:
              'Restarts Windows ${day == 'daily' ? 'every day' : 'every $day'} at ${map['time']} (device time); the player restarts instead if Windows refuses'
        );
      case 'brightness':
        return _applyBrightness(value is Map ? value : const {});
      case 'logo':
        return _applyLogo(value is Map ? value : const {});
      case 'working_schedule':
        final map = value is Map ? value : const {};
        final type = map['type']?.toString();
        if (type != null && type != 'always' && type != 'custom') {
          throw const FormatException('Invalid working schedule type');
        }
        return _prepareOffHoursMedia(map);
      case 'content_update_interval':
        final map = value is Map ? value : const {};
        final restriction = '${map['download_restrictions'] ?? 'none'}';
        if (!const ['none', 'wifi', 'wired', ''].contains(restriction)) {
          throw const FormatException('Invalid download restriction');
        }
        final notes = <String>[
          if (map['data_saving_mode'] == true)
            'data saving pauses new downloads and resource-usage reports; event logs are still sent as they happen',
          if (restriction == 'wifi' || restriction == 'wired')
            'new content downloads only on ${restriction == 'wifi' ? 'Wi-Fi' : 'wired Ethernet'}',
          if (parseScheduleRanges(map['schedule']).isNotEmpty)
            'new content downloads only inside the download schedule',
        ];
        return (
          status: 'applied',
          message: notes.isEmpty
              ? ''
              : '${notes.join('; ')}; content already on the screen keeps playing'
        );
      case 'manual_location':
        if (value == null) {
          return (status: 'applied', message: "Uses the device's own location");
        }
        return (
          status: 'applied',
          message: 'Used for the location name and location rules'
        );
    }
    throw UnsupportedError('Unknown setting');
  }

  static bool _bool(Object? value) {
    if (value is bool) return value;
    throw const FormatException('Expected true or false');
  }

  Future<({String status, String message})> _applyBrightness(Map map) async {
    final mode = '${map['mode'] ?? 'manual'}'.toLowerCase();
    if (mode != 'manual' && mode != 'schedule') {
      throw const FormatException('Invalid brightness mode');
    }
    final timeout = num.tryParse('${map['timeout'] ?? 0}') ?? 0;
    if (timeout < 0 || timeout > 1000) {
      throw const FormatException('Invalid brightness timeout');
    }
    final target = brightnessFor(map, clock());
    if (target == null && mode == 'manual') {
      softwareBrightness = null;
      return (status: 'applied', message: 'Not set: the screen is left alone');
    }
    await _setBrightness(target ?? 100);
    final how = brightnessKind == 'backlight'
        ? 'Sets the built-in panel backlight'
        : 'Dims the picture in software (this display has no backlight control)';
    var note = '';
    if (mode == 'manual' && timeout > 0) {
      note = brightnessKind == 'backlight'
          ? '; a change made on the device returns after ${timeout.round()} min'
          : "; software dimming can't be changed on the device, so there is nothing to restore";
    }
    return (status: 'applied', message: '$how$note');
  }

  /// `capabilities.brightness_kind` is announced before any brightness is
  /// set, so find out at start whether this display has a WMI backlight.
  /// Before, a laptop or all-in-one panel reported 'software' until the CMS
  /// first sent a brightness. Only the announced kind changes: the first
  /// set still decides how brightness is applied, exactly as before.
  Future<void> _probeBacklight() async {
    if (_backlightAvailable != null) return;
    try {
      final level = await device.readBacklight();
      if (level != null && _backlightAvailable == null) {
        brightnessKind = 'backlight';
      }
    } catch (_) {}
  }

  Future<void> _setBrightness(int percent) async {
    if (_backlightAvailable != false) {
      final ok = await device.setBacklight(percent);
      if (ok == true) {
        _backlightAvailable = true;
        brightnessKind = 'backlight';
        softwareBrightness = null;
        _lastBrightness = percent;
        return;
      }
      if (ok == null) _backlightAvailable = false;
      if (ok == false && _backlightAvailable == true) {
        throw StateError('The panel backlight could not be set');
      }
    }
    brightnessKind = 'software';
    softwareBrightness = percent >= 100 ? null : percent;
    _lastBrightness = percent;
    notifyListeners();
  }

  Future<({String status, String message})> _applyLogo(Map map) async {
    final dir = await _dir();
    final file = File('${dir.path}\\custom-logo');
    if (map['remove'] == true || '${map['url'] ?? ''}'.isEmpty) {
      _logoPath = null;
      if (await file.exists()) await file.delete();
      notifyListeners();
      return (status: 'applied', message: 'Shows the SignageX logo');
    }
    final uri = Uri.tryParse('${map['url']}');
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw const FormatException('The logo needs an http(s) URL');
    }
    final bytes = await _fetch(uri, 2 * 1024 * 1024);
    if (!_looksLikeImage(bytes)) {
      throw const FormatException('The logo is not a PNG or JPEG image');
    }
    final partial = File('${file.path}.part');
    await partial.writeAsBytes(bytes, flush: true);
    if (await file.exists()) await file.delete();
    await partial.rename(file.path);
    _logoPath = file.path;
    logoVersion++;
    notifyListeners();
    return (
      status: 'applied',
      message: 'Shown on the start-up, pairing, no-content, stopped and closed screens'
    );
  }

  /// Bumps when a new logo file replaces the old one (image cache key).
  int logoVersion = 0;

  static bool _looksLikeImage(List<int> b) =>
      (b.length > 8 &&
          b[0] == 0x89 &&
          b[1] == 0x50 &&
          b[2] == 0x4E &&
          b[3] == 0x47) ||
      (b.length > 3 && b[0] == 0xFF && b[1] == 0xD8) ||
      (b.length > 12 &&
          b[8] == 0x57 &&
          b[9] == 0x45 &&
          b[10] == 0x42 &&
          b[11] == 0x50);

  static Future<List<int>> _httpFetch(Uri url, int maxBytes) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final response = await (await client.getUrl(url))
          .close()
          .timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        throw StateError('HTTP ${response.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > maxBytes) {
          throw StateError('larger than ${maxBytes ~/ (1024 * 1024)} MB');
        }
      }
      return bytes;
    } finally {
      client.close(force: true);
    }
  }

  static bool isVideoContent(String url, String? kind) {
    final k = (kind ?? '').toLowerCase();
    if (k.contains('video')) return true;
    if (k.contains('image')) return false;
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return RegExp(r'\.(mp4|webm|mov|mkv|m4v|avi|wmv)$').hasMatch(path);
  }

  /// "Show selected content" outside hours: the picture or video is fetched
  /// when the setting arrives (not when the screen closes), kept on disk so
  /// it shows offline. Until it is on disk the result is `pending`; if it
  /// cannot be fetched the closed screen is black and the result `failed`.
  Future<({String status, String message})> _prepareOffHoursMedia(
      Map schedule) async {
    final off = schedule['off_hours'] is Map ? schedule['off_hours'] as Map : {};
    final type = '${schedule['type'] ?? ''}';
    final mode = '${off['mode'] ?? 'black_screen'}';
    final content = off['content'] is Map ? off['content'] as Map : null;
    final url = '${content?['url'] ?? ''}'.trim();
    final usesContent = type != 'always' && mode == 'content';
    if (!usesContent || url.isEmpty) {
      _offHoursMediaUrl = null;
      offHoursMediaPath = null;
      if (usesContent) {
        return (
          status: 'failed',
          message: 'No off-hours content was sent; the screen is black outside hours'
        );
      }
      return (
        status: 'applied',
        message: mode == 'display_off' && type != 'always'
            ? 'Turns the display off (SC_MONITORPOWER) outside hours once there has been no keyboard, mouse or touch input for 5 minutes; displays that ignore it show black'
            : ''
      );
    }
    if (url == _offHoursMediaUrl && offHoursMediaPath != null) {
      return (status: 'applied', message: '');
    }
    _offHoursMediaUrl = url;
    offHoursMediaPath = null;
    offHoursVideo = isVideoContent(url, content?['kind']?.toString());
    unawaited(_downloadOffHoursMedia(url));
    return (
      status: 'pending',
      message: 'Downloading the off-hours content'
    );
  }

  Future<void> _downloadOffHoursMedia(String url) async {
    try {
      final dir = Directory('${(await _dir()).path}\\off-hours');
      if (!await dir.exists()) await dir.create(recursive: true);
      final name = base64Url.encode(utf8.encode(url)).replaceAll('=', '');
      final file = File(
          '${dir.path}\\${name.length > 120 ? name.substring(name.length - 120) : name}');
      if (!await file.exists() || await file.length() == 0) {
        final bytes = await _fetch(Uri.parse(url), 500 * 1024 * 1024);
        final partial = File('${file.path}.part');
        await partial.writeAsBytes(bytes, flush: true);
        await partial.rename(file.path);
        // Older off-hours files are no longer needed.
        await for (final old in dir.list()) {
          if (old.path != file.path && old is File) {
            try {
              await old.delete();
            } catch (_) {}
          }
        }
      }
      if (_offHoursMediaUrl != url) return;
      offHoursMediaPath = file.path;
      _setScheduleResult('applied', '');
      notifyListeners();
    } catch (error) {
      if (_offHoursMediaUrl != url) return;
      await event?.call(
          'Off-hours content could not be downloaded: $error', 'warning');
      _setScheduleResult('failed',
          _short('Off-hours content could not be downloaded ($error); the screen is black outside hours'));
    }
  }

  void _setScheduleResult(String status, String message) {
    results['working_schedule'] = {
      'status': status,
      'message': message,
      'value': values['working_schedule'],
    };
    unawaited(_persist());
    unawaited(report?.call(acknowledgement));
  }

  /// Keeps the time-based settings in force; runs every 30 s and after
  /// every apply.
  Future<void> tick() async {
    if (_ticking || _closed) return;
    _ticking = true;
    try {
      final now = clock();
      await _tickWorkingHours(now);
      await _tickBrightness(now);
      await _tickVolumeTimeout(now);
      await _tickReboot(now);
      await _tickDownloadWindow();
    } catch (error) {
      await event?.call('Configuration schedule: $error', 'error');
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tickWorkingHours(DateTime now) async {
    final next = evaluateWorkingHours(values['working_schedule'], now);
    final changed = next != hours;
    hours = next;
    final displayOff = !next.open && next.mode == 'display_off';
    if (displayOff) {
      // Asked again on every tick, so a stray touch or a display that wakes
      // on its own does not stay on all night. But only once nobody has
      // used the keyboard, mouse or touch for [displayOffIdleGrace]: on a
      // PC someone is working at, the display went dark again within 30 s
      // of every wake and the PC could not be used. An unattended screen
      // has been idle far longer, so it still goes off at closing time.
      final idle = await device.idleTime();
      if (idle == null || idle >= displayOffIdleGrace) {
        await device.setDisplayPower(false);
      }
      _displayForcedOff = true;
    } else if (_displayForcedOff) {
      _displayForcedOff = false;
      await device.setDisplayPower(true);
    }
    if (changed) {
      notifyListeners();
      onWorkingHoursChanged?.call(next);
      await event?.call(
          next.open
              ? 'Working hours: open'
              : 'Working hours: closed (${next.mode})',
          'info');
    }
  }

  Future<void> _tickBrightness(DateTime now) async {
    final brightness = values['brightness'];
    if (brightness is! Map) return;
    final target = brightnessFor(brightness, now);
    if (target == null) {
      if (softwareBrightness != null) {
        softwareBrightness = null;
        notifyListeners();
      }
      return;
    }
    if (target != _lastBrightness) {
      await _setBrightness(target);
      _brightnessDriftSince = null;
      return;
    }
    // Manual mode: a change made on the device (only a built-in panel can
    // be changed outside the player) returns after the timeout.
    final timeout = num.tryParse('${brightness['timeout'] ?? 0}') ?? 0;
    if ('${brightness['mode'] ?? 'manual'}' == 'schedule' ||
        timeout <= 0 ||
        brightnessKind != 'backlight') {
      _brightnessDriftSince = null;
      return;
    }
    if (_lastBrightnessCheck != null &&
        now.difference(_lastBrightnessCheck!) < const Duration(seconds: 55)) {
      return;
    }
    _lastBrightnessCheck = now;
    final actual = await device.readBacklight();
    if (actual == null || (actual - target).abs() <= 1) {
      _brightnessDriftSince = null;
      return;
    }
    _brightnessDriftSince ??= now;
    if (now.difference(_brightnessDriftSince!) >=
        Duration(minutes: timeout.round())) {
      await event?.call(
          'Brightness was changed on the device; restoring $target%', 'info');
      await device.setBacklight(target);
      _brightnessDriftSince = null;
    }
  }

  Future<void> _tickVolumeTimeout(DateTime now) async {
    final target = configurationPercent(values['volume']);
    final timeout = num.tryParse('${values['volume_timeout'] ?? 0}') ?? 0;
    if (target == null || timeout <= 0) {
      _volumeDriftSince = null;
      return;
    }
    if (_lastVolumeCheck != null &&
        now.difference(_lastVolumeCheck!) < const Duration(seconds: 55)) {
      return;
    }
    _lastVolumeCheck = now;
    final actual = await device.readVolume();
    if (actual == null || (actual - target).abs() <= 1) {
      _volumeDriftSince = null;
      return;
    }
    _volumeDriftSince ??= now;
    if (now.difference(_volumeDriftSince!) >= Duration(minutes: timeout.round())) {
      await event?.call(
          'Volume was changed on the device; restoring $target%', 'info');
      await device.setVolume(target);
      _volumeDriftSince = null;
    }
  }

  Future<void> _tickReboot(DateTime now) async {
    if (!rebootDue(values['reboot'], now)) return;
    if (DateTime.now().difference(_startedAt) < minUptimeBeforeReboot) return;
    final prefs = await SharedPreferences.getInstance();
    final stamp = rebootStamp(now);
    if (prefs.getString(rebootPrefsKey) == stamp) return;
    await prefs.setString(rebootPrefsKey, stamp);
    await event?.call('Scheduled reboot', 'info');
    if (!await device.reboot()) {
      await event?.call(
          'Windows refused the scheduled reboot; restarting the player', 'warning');
      await device.restartApp();
    }
  }

  Future<void> _tickDownloadWindow() async {
    final allowed = await downloadBlockReason() == null;
    final was = _downloadsWereAllowed;
    _downloadsWereAllowed = allowed;
    if (was == false && allowed) {
      await event?.call('Downloads allowed again: fetching deferred content', 'info');
      onDownloadsAllowed?.call();
    }
  }

  /// Why new content may not be downloaded now (Connectivity: data saving,
  /// download schedule, Wi-Fi/wired only), or null when it may.
  Future<String?> downloadBlockReason() async {
    final policy = contentPolicy;
    if (policy == null) return null;
    final restriction = '${policy['download_restrictions'] ?? ''}';
    String? network;
    if (restriction == 'wifi' || restriction == 'wired') {
      final now = clock();
      if (_networkCheckedAt == null ||
          now.difference(_networkCheckedAt!) > const Duration(seconds: 60)) {
        _networkType = await device.networkType();
        _networkCheckedAt = now;
      }
      network = _networkType;
    }
    return downloadBlockReasonFor(policy, clock(), networkType: network);
  }

  void close() {
    _closed = true;
    _timer?.cancel();
  }
}
