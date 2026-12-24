import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:battery_plus/battery_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_phoenix/flutter_phoenix.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image/image.dart' as img;
import 'package:network_info_plus/network_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:system_info2/system_info2.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/models/intractivity_model.dart';
import 'package:digital_signage/models/play_list_model.dart';
import 'package:digital_signage/services/windows_configuration.dart';
import 'package:digital_signage/services/proof_screenshots.dart';
import 'package:digital_signage/services/remote_view_v2.dart';
import 'package:digital_signage/services/windows_remote_input.dart';
import 'package:digital_signage/utils/configuration_policy.dart' show holdPublishForDownloadPolicy;
import 'package:digital_signage/utils/cache_path_utils.dart';
import 'package:digital_signage/utils/connectivity_utils.dart';
import 'package:digital_signage/utils/debug_log.dart' as debug;
import 'package:digital_signage/view_models/interactivity_controller.dart';
import 'package:digital_signage/services/diagnostic_upload_service.dart';
import 'package:digital_signage/services/update_check_service.dart'
    show appBuildId, takePendingUpdateOutcome;
import 'package:digital_signage/utils/time_range_utils.dart';
import 'package:digital_signage/utils/test_device_identity.dart';
import 'package:digital_signage/utils/url_encoding_utils.dart';
import 'package:digital_signage/utils/globle_variable.dart';
import 'package:digital_signage/utils/windows_screen_capture.dart'
    as windows_capture;
import 'package:digital_signage/view_models/system_apply_settings_vm.dart';

import '../data/api_repository/api_repository.dart';
import '../services/kiosk_campaign.dart';
import '../services/content_resend.dart';
import '../services/content_pop.dart';
import '../services/play_rules.dart';
import '../services/pop_signing.dart';
import '../services/now_playing.dart';
import '../services/on_demand_state.dart';
import '../services/player_attributes.dart';
import '../services/app_sdk.dart';
import '../services/plugins.dart';
import '../utils/content_sync_ack.dart';
import '../utils/ad_frequency.dart';
import '../utils/restriction_rules.dart';
import '../services/mqtt_client_service.dart';
import '../utils/constants.dart';

// #region agent log
void _mqttAgentDebugLog(
  String location,
  String message,
  Map<String, dynamic> data,
  String hypothesisId, {
  String runId = 'webapp-solo-fix',
}) {
  try {
    final payload = jsonEncode({
      'sessionId': '25797a',
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'location': location,
      'message': message,
      'data': data,
      'hypothesisId': hypothesisId,
      'runId': runId,
    });
    File(r'D:\digital-signage-flutter\debug-25797a.log')
        .writeAsStringSync('$payload\n', mode: FileMode.append);
  } catch (_) {}
}
// #endregion

enum MqttState {
  initial,
  success,
  failure,
  noContent,
  campaignScreen,
  connectionScreen,
  noInternet,
  downloading,
  pairedScreen,
  playlistScreen,
  // PLAYER_STOP_REASON_CONTRACT: paired:false + action:"action_stop_player"
  // on a player/connection/ response. Distinct from pairedScreen (a
  // genuinely never-paired device) -- this player IS paired, just
  // temporarily stopped by the backend (licence/subscription/account
  // issue), so it must keep its cache and pairing state exactly as-is and
  // just stop showing content until the next poll comes back paired again.
  playerStopped,
}

/// What a `paired: true` answer from `player/connection` does.
///
/// - Stopped (PLAYER_STOP_REASON_CONTRACT): "there is no separate resume
///   message... the poll is the entire mechanism", so the screen resumes
///   from the campaign/playlist it kept, and reporting starts.
/// - First pairing handshake: drops to noContent and reporting starts.
/// - Already showing or downloading content: the screen is left alone (a
///   redundant confirmation must not blank it), but reporting still starts
///   when it is not running. After an app restart the retained campaign
///   usually arrives before this answer, and the heartbeat (the 30-second
///   `online` beat, player_details, resource usage) then never started:
///   a playing screen sent nothing until the next restart.
@visibleForTesting
({bool startReporting, MqttState state}) pairedConfirmationPlan(
  MqttState current, {
  required bool reporting,
  required bool hasCampaign,
  required bool hasPlaylist,
}) {
  if (current == MqttState.playerStopped) {
    return (
      startReporting: true,
      state: hasCampaign
          ? MqttState.campaignScreen
          : hasPlaylist
              ? MqttState.playlistScreen
              : MqttState.noContent,
    );
  }
  if (current != MqttState.campaignScreen &&
      current != MqttState.playlistScreen &&
      current != MqttState.downloading) {
    return (startReporting: true, state: MqttState.noContent);
  }
  return (startReporting: !reporting, state: current);
}

/// Whether a change in the OS network reading restarts playback from the
/// stored campaign/playlist.
///
/// Before, both losing and getting back the network re-read the stored
/// content and started it again from the first item, so every network blip
/// restarted whatever was on screen. A screen already playing its content now
/// plays on (offline it plays from the device's copies; MQTT reconnects by
/// itself and anything published meanwhile arrives then). A stopped screen
/// stays stopped: only the `player/connection` poll resumes it. Every other
/// state (first start, offline boot, download in progress, no-network page)
/// is restored as before.
@visibleForTesting
bool connectivityChangeRestartsPlayback(MqttState current) =>
    current != MqttState.campaignScreen &&
    current != MqttState.playlistScreen &&
    current != MqttState.playerStopped;

class MqttViewModel extends ChangeNotifier {
  final MqttClientService _mqttClientService;
  final DeviceSettingsViewModel deviceSettings = DeviceSettingsViewModel();

  MqttState _state = MqttState.initial;
  Map<String, dynamic> devicesinfo = deviceInfoMap;

  Map<String, dynamic>? _deviceInfo;
  List<dynamic> _mediaList = [];

  Map<String, dynamic>? get deviceInfo => _deviceInfo;
  static const _channel = MethodChannel('com.example/device_info');
  static const platform = MethodChannel('com.example/network');
  List<dynamic> get mediaList => _mediaList;
  MqttState get state => _state;
  String _topic = "";
  String get topic => _topic;
  String get playerCode => _topic;

  // PLAYER_STOP_REASON_CONTRACT: the backend's stopReason() value from the
  // most recent action_stop_player response (licence_removed, org_expired,
  // demo_expired, org_inactive, org_suspended, or an older/unrecognised
  // value -- see PlayerStoppedView for how each is rendered). Null when not
  // currently stopped.
  String? _stopReason;
  String? get stopReason => _stopReason;

  PlayListModel? _playListModel;

  PlayListModel? get playListModel => _playListModel;

  CampaignModel? _campaignModel;

  CampaignModel? get campaignModel => _campaignModel;

  /// Interactivity (CMS "Triggers"): conditions, gate and the content to
  /// show. See InteractivityController.
  late final InteractivityController interactivity = InteractivityController(
    checkRestrictions: checkRestrictions,
    localizeMedia: _localizeInteractivityMedia,
    onChanged: notifyListeners,
    log: (message) => debug.debugLog('Interactivity', message),
  );

  Map<String, String?> macAddresses = {
    'wlan0': null,
    'eth0': null,
  };
  Map<String, dynamic> storedJsonObj = {};
  Future<void> _loadStoredJsonObj() async {
    SharedPreferences prefs = await SharedPreferences.getInstance();

    String? jsonString = prefs.getString('jsonObj');

    if (jsonString != null) {
      print('Retrieved JSON from SharedPreferences: $jsonString');
      storedJsonObj = jsonDecode(jsonString);
      print('Loaded JSON Object: $storedJsonObj');
      notifyListeners();
    } else {
      print('No JSON Object found in SharedPreferences.');
    }
  }

  bool? storeState;
  Future<void> getStoredState() async {
    final prefs = await SharedPreferences.getInstance();

    // Retrieve the 'storeState' value
    storeState = prefs.getBool('storeState');

    if (storeState != null) {
      debugPrint("Stored State: $storeState");
      // Use the value as needed
    } else {
      debugPrint("No 'storeState' value found.");
    }
  }

  Future<Map<String, dynamic>?> retrieveStoredResponse() async {
    SharedPreferences prefs = await SharedPreferences.getInstance();
    String? jsonString = prefs.getString('apiResponse');

    if (jsonString != null) {
      final jsonResponse = jsonDecode(jsonString) as Map<String, dynamic>;
      print('Retrieved stored response: $jsonResponse');
      _topic = jsonResponse["player_code"] ?? "";
      _captureRestrictionContext(jsonResponse);
      debugPrint("This is the response from the$topic API: $jsonResponse");
      if (_topic.isNotEmpty) {
        globleTopic = _topic;
      }
      return jsonResponse;
    } else {
      print('No stored response found.');
      return null;
    }
  }

  Future<void> loadDeviceInfoFromSharedPreferences() async {
    // Real device stats get freshly (re-)collected by
    // getSystemDataForWindows/getDeviceInfoAndroid/etc. within a couple
    // seconds of every single launch, on every platform -- so there was
    // never a good reason to seed the live map from an old disk-cached copy
    // in the first place. Doing so actively caused two different bugs on
    // top of each other:
    //
    // 1. This used to REASSIGN the `deviceInfoMap` variable to a brand new
    //    object (`deviceInfoMap = Map.from(...)`). `devicesinfo` (what
    //    every population/publish call in this file actually reads and
    //    writes) was bound to the *original* object at construction time
    //    and doesn't follow that reassignment -- from that point on the two
    //    names silently pointed at two different maps for the rest of the
    //    app's lifetime, and every write to devicesinfo (manufacturer, app
    //    version, everything) was landing on an object nothing ever
    //    published again.
    // 2. Fixing #1 by clearing-and-merging into the existing object instead
    //    (so the two names can't diverge) turned out to just be a
    //    differently-shaped version of the same problem: whatever had
    //    *already* been written into devicesinfo by a fast-completing async
    //    call (e.g. _populateAppVersion, which can finish before this does)
    //    got wiped by the clear() and was never restored, since nothing
    //    re-sets those fields a second time. Observed in a real debug log:
    //    player_version and the static "action" field vanishing from every
    //    published payload after being confirmed set moments earlier, and a
    //    network_name of literally "Loading..." (a value nothing in the
    //    current codebase even writes) resurfacing from a disk cache that
    //    predates this field existing.
    //
    // Don't load stale device details into the live map. Pairing and content
    // preferences must remain intact; _monitorConnectivity clears them only
    // when the build environment changes.
  }

  // Diagnostic-only file logger. print()/debugPrint() are invisible on a
  // release-mode Windows build (Flutter Windows builds as a GUI-subsystem
  // exe, so stdout isn't attached to a console even when launched from
  // one, whether double-clicked or run via `.\exe` in a terminal) -- this
  // writes straight to a file next to the exe so it's readable afterward
  // regardless of how the app was launched. Funnels through debug_log.dart's
  // shared write queue -- see that file for why (concurrent unsynchronized
  // writes from multiple classes were corrupting/dropping each other).
  Future<void> _debugLog(String message) =>
      debug.debugLog('MqttViewModel', message);

  MqttViewModel(this._mqttClientService) {
    _debugLog('=== MqttViewModel constructed (app launched) ===');
    _mqttClientService.receivedMessageNotifier.addListener(_updateMessage);
    _mqttClientService.onMessageReceived = _handleIncomingMessage;
    _mqttClientService.onBackOnline = _reannouncePlaying;
    _wireKioskCampaigns();
    // Content proof of play (content reports): queued plays go out every
    // 5 minutes and on every reconnect, under this screen's player code.
    ContentProofOfPlay.instance.playerCode = () => _topic;
    ContentProofOfPlay.instance.start();
    // A lost or restored reporting key is said in the CMS's Device Events.
    PopKey.instance.deviceLog = (message, type) {
      if (topic.isEmpty) return;
      _mqttClientService.publish(
          topic,
          jsonEncode({
            'action': 'player_logs',
            'log': message,
            'type': type,
            'date_time': DateTime.now().toIso8601String(),
          }));
    };
    // Nothing is counted while the window is minimised.
    WindowVisibility.instance.start();
    unawaited(PlayerAttributes.instance.load());
    unawaited(_restoreContentUpdateInterval());
    unawaited(AdPlayCounter.instance.load());
    _wireAppSdk();
    _wireConfiguration();

    fetchAllInfo();
    _populateAppVersion();
    _initializeBasedOnPlatform();
    _monitorConnectivity();
  }

  // ---- Player Configuration (Windows) ------------------------------------
  // WindowsConfiguration applies every Configuration key for real, keeps the
  // time-based ones in force and answers each revision with
  // settings_applied. See docs/WINDOWS_CMS_PARITY_DECISIONS.md.
  WindowsConfiguration get _config => WindowsConfiguration.instance;

  /// A publish held back by the download policy (Connectivity: download
  /// schedule, Wi-Fi/wired only, data saving). The screen keeps playing what
  /// it has until downloads are allowed again.
  Map<String, dynamic>? _deferredContent;
  static const _deferredContentKey = 'windows_deferred_content';

  void _wireConfiguration() {
    if (!Platform.isWindows) return;
    final config = _config;
    config.event = (message, type) async => _publishConfigLog(message, type);
    config.report = (ack) async => _publishSettingsAck(ack);
    config.onDownloadsAllowed = () => unawaited(_releaseDeferredContent());
    config.onWorkingHoursChanged = (state) {
      // Closed: a trigger on screen ends with the rest of playback.
      if (!state.open) interactivity.stopForClosedHours();
      notifyListeners();
    };
    interactivity.closedForHours = () => !config.working;
    // Connectivity > data saving mode: CMS log lines go out every 15 minutes.
    _mqttClientService.dataSaving = () => config.dataSaving;
    final shots = ProofScreenshots.instance
      ..playerCode = (() => _topic)
      ..capture = windows_capture.captureWindowsDesktop
      ..allowed = (() =>
          storeState == true &&
          _state != MqttState.playerStopped &&
          _state != MqttState.pairedScreen);
    unawaited(shots.start());
    unawaited(_startRemoteViewV2());
    deviceInfoMap['capabilities'] = config.capabilities;
    unawaited(config.start().then((_) async {
      deviceInfoMap['capabilities'] = config.capabilities;
      try {
        final stored = (await SharedPreferences.getInstance())
            .getString(_deferredContentKey);
        if (stored != null) {
          _deferredContent = jsonDecode(stored) as Map<String, dynamic>;
        }
      } catch (_) {}
    }).catchError((Object error) {
      _debugLog('configuration start failed: $error');
    }));
  }

  /// Remote View v2 (CMS Remote View tab). See RemoteViewV2.
  RemoteViewV2? _remoteV2;

  Future<void> _startRemoteViewV2() async {
    try {
      final base = await getApplicationSupportDirectory();
      final remote = RemoteViewV2(
        directory: Directory('${base.path}${Platform.pathSeparator}remote-v2'),
        input: WindowsRemoteInput(_config.device,
            kioskBack: () =>
                kioskCovering && KioskCampaignService.instance.requestBack()),
        protect: dpapiProtect,
        unprotect: dpapiUnprotect,
      )
        ..publish = ((suffix, payload, retained) {
          if (_topic.isEmpty || !_mqttClientService.isConnected) return;
          _mqttClientService.publish('$_topic/$suffix', payload,
              retain: retained);
        })
        ..capture = captureRemoteFrame
        // Paired only: an unpaired screen never announces or obeys.
        ..allowed = (() => remoteViewAllowedFor(
              paired: storeState,
              code: _topic,
              connected: _mqttClientService.isConnected,
              stoppedOrPairing: _state == MqttState.playerStopped ||
                  _state == MqttState.pairedScreen,
            ))
        ..onBack = (() => KioskCampaignService.instance.requestBack())
        ..event = ((message, type) async => _publishConfigLog(message, type));
      await remote.load();
      _remoteV2 = remote;
      _mqttClientService.onRemoteV2Command = (payload, retained) {
        remote.playerCode = _topic;
        unawaited(remote.receive(payload, retained: retained));
      };
      remote.start();
      _announceRemoteViewV2();
    } catch (error) {
      _debugLog('remote view v2 unavailable: $error');
    }
  }

  /// The retained device identity on `{code}/remote/v2/hello`: at pairing
  /// and with every heartbeat, so a broker restart never loses it.
  void _announceRemoteViewV2() {
    final remote = _remoteV2;
    if (remote == null || _topic.isEmpty) return;
    remote.playerCode = _topic;
    remote.announce();
  }

  double? _reportedLat, _reportedLng;

  /// player_state (mqtt-player.handler handlePlayerState): the device's own
  /// position, re-sent only when it changes. Only latitude/longitude are read.
  void _publishPlayerState(double lat, double lng) {
    if (!Platform.isWindows) return;
    if (_reportedLat == lat && _reportedLng == lng) return;
    if (_topic.isEmpty || !_mqttClientService.isConnected) return;
    if (lat.abs() > 90 || lng.abs() > 180 || (lat == 0 && lng == 0)) return;
    _reportedLat = lat;
    _reportedLng = lng;
    _mqttClientService.publish(
        _topic,
        jsonEncode({
          'action': 'player_state',
          'sender': 'windows',
          'latitude': lat,
          'longitude': lng,
        }),
        retain: false);
  }

  void _publishConfigLog(String message, String type) {
    _debugLog('configuration: $message');
    if (_topic.isEmpty || !_mqttClientService.isConnected) return;
    _mqttClientService.publish(
        _topic,
        jsonEncode({
          'action': 'player_logs',
          'log': message,
          'type': type,
          'date_time': DateTime.now().toIso8601String(),
        }),
        retain: false);
  }

  /// settings_applied (mqtt-player.handler -> recordConfigurationResult):
  /// QoS 1, never retained. The backend keeps it only for revision >= 1.
  void _publishSettingsAck(Map<String, dynamic> ack) {
    if (_topic.isEmpty || !_mqttClientService.isConnected) return;
    if (((ack['revision'] as num?) ?? 0) < 1) return;
    _mqttClientService.publishSyncAck(_topic, jsonEncode(ack));
  }

  /// Applies a settings document and answers it. [onlyIfChanged] keeps the
  /// 60 s status poll from re-sending an unchanged answer.
  Future<void> _applyConfiguration(Map<String, dynamic> settings,
      {String? registrationScope, bool onlyIfChanged = false}) async {
    final before = jsonEncode(_config.acknowledgement);
    final ack = await _config.apply(settings,
        registrationScope: registrationScope);
    deviceInfoMap['capabilities'] = _config.capabilities;
    if (!onlyIfChanged || jsonEncode(ack) != before) _publishSettingsAck(ack);
  }

  /// The CMS player record this pairing belongs to; a new one (re-pairing,
  /// transfer) restarts the settings revision count.
  String? _registrationScopeOf(Map<String, dynamic> response) {
    final data = response['data'];
    final id = data is Map ? data['id']?.toString() : null;
    return id == null || id.isEmpty ? null : '$baseurl|$id';
  }

  Future<void> _applyConnectionSettings(Map<String, dynamic> response,
      {bool onlyIfChanged = false}) async {
    if (!Platform.isWindows) return;
    if (response['paired'] != true || response['settings'] is! Map) return;
    try {
      await _applyConfiguration(
          Map<String, dynamic>.from(response['settings'] as Map),
          registrationScope: _registrationScopeOf(response),
          onlyIfChanged: onlyIfChanged);
    } catch (error) {
      _debugLog('applying player/connection settings failed: $error');
    }
  }

  /// Every file a publish_campaign needs is already in the media cache.
  Future<bool> _allMediaCached(Map<String, dynamic> jsonObj) async {
    if (jsonObj['action'] != 'publish_campaign') return false;
    try {
      final model = normalizeCampaignResponse(
          campaignModelFromJson(jsonEncode(jsonObj)), jsonObj);
      final campaigns = model.data?.playerCampaigns ?? const <Campaign>[];
      for (final media in _collectCampaignMediaItemsForDownload(campaigns)) {
        final url = _downloadSourceUrl(media)?.trim() ?? '';
        if (!url.startsWith('http://') && !url.startsWith('https://')) continue;
        if (!await File(await _cacheFilePathFor(url)).exists()) return false;
      }
      return true;
    } catch (error) {
      _debugLog('download policy: could not inspect the publish ($error)');
      return false;
    }
  }

  Future<void> _releaseDeferredContent() async {
    final deferred = _deferredContent;
    if (deferred == null) return;
    if (await _config.downloadBlockReason() != null) return;
    _deferredContent = null;
    await (await SharedPreferences.getInstance()).remove(_deferredContentKey);
    _debugLog('download policy allows downloads again: applying held content');
    await _applyIncomingMessage(deferred);
  }

  /// Kiosk campaigns ({playerCode}/kiosk) own the screen while they show:
  /// triggers wait (a Local API trigger set to play on top still shows above
  /// the kiosk), and one playing full screen ends when the kiosk starts.
  void _wireKioskCampaigns() {
    final kiosk = KioskCampaignService.instance;
    _mqttClientService.onKioskMessageReceived =
        (payload) => unawaited(kiosk.handleMessage(payload));
    interactivity.kioskCovering = () => kioskCovering;
    interactivity.warn = (message) {
      if (topic.isEmpty) return;
      _mqttClientService.publish(
          topic,
          jsonEncode({
            'action': 'player_logs',
            'log': message,
            'type': 'warning',
            'date_time': DateTime.now().toIso8601String(),
          }));
    };
    kiosk.addListener(_onKioskChanged);
  }

  void _onKioskChanged() {
    if (kioskCovering) interactivity.yieldToKiosk();
  }

  /// True while a kiosk campaign covers signage (never on the pairing or
  /// stopped screens).
  bool get kioskCovering =>
      KioskCampaignService.instance.showing &&
      _state != MqttState.playerStopped &&
      _state != MqttState.pairedScreen;

  // Field name and "Version: x.y.z" format match the working Android
  // player's PlayerInformation.getPlayerVersion() exactly -- the backend
  // reads player_version, not app_version.
  Future<void> _populateAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      devicesinfo["player_version"] = "Version: ${info.version}";
      // The CI run number this binary was built from ("v137"), published as
      // its own field.
      //
      // player_version is read from pubspec.yaml and is therefore ALWAYS
      // "Version: 1.0.0" -- it does not change between builds, so the CMS
      // has had no way to tell which build any device is actually running.
      // Verifying a rollout meant reading a log file on each machine one at
      // a time, and "is this device updated?" was unanswerable from the
      // dashboard.
      //
      // Deliberately a separate key rather than folded into player_version:
      // that field's "Version: x.y.z" shape is matched to the Android
      // player and the backend already reads it, so changing its format
      // risks breaking something that parses it.
      devicesinfo["build_id"] = appBuildId;
      notifyListeners();
      _debugLog('_populateAppVersion OK: player_version="Version: ${info.version}" '
          'build_id="$appBuildId"');
    } catch (e) {
      debugPrint("Failed to read app version: $e");
      _debugLog('_populateAppVersion FAILED: $e');
    }
  }

  /// Legacy remote view v1 frame (a plain JPEG to {code}/remote). No longer
  /// called: remote view and the CMS preview use RemoteViewV2's sealed frames.
  Future<void> captureAndSendScreenshot(String topic) async {
    try {
      Uint8List? imageBytes;

      // Real OS-level capture, reflecting the actual desktop -- other
      // windows, the taskbar, whatever press_home's MinimizeAll() actually
      // did -- none of which RenderRepaintBoundary below can ever see,
      // since it only captures this Flutter app's own render tree. Falls
      // through to that if GDI capture fails for any reason (e.g. running
      // on a platform/session without a desktop DC available).
      if (Platform.isWindows) {
        try {
          final desktop = windows_capture.captureWindowsDesktop();
          if (desktop != null) {
            imageBytes = Uint8List.fromList(img.encodePng(desktop));
            _debugLog(
                'captureAndSendScreenshot: captured via Windows GDI, ${desktop.width}x${desktop.height}');
          } else {
            _debugLog(
                'captureAndSendScreenshot: Windows GDI capture returned null, falling back to RenderRepaintBoundary');
          }
        } catch (error, st) {
          _debugLog(
              'captureAndSendScreenshot: Windows GDI capture threw, falling back to RenderRepaintBoundary -- $error\n$st');
        }
      }

      if (imageBytes == null) {
        RenderRepaintBoundary boundary = boundaryKey.currentContext!
            .findRenderObject() as RenderRepaintBoundary;

        if (boundary.debugNeedsPaint) {
          debugPrint("Widget not rendered yet. Waiting for rendering...");
          await Future.delayed(const Duration(milliseconds: 100));
        }

        // The working Android player captures Remote View screenshots at
        // full native screen resolution with JPEG quality 80
        // (ScreenCaptureManager.convertBitmapToBase64) and sends that
        // uncapped -- our previous pixelRatio: 0.5 plus a 400px-wide
        // quality-40 JPEG recompression was far below that, which is what
        // made Remote View look "very bad".
        final image = await boundary.toImage(pixelRatio: 1.0);

        final ByteData? byteData =
            await image.toByteData(format: ImageByteFormat.png);
        if (byteData == null) {
          debugPrint("Failed to capture screenshot: ByteData is null.");
          _debugLog('captureAndSendScreenshot: FAILED -- byteData is null');
          return;
        }
        imageBytes = byteData.buffer.asUint8List();
      }

      debugPrint("Original image size: ${imageBytes.length}");

      // Compress the image further
      final compressedImageBytes = await _compressImage(imageBytes);
      debugPrint("Compressed image size: ${compressedImageBytes.length}");

      // Convert to Base64 string
      final base64String = base64Encode(compressedImageBytes);

      // Remote View reads this from <topic>/remote as a single JSON
      // message with an img_url field -- this used to publish two
      // unrelated messages (a metadata blob, then raw base64 bytes with
      // no JSON wrapper) to the plain topic instead, which the backend
      // had no way to parse as a screenshot at all. Match the working
      // Android player's exact contract.
      Map<String, dynamic> sendLog = {
        "action": "image",
        "img_url": base64String,
        // captureAndSendScreenshot runs on every platform, so tag the real OS
        // rather than always claiming "windows".
        "sender": Platform.operatingSystem,
      };

      _mqttClientService.publish('$topic/remote', jsonEncode(sendLog));
      _debugLog(
          'captureAndSendScreenshot: published to $topic/remote, ${compressedImageBytes.length} bytes');
    } catch (error, st) {
      debugPrint("Error capturing or sending screenshot: $error");
      _debugLog('captureAndSendScreenshot: FAILED -- $error\n$st');
    }
  }

  Future<Uint8List> _compressImage(Uint8List imageBytes) async {
    // flutter_image_compress has no Windows platform implementation --
    // calling compressWithList() there throws MissingPluginException on
    // every single call, which captureAndSendScreenshot's catch block was
    // silently swallowing (only debugPrint, invisible in a release Windows
    // exe). That meant Remote View screenshots never actually got published
    // on Windows at all. Use the pure-Dart `image` package there instead --
    // no native plugin, so it works the same on every platform.
    if (Platform.isWindows) {
      final decoded = img.decodePng(imageBytes);
      if (decoded == null) return imageBytes;
      // Match Android's ScreenCaptureManager.convertBitmapToBase64: quality
      // 80, no forced downscale. A 4K signage display is a lot wider than a
      // phone screen though, so still cap at 1280px wide to keep the MQTT
      // payload reasonable -- 400px/quality 40 (previous values) was what
      // made this look "very bad".
      final resized = decoded.width > 1280
          ? img.copyResize(decoded, width: 1280)
          : decoded;
      _debugLog(
          'captureAndSendScreenshot: compressed via image pkg, ${resized.width}x${resized.height}');
      return Uint8List.fromList(img.encodeJpg(resized, quality: 80));
    }

    // Compress the image further by lowering quality and size
    final compressedBytes = await FlutterImageCompress.compressWithList(
      imageBytes,
      minWidth: 400,
      minHeight: 300,
      quality: 5,
      format: CompressFormat.jpeg,
    );
    return compressedBytes;
  }

  // Monitor connectivity changes and reinitialize MQTT on connection recovery
  Future<void> _monitorConnectivity() async {
    // Wipe SharedPreferences when the build environment switches (e.g.
    // production ZIP installed over staging), otherwise the old player code
    // bleeds into the new build and the player can't pair correctly.
    final prefsCheck = await SharedPreferences.getInstance();
    final storedEnv = prefsCheck.getString('app_environment') ?? '';
    if (storedEnv.isNotEmpty && storedEnv != appEnvironment) {
      await prefsCheck.clear();
      debugPrint(
          '[Env] SharedPreferences cleared: environment changed '
          'from $storedEnv → $appEnvironment');
    }
    await prefsCheck.setString('app_environment', appEnvironment);

    await _loadStoredJsonObj();
    await _restoreInteractivity();
    await getStoredState();
    await retrieveStoredResponse();
    await loadDeviceInfoFromSharedPreferences();
    // Was InternetConnectionChecker().onStatusChange (probed third-party DNS-
    // resolver IPs), then briefly a raw TCP connect to this app's own
    // backend host:port -- neither fixed the repeated "connected via
    // Ethernet, still says no network" reports. Checked how
    // signagex-player-android (which works correctly over Ethernet on the
    // same networks) actually decides this: it never probes any external
    // host at all, it asks the OS directly (ConnectivityManager/
    // NetworkCapabilities.NET_CAPABILITY_INTERNET on the active network) and
    // treats every transport identically. See connectivity_utils.dart's own
    // doc comment for the full history. This mirrors that exactly.
    // W17: drain any proof-of-play reports that failed to send earlier --
    // once at startup (in case the app was closed/crashed with reports still
    // queued) and again every time the stream below reports connectivity
    // restored.
    unawaited(retryQueuedAdProofOfPlay());

    // If the watchdog recorded that the previous run exited abnormally, hand
    // over that run's log now. This is the upload that matters: it arrives
    // without anyone noticing there was a crash, and it carries the log of
    // the run that actually died. Done here because _topic/globleTopic have
    // just been restored above, and the backend files uploads by player
    // code. Unawaited -- diagnostics must never delay startup.
    unawaited(_reportPreviousCrashWhenIdentityReady());
    unawaited(_reportUpdateOutcome());

    osNetworkConnectivityStream().listen((hasConnection) async {
      // Confirmed real-world symptom this is meant to catch: a
      // publish_campaign message can be received and parsed correctly, but
      // the actual screen doesn't switch to it for several minutes -- with
      // zero prior evidence of whether this connectivity listener is
      // repeatedly firing and re-entering this branch during that window
      // (which would race against/override the state _startDownloadingFor*
      // just set). storedJsonObj["action"] and _state show exactly what
      // this listener would do if it fires again right now.
      _debugLog(
          'osNetworkConnectivityStream: hasConnection=$hasConnection '
          'storedJsonObjAction=${storedJsonObj["action"]} currentState=$_state');

      final hasStoredContent = storedJsonObj["action"] == "publish_playlist" ||
          storedJsonObj["action"] == "publish_campaign";
      final leaveScreen =
          hasStoredContent && !connectivityChangeRestartsPlayback(_state);

      if (hasConnection) {
        unawaited(retryQueuedAdProofOfPlay());
        print("this is data $storedJsonObj");

        if (storedJsonObj["action"] == "publish_playlist") {
          await _tryConnect('publish_playlist');

          if (_topic.isNotEmpty) {
            subsibeMessage(_topic);
          }
          if (globleTopic.isNotEmpty) {
            publishMessage(globleTopic, jsonEncode(deviceInfoMap));
          }
          if (leaveScreen) {
            _debugLog('network back: playback left alone ($_state)');
            return;
          }
          _playListModel = playListModelFromJson(jsonEncode(storedJsonObj));
          // W14: see the matching comment at the main publish_playlist
          // handler -- a restored playlist can be shorter than whatever
          // _currentIndex was left pointing at.
          _currentIndex = 0;
          _timer?.cancel();

          // W07 follow-up: _startDownloadingForPlaylist() already iterates
          // every playlist/media item itself -- calling it again per media
          // item here queued one full redundant download pass per item
          // (confirmed: an N-item playlist launched N complete passes, with
          // only the last one's generation actually allowed to commit final
          // state). One call is enough, same as the campaign path below.
          final hasPlaylistMedia = _playListModel!.data.playlist.any(
            (playlist) => playlist.media?.isNotEmpty ?? false,
          );
          if (hasPlaylistMedia) {
            _startDownloadingForPlaylist();
          }
        } else if (storedJsonObj["action"] == "publish_campaign") {
          await _tryConnect('publish_campaign');

          if (_topic.isNotEmpty) {
            subsibeMessage(_topic);
          }
          if (globleTopic.isNotEmpty) {
            publishMessage(globleTopic, jsonEncode(deviceInfoMap));
          }
          if (leaveScreen) {
            _debugLog('network back: playback left alone ($_state)');
            return;
          }
          _campaignModel = normalizeCampaignResponse(
            campaignModelFromJson(jsonEncode(storedJsonObj)),
            storedJsonObj,
          );
          _adoptPlayerTagsFromCampaigns(
              _campaignModel?.data?.playerCampaigns);
          _selectCompositionCampaignIndexIfPresent();

          print(_mediaList);
          // W07 follow-up: same redundant-call issue as the playlist branch
          // above -- _startDownloadingForCampaign() already walks every
          // campaign/zone/media item itself.
          if ((_campaignModel?.data?.playerCampaigns ?? []).isNotEmpty) {
            _startDownloadingForCampaign();
          }
        } else {
          print("elssssssssssssssssssssse caseeeeeee}");
          _mqttConnection();
        }
      } else {
        if (leaveScreen) {
          _debugLog(
              'network lost: playing on with the content on the screen ($_state)');
          return;
        }
        if (storedJsonObj["action"] == "publish_playlist") {
          _playListModel = playListModelFromJson(jsonEncode(storedJsonObj));
          // W14: see the matching comment at the main publish_playlist
          // handler -- a restored playlist can be shorter than whatever
          // _currentIndex was left pointing at.
          _currentIndex = 0;
          _timer?.cancel();
          print(_mediaList);
          {
            final hasPlaylistMedia = _playListModel!.data.playlist.any(
              (playlist) => playlist.media?.isNotEmpty ?? false,
            );
            if (hasPlaylistMedia) {
              _startDownloadingForPlaylist();
            }
          }
        } else if (storedJsonObj["action"] == "publish_campaign") {
          _campaignModel = normalizeCampaignResponse(
            campaignModelFromJson(jsonEncode(storedJsonObj)),
            storedJsonObj,
          );
          _adoptPlayerTagsFromCampaigns(
              _campaignModel?.data?.playerCampaigns);
          _selectCompositionCampaignIndexIfPresent();

          if ((_campaignModel?.data?.playerCampaigns ?? []).isNotEmpty) {
            _startDownloadingForCampaign();
          }
        } else {
          // Reproduced in Windows Sandbox (which connects through a Hyper-V
          // virtual NIC that Windows presents as Ethernet): the sandbox has
          // genuinely working internet, yet the player sat on the
          // no-network screen forever. This branch is why -- with no stored
          // content to restore, a false "disconnected" reading went straight
          // to MqttState.noInternet and never attempted a single network
          // call, so nothing could ever disprove it or recover.
          //
          // The OS connectivity signal is authoritative on Android (which is
          // why the reference player can gate on it), but demonstrably is
          // NOT on Windows: Network List Manager -- what connectivity_plus
          // reads -- classifies some adapters (Hyper-V/virtual NICs, and
          // evidently whatever the office Ethernet setup presents) as having
          // no internet even while HTTP and MQTT to the real backend work
          // fine. Treating that reading as proof is what produced every
          // "works on Wi-Fi, dead on Ethernet" report.
          //
          // So the signal is now advisory: it still triggers a connection
          // ATTEMPT, but only the attempt itself decides the outcome.
          // _mqttConnection() already sets noInternet in its own catch if
          // the connection genuinely fails, so a real outage still lands on
          // the same screen -- the difference is that it's now decided by an
          // actual failed network call rather than by an OS flag that can be
          // wrong.
          _debugLog(
              'connectivity reported disconnected and there is no stored '
              'content -- attempting to connect anyway rather than trusting '
              'the OS flag (see Windows Sandbox/Ethernet false-negative)');
          await _mqttConnection();
        }
      }
    });
  }

  Future<void> checkAndRequestPermissions() async {
    final status = await Permission.location.status;
    if (!status.isGranted) {
      await Permission.location.request();
    }
  }

  Future<void> fetchNetworkInfo() async {
    final NetworkInfo networkInfo = NetworkInfo();

    try {
      // Fetch network information
      final networkName = await networkInfo.getWifiName();
      final ipAddress = await networkInfo.getWifiIP();
      devicesinfo["last_ip_address"] = ipAddress;

      // Windows' underlying WinRT connectivity API reports the network
      // profile as the literal placeholder string "Loading..." while it is
      // still resolving the real SSID -- this is not ours, network_info_plus
      // just surfaces it verbatim. Publishing that placeholder makes the
      // dashboard show "Loading..." forever, so only overwrite the last-known
      // good name once a real (non-placeholder) name comes back; a transient
      // placeholder reading no longer clobbers a value we already had.
      var cleanName = (networkName ?? "").trim();
      if (cleanName.startsWith('"') && cleanName.endsWith('"') && cleanName.length > 1) {
        cleanName = cleanName.substring(1, cleanName.length - 1);
      }
      final isPlaceholder = cleanName.isEmpty ||
          cleanName.toLowerCase() == "loading..." ||
          cleanName.toLowerCase() == "loading" ||
          cleanName.toLowerCase() == "identifying...";
      if (!isPlaceholder) {
        devicesinfo["network_name"] = cleanName;
      } else if ((devicesinfo["network_name"] as String? ?? "").isEmpty) {
        devicesinfo["network_name"] = cleanName;
      }

      print('Network Name (SSID): $networkName');
      print('IP Address: $ipAddress');
    } catch (e) {
      print('Failed to get network info: ${e.toString()}');
    }
  }

  Future<void> fetchBatteryInfo() async {
    final Battery battery = Battery();

    try {
      // Fetch battery information
      final batteryLevel = await battery.batteryLevel;
      print(batteryLevel);
    } catch (e) {
      print('Failed to get battery level: ${e.toString()}');
    }
  }

  String uniqueid = "";
  Future<String> getDeviceID() async {
    final result = await Process.run('powershell', [
      '-Command',
      'Get-WmiObject -Class Win32_ComputerSystemProduct | Select-Object -ExpandProperty UUID'
    ]);

    if (result.exitCode != 0) {
      return 'Error: ${result.stderr}';
    }

    // A local test build may carry its own identity (never set in release).
    return selectDeviceIdentity(result.stdout.trim());
  }

  Future<void> fetchSystemInfo() async {
    try {
      // Common System Information
      final kernelArchitecture = SysInfo.kernelArchitecture.toString();
      print('Kernel Architecture: $kernelArchitecture');

      final kernelBitness = SysInfo.kernelBitness;
      print('Kernel Bitness: $kernelBitness');

      final kernelName = SysInfo.kernelName;
      print('Kernel Name: $kernelName');

      final kernelVersion = SysInfo.kernelVersion;
      print('Kernel Version: $kernelVersion');
      devicesinfo["android_version"] = kernelVersion;
      final operatingSystemName = SysInfo.operatingSystemName;
      print('Operating System Name: $operatingSystemName');

      final operatingSystemVersion = SysInfo.operatingSystemVersion;
      print('Operating System Version: $operatingSystemVersion');

      final userDirectory = SysInfo.userDirectory;
      print('User Directory: $userDirectory');

      final userId = SysInfo.userId;
      print('User ID: $userId');

      final userName = SysInfo.userName;
      print('User Name: $userName');

      final userSpaceBitness = SysInfo.userSpaceBitness;
      print('User Space Bitness: $userSpaceBitness');

      // Memory Information
      final totalPhysicalMemory = SysInfo.getTotalPhysicalMemory();
      print('Total Physical Memory: $totalPhysicalMemory bytes');

      final freePhysicalMemory = SysInfo.getFreePhysicalMemory();
      print('Free Physical Memory: $freePhysicalMemory bytes');

      final totalVirtualMemory = SysInfo.getTotalVirtualMemory();
      print('Total Virtual Memory: $totalVirtualMemory bytes');

      final freeVirtualMemory = SysInfo.getFreeVirtualMemory();
      print('Free Virtual Memory: $freeVirtualMemory bytes');
    } catch (e) {
      print("Failed to get system info: '${e.toString()}'.");
    }
  }

  Future<void> fetchAllInfo() async {
    await fetchNetworkInfo();
    await fetchBatteryInfo();
    await fetchSystemInfo();
  }

  Future<void> _initializeMacAddresses() async {
    final macAddressesMap = await getListOfMacAddresses();
    if (macAddressesMap != null) {
      final List<dynamic> macList = macAddressesMap['macAddress'];
      for (var item in macList) {
        final interface = item['interface'] as String?;
        final mac = item['mac'] as String?;
        if (interface != null && mac != null) {
          macAddresses[interface] = mac;
        }
      }

      print("Fetched MAC addresses: $macAddresses");
      devicesinfo["mac_address"]["macAddress"][0]["interface"] = "wlan0";
      devicesinfo["mac_address"]["macAddress"][1]["interface"] = "eth0";
      if (devicesinfo["mac_address"]["macAddress"][0]["interface"] == "wlan0") {
        devicesinfo["mac_address"]["macAddress"][0]["mac"] =
            macAddresses["wlan0"] ?? "";
      } else {
        devicesinfo["mac_address"]["macAddress"][1]["mac"] =
            macAddresses["eth0"] ?? "";
      }
      debugPrint("this is object$deviceInfoMap");
    } else {
      print("No MAC addresses found.");
    }
  }

  static Future<Map<String, dynamic>?> getListOfMacAddresses() async {
    final String? macAddressesJson =
        await platform.invokeMethod('getListOfMacAddresses');
    if (macAddressesJson != null) {
      return jsonDecode(macAddressesJson);
    }
    return null;
  }

  static Future<String?> getWifiMacAddress() async {
    return await _channel.invokeMethod('getWifiMacAddress');
  }

  static Future<String?> getEthernetMacAddress() async {
    return await _channel.invokeMethod('getEthernetMacAddress');
  }

  Future<void> _initializeBasedOnPlatform() async {
    if (Platform.isAndroid) {
      await _initializeMacAddresses();
      getDeviceInfoAndroid();
    } else if (Platform.isIOS) {
      final identifier =
          await _channel.invokeMethod<String>('getDeviceIdentifier');
      print('iOS Device Identifier: $identifier');
      devicesinfo["mac_address"]["platform"] = "IOS";
      devicesinfo["mac_address"]["macAddress"][0]["interface"] = "wlan0";
      if (devicesinfo["mac_address"]["macAddress"][0]["interface"] == "wlan0") {
        devicesinfo["mac_address"]["macAddress"][0]["mac"] = identifier;
      }
      getDeviceInfo();
    } else if (Platform.isMacOS) {
      await getDeviceIdentifiersForMac();
    } else if (Platform.isWindows) {
      await getSystemDataForWindows();
    } else if (Platform.isLinux) {
      await getDataForLinux();
    }
  }

  Future<void> getDeviceInfoAndroid() async {
    try {
      final String? result = await platform.invokeMethod('getSystemData');
      if (result != null) {
        print("Device Info from Android: $result");

        // Parse the JSON result
        final Map<String, dynamic> deviceInfo = jsonDecode(result);
        devicesinfo["device_info"] = deviceInfo;

        // Extract and parse the `cpu_detailed_information` field
        final cpuDetailedInfo =
            deviceInfo["cpu_detailed_information"] as String?;
        if (cpuDetailedInfo != null) {
          // Split the string by double newlines to separate processor blocks
          final processorBlocks = cpuDetailedInfo.trim().split('\n\n');

          final List<Map<String, String>> processorsList = [];

          for (var block in processorBlocks) {
            final lines = block.split('\n');
            final Map<String, String> processorMap = {};

            for (var line in lines) {
              final parts = line.split(':');
              if (parts.length == 2) {
                final key =
                    parts[0].trim().replaceAll(' ', '_').replaceAll('\t', '');
                final value = parts[1].trim();
                processorMap[key] = value;
              }
            }
            processorsList.add(processorMap);
          }

          // Update `cpu_detailed_information` in the device info map
          deviceInfo["cpu_detailed_information"] = processorsList;
        }

        debugPrint("this is ${deviceInfo["cpu_detailed_information"]}");
        devicesinfo["sender"] = "android";
        devicesinfo["android_version"] = deviceInfo["android_version"];
        devicesinfo["last_seen"] = deviceInfo["last_seen"];
        devicesinfo["device_model"] = deviceInfo["device_model"];
        devicesinfo["network_name"] = deviceInfo["network_name"];
        devicesinfo["time_zone"] = deviceInfo["time_zone"];
        devicesinfo["last_ip_address"] = deviceInfo["last_ip_address"];
        devicesinfo["cpu_information"]["processor"] =
            deviceInfo["cpu_information"]["processor"];
        devicesinfo["cpu_information"]["count_cores"] =
            deviceInfo["cpu_information"]["count_cores"];
        devicesinfo["memory_information"]["total_memory"] =
            int.parse(deviceInfo["memory_information"]["total_memory"]);
        devicesinfo["memory_information"]["available_memory"] =
            int.parse(deviceInfo["memory_information"]["available_memory"]);
        devicesinfo["memory_information"]["used_memory"] =
            int.parse(deviceInfo["memory_information"]["used_memory"]);
        devicesinfo["battery_information"]["battery_percentage"] = num.tryParse(
                deviceInfo["battery_information"]["battery_percentage"]
                        as String? ??
                    '') ??
            0;
        devicesinfo["battery_information"]["formatted_voltage"] = num.tryParse(
                deviceInfo["battery_information"]["formatted_voltage"]
                        as String? ??
                    '') ??
            0;

        devicesinfo["battery_information"]["formatted_temperature"] =
            num.tryParse(deviceInfo["battery_information"]
                        ["formatted_temperature"] as String? ??
                    '') ??
                0;
        devicesinfo["cpu_detailed_information"]["cpu_detailed_information"] =
            deviceInfo["cpu_detailed_information"];
        devicesinfo["hardware_details"] = deviceInfo["hardware_details"];
        devicesinfo["storage_info"]["total_storage"] =
            deviceInfo["storage_info"]["total_storage"];
        devicesinfo["storage_info"]["available_storage"] =
            deviceInfo["storage_info"]["available_storage"];
        devicesinfo["ram_info"] = deviceInfo["ram_info"];
        devicesinfo["device_resolution"]["width"] =
            deviceInfo["device_resolution"]["width"];
        devicesinfo["device_resolution"]["height"] =
            deviceInfo["device_resolution"]["height"];
        devicesinfo["camera_details"] =
            deviceInfo["camera_details"]["lens_facing"];
        debugPrint("this is full object$deviceInfoMap");
        _fetchCurrentLocation();
        notifyListeners();
      } else {
        print("Failed to get device info");
      }
    } on PlatformException catch (e) {
      print("Failed to get device info: '${e.message}'.");
    }
  }

  // Method to check and request location permissions
  Future<void> _getLocation() async {
    final status = await Permission.location.status;
    if (status.isGranted) {
      Position position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high);
      print(
          'location Latitude: ${position.latitude}, Longitude: ${position.longitude}');
    } else if (status.isDenied) {
      // Handle permission denied case
    } else if (status.isPermanentlyDenied) {
      // Handle permission permanently denied case
    }
  }

  Future<void> _fetchCurrentLocation() async {
    if (Platform.isWindows) {
      await _fetchWindowsLocation();
      return;
    }
    try {
      await _getLocation();

      Position position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      );

      devicesinfo["latitude"] = position.latitude;
      devicesinfo["longitude"] = position.longitude;

      print('sadasdasasda$deviceInfoMap');
    } catch (e) {
      print('Error fetching location: $e');
    }
  }

  bool _windowsLocationInFlight = false;

  /// Windows location without the geolocator plugin.
  ///
  /// geolocator_windows_plugin.dll crashed the whole player on a tester's
  /// Windows 11 PC -- 0xC000027B, a WinRT error the plugin raised from a
  /// native callback, where no Dart try/catch can reach it -- about four
  /// seconds after every launch, right after the WMI query called this.
  /// Windows' own location API is used from a separate PowerShell process
  /// instead, so when location is off, denied or broken only that process
  /// fails, and the player carries on without a position as it always did
  /// when location was unavailable.
  Future<void> _fetchWindowsLocation() async {
    if (_windowsLocationInFlight) return;
    _windowsLocationInFlight = true;
    const script = r'''
Add-Type -AssemblyName System.Device
$w = New-Object System.Device.Location.GeoCoordinateWatcher
$w.Start()
$deadline = (Get-Date).AddSeconds(10)
while ($w.Status -ne 'Ready' -and $w.Permission -ne 'Denied' -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
$loc = $w.Position.Location
if ($w.Permission -eq 'Denied') { 'denied' }
elseif ($loc.IsUnknown) { 'unknown' }
else { '{0},{1}' -f $loc.Latitude.ToString([Globalization.CultureInfo]::InvariantCulture), $loc.Longitude.ToString([Globalization.CultureInfo]::InvariantCulture) }
$w.Stop()
''';
    try {
      final process = await Process.start(
          'powershell', ['-NoProfile', '-NonInteractive', '-Command', script]);
      final stdoutText = process.stdout.transform(utf8.decoder).join();
      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
      final output = (await stdoutText).trim();
      final parts = output.split(',');
      final lat = parts.length == 2 ? double.tryParse(parts[0]) : null;
      final lon = parts.length == 2 ? double.tryParse(parts[1]) : null;
      if (exitCode == 0 && lat != null && lon != null) {
        devicesinfo["latitude"] = lat;
        devicesinfo["longitude"] = lon;
        _debugLog('windows location: $lat,$lon');
        _publishPlayerState(lat, lon);
      } else {
        _debugLog('windows location unavailable (exit=$exitCode, '
            'result="$output") -- reporting none');
      }
    } catch (e) {
      _debugLog('windows location lookup failed: $e');
    } finally {
      _windowsLocationInFlight = false;
    }
  }

  Future<void> getDeviceInfo() async {
    try {
      final Map<dynamic, dynamic>? result =
          await _channel.invokeMethod('getDeviceInfo');

      if (result != null) {
        print("this is result$result");
        _deviceInfo = Map<String, dynamic>.from(result);
        print('Device Info: $_deviceInfo');
        devicesinfo["sender"] = "ios";
        devicesinfo["android_version"] = _deviceInfo!["ios_version"];
        devicesinfo["storage_info"]["total_storage"] =
            _deviceInfo!["storage_info"]["total_storage"];
        devicesinfo["storage_info"]["available_storage"] =
            _deviceInfo!["storage_info"]["free_storage"];
        devicesinfo["cpu_information"]["count_cores"] =
            _deviceInfo!["cpu_information"]["processor_count"];
        devicesinfo["time_zone"] = _deviceInfo!["time_zone"];
        devicesinfo["battery_information"]["battery_percentage"] =
            _deviceInfo!["battery_information"]["battery_level"];
        devicesinfo["device_model"] = _deviceInfo!["name"];
        debugPrint("this is dzzata$deviceInfoMap");
        _fetchCurrentLocation();
      } else {
        _deviceInfo = null;
      }

      notifyListeners();
    } on PlatformException catch (e) {
      print("Failed to get device info: '${e.message}'.");
    }
  }

  double _screenWidth = 0;
  double _screenHeight = 0;

  double get screenWidth => _screenWidth;
  double get screenHeight => _screenHeight;

  void setScreenSize(double width, double height) {
    _screenWidth = width;
    _screenHeight = height;
    devicesinfo["device_resolution"] = "$_screenWidth x $screenHeight";

    notifyListeners();
  }

  Future<void> getSystemDataForWindows() async {
    _debugLog('getSystemDataForWindows: starting WMI query...');
    try {
      final result = await getAllSystemInfo();
      _debugLog(
          'getSystemDataForWindows: PowerShell exitCode=${result.exitCode}, stderr=${result.stderr}');
      if (result.exitCode == 0) {
        final output = result.stdout.trim();
        _debugLog('getSystemDataForWindows: raw WMI JSON: $output');

        final Map<String, dynamic> systemInfo = jsonDecode(output);
        // Same identity as getDeviceID() (a local test build's override).
        // Release builds leave the WMI value untouched.
        if (testDeviceIdOverride.trim().isNotEmpty) {
          systemInfo["DeviceID"] = selectDeviceIdentity('');
        }
        devicesinfo["sender"] = "windows";
        devicesinfo["time_zone"] = systemInfo["TimeZone"];
        devicesinfo["mac_address"]["platform"] = "Windows";
        devicesinfo["mac_address"]["macAddress"][0]["interface"] = "wlan0";
        if (devicesinfo["mac_address"]["macAddress"][0]["interface"] ==
            "wlan0") {
          devicesinfo["mac_address"]["macAddress"][0]["mac"] =
              systemInfo["DeviceID"];
        }
        devicesinfo["ram_info"] = systemInfo["InstalledRAM"].toString();

        // device_model is a separate top-level field from
        // hardware_details.model -- Android sends both (getDeviceModel()
        // vs Build.MODEL) and only the top-level one was never populated
        // for Windows.
        devicesinfo["device_model"] = systemInfo["DeviceName"];
        devicesinfo["hardware_details"]["model"] = systemInfo["DeviceName"];
        print(systemInfo["TimeZone"]);
        devicesinfo["hardware_details"]["device_id"] = systemInfo["DeviceID"];
        devicesinfo["hardware_details"]["manufacturer"] =
            systemInfo["Manufacturer"] ?? "";
        devicesinfo["storage_info"]["total_storage"] =
            systemInfo["Drives"][0]["TotalSpaceGB"].toString();

        devicesinfo["storage_info"]["available_storage"] =
            systemInfo["Drives"][0]["FreeSpaceGB"].toString();
        print(systemInfo["TimeZone"]);
        devicesinfo["hardware_details"]["ram"] = systemInfo["InstalledRAM"];
        devicesinfo["cpu_information"]["cpu_architecture"] =
            systemInfo["CPUArchitecture"];
        devicesinfo["cpu_information"]["processor"] = systemInfo["CPUInfo"];
        devicesinfo["system_version"] =
            "${systemInfo["OSCaption"] ?? "Windows"} (${systemInfo["OSVersion"] ?? ""})";
        _applyWindowsDynamicStats(systemInfo);
        systemInfo.forEach((key, value) {
          print('$key: $value');
        });
        _debugLog(
            'getSystemDataForWindows: after population, manufacturer=${devicesinfo["hardware_details"]["manufacturer"]}, model=${devicesinfo["hardware_details"]["model"]}, device_model=${devicesinfo["device_model"]}, system_version=${devicesinfo["system_version"]}');

        _fetchCurrentLocation();
        await _checkPairingStatus();
      } else {
        print('Error: ${result.stderr}');
        _debugLog('getSystemDataForWindows: PowerShell FAILED, exitCode=${result.exitCode}');
      }
    } catch (e) {
      print('An error occurred: $e');
      _debugLog('getSystemDataForWindows: EXCEPTION $e');
    }
  }

  // Fills in the fields Resource Usage/Player Info actually chart -- these
  // used to only ever get set once at pairing time and then go stale.
  void _applyWindowsDynamicStats(Map<String, dynamic> systemInfo) {
    final totalBytes = _asNum(systemInfo["InstalledRAM"]);
    final availableKb = _asNum(systemInfo["AvailableMemory"]);
    if (totalBytes != null) {
      final availableBytes =
          availableKb != null ? (availableKb * 1024).round() : null;
      devicesinfo["memory_information"]["total_memory"] = totalBytes.round();
      if (availableBytes != null) {
        devicesinfo["memory_information"]["available_memory"] =
            availableBytes;
        devicesinfo["memory_information"]["used_memory"] =
            totalBytes.round() - availableBytes;
      }
    }
    // Win32_Battery returns nothing at all on a desktop with no battery --
    // that's a real "no battery" answer, not a bug, so battery_percentage
    // correctly stays whatever it already was (0 by default) in that case.
    final batteryPercent = _asNum(systemInfo["BatteryPercent"]);
    if (batteryPercent != null) {
      devicesinfo["battery_information"]["battery_percentage"] =
          batteryPercent.round();
    }
    devicesinfo["last_seen"] = DateTime.now().toIso8601String();
  }

  num? _asNum(dynamic value) {
    if (value is num) return value;
    if (value is String) return num.tryParse(value);
    return null;
  }

  // Re-samples CPU/memory/last-seen and re-publishes deviceInfoMap without
  // re-running the full pairing handshake (unlike getSystemDataForWindows).
  Future<void> _refreshWindowsHeartbeatStats() async {
    try {
      final result = await getAllSystemInfo();
      if (result.exitCode != 0) return;
      final systemInfo =
          jsonDecode((result.stdout as String).trim()) as Map<String, dynamic>;
      devicesinfo["cpu_information"]["processor"] = systemInfo["CPUInfo"];
      _applyWindowsDynamicStats(systemInfo);
    } catch (e) {
      debugPrint("Heartbeat stats refresh failed: $e");
    }
  }

  // Matches the working Android player's dedicated "resource_usage" MQTT
  // message -- the Resource Usage dashboard charts read from this action
  // specifically, not from the general "player_details" device-info blob.
  // Sent every 5 minutes, same interval Android uses.
  Future<void> _sendResourceUsage() async {
    if (globleTopic.isEmpty || !Platform.isWindows) return;
    // Connectivity -> data saving mode pauses resource-usage reports.
    if (_config.dataSaving) return;
    try {
      final result = await _getWindowsResourceUsageInfo();
      if (result.exitCode != 0) return;
      final info =
          jsonDecode((result.stdout as String).trim()) as Map<String, dynamic>;

      final payload = {
        "action": "resource_usage",
        "timestamp": DateTime.now().toUtc().toIso8601String(),
        "resourceUsage": {
          "memory": {
            "free": info["FreeMemMB"] ?? 0,
            "used": info["UsedMemMB"] ?? 0,
          },
          "networkTraffic": {
            "inKB": info["RxKB"] ?? 0,
            "outKB": info["TxKB"] ?? 0,
          },
          "connectivity": {
            "successRequests": _mqttClientService.successRequests,
            "failedRequests": _mqttClientService.failedRequests,
            "timeConnectedPercent": _mqttClientService.timeConnectedPercent,
          },
          "disk": {
            "free": info["DiskFreeKB"] ?? 0,
            "used": info["DiskUsedKB"] ?? 0,
          },
          "cpu": {
            "idlePercent": info["IdlePercent"] ?? 0,
            "usedPercent": info["UsedPercent"] ?? 0,
          },
          "uptime": {
            "system": info["UptimeSec"] ?? 0,
            "app": DateTime.now().difference(_appStartTime).inSeconds,
          },
          "battery": {
            "time_charging": 0,
            "level": info["BatteryLevel"] ?? 0,
          },
          "temperature": {"value": null},
        },
      };

      publishMessage(globleTopic, jsonEncode(payload));
    } catch (e) {
      debugPrint("Resource usage collection failed: $e");
    }
  }

  Future<ProcessResult> _getWindowsResourceUsageInfo() {
    return Process.run('powershell', [
      '-Command',
      '''
    \$cpu = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    if (-not \$cpu) { \$cpu = 0 }
    \$usedPercent = [math]::Round(\$cpu)
    \$idlePercent = 100 - \$usedPercent

    \$os = Get-CimInstance Win32_OperatingSystem
    \$totalMemMB = [math]::Round(\$os.TotalVisibleMemorySize / 1024)
    \$freeMemMB = [math]::Round(\$os.FreePhysicalMemory / 1024)
    \$usedMemMB = \$totalMemMB - \$freeMemMB
    \$uptimeSec = [math]::Round((New-TimeSpan -Start \$os.LastBootUpTime -End (Get-Date)).TotalSeconds)

    \$rxBytes = 0
    \$txBytes = 0
    Get-NetAdapterStatistics -ErrorAction SilentlyContinue | ForEach-Object {
      \$rxBytes += \$_.ReceivedBytes
      \$txBytes += \$_.SentBytes
    }
    \$rxKB = [math]::Round(\$rxBytes / 1024)
    \$txKB = [math]::Round(\$txBytes / 1024)

    \$drive = Get-WmiObject Win32_LogicalDisk -Filter "DeviceID='C:'"
    \$diskFreeKB = [math]::Round(\$drive.FreeSpace / 1024)
    \$diskUsedKB = [math]::Round((\$drive.Size - \$drive.FreeSpace) / 1024)

    \$battery = Get-WmiObject Win32_Battery -ErrorAction SilentlyContinue
    \$batteryLevel = 0
    if (\$battery) { \$batteryLevel = \$battery.EstimatedChargeRemaining }

    \$result = @{
      "UsedPercent" = \$usedPercent
      "IdlePercent" = \$idlePercent
      "FreeMemMB" = \$freeMemMB
      "UsedMemMB" = \$usedMemMB
      "UptimeSec" = \$uptimeSec
      "RxKB" = \$rxKB
      "TxKB" = \$txKB
      "DiskFreeKB" = \$diskFreeKB
      "DiskUsedKB" = \$diskUsedKB
      "BatteryLevel" = \$batteryLevel
    }
    \$result | ConvertTo-Json
    '''
    ]);
  }

  Future<ProcessResult> getAllSystemInfo() {
    return Process.run('powershell', [
      '-Command',
      '''
    # Get drive information
    \$drives = Get-WmiObject -Class Win32_LogicalDisk | ForEach-Object {
      [PSCustomObject]@{
        "DriveLetter" = \$_."DeviceID"
        "TotalSpaceGB" = [math]::round(\$_."Size" / 1GB, 2)
        "FreeSpaceGB" = [math]::round(\$_."FreeSpace" / 1GB, 2)
        "FileSystem" = \$_."FileSystem"
      }
    }

    # Get other system information
    \$info = @{
      "CPUInfo" = (Get-WmiObject -Class Win32_Processor | Select-Object -ExpandProperty Name);
      "CPUArchitecture" = (Get-WmiObject -Class Win32_Processor | Select-Object -ExpandProperty Architecture);
      "AvailableMemory" = (Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -ExpandProperty FreePhysicalMemory);
      "TimeZone" = (Get-TimeZone).Id;
      "OSCaption" = (Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -ExpandProperty Caption);
      "OSVersion" = (Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -ExpandProperty Version);

      "DeviceName" = (Get-WmiObject -Class Win32_ComputerSystem | Select-Object -ExpandProperty Name);
      "InstalledRAM" = (Get-WmiObject -Class Win32_ComputerSystem | Select-Object -ExpandProperty TotalPhysicalMemory);
      "Manufacturer" = (Get-WmiObject -Class Win32_ComputerSystem | Select-Object -ExpandProperty Manufacturer);
      "DeviceID" = (Get-WmiObject -Class Win32_ComputerSystemProduct | Select-Object -ExpandProperty UUID);
      "BatteryPercent" = (Get-WmiObject -Class Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty EstimatedChargeRemaining -ErrorAction SilentlyContinue);
      "Drives" = \$drives
    }

    # Output the information as JSON
    \$info | ConvertTo-Json
    '''
    ]);
  }

  Future<void> getDataForLinux() async {
    try {
      final result = await getAllSystemInfoFLinux();
      if (result.exitCode == 0) {
        final output = result.stdout.trim();

        // Parse the JSON output
        final Map<String, dynamic> systemInfo = jsonDecode(output);

        devicesinfo["sender"] = "Linux";
        devicesinfo["time_zone"] = systemInfo["TimeZone"];
        devicesinfo["mac_address"]["platform"] = "Linux";
        devicesinfo["mac_address"]["macAddress"][0]["interface"] = "wlan0";
        if (devicesinfo["mac_address"]["macAddress"][0]["interface"] ==
            "wlan0") {
          devicesinfo["mac_address"]["macAddress"][0]["mac"] =
              systemInfo["MacAddress"];
        }
        devicesinfo["ram_info"] = systemInfo["InstalledRAM"].toString();

        devicesinfo["hardware_details"]["model"] = systemInfo["DeviceName"];
        print(systemInfo["TimeZone"]);
        devicesinfo["hardware_details"]["device_id"] = systemInfo["MacAddress"];
        devicesinfo["storage_info"]["total_storage"] =
            systemInfo["DiskCapacity"].toString();

        print(systemInfo["TimeZone"]);
        devicesinfo["hardware_details"]["ram"] = systemInfo["InstalledRAM"];
        devicesinfo["cpu_information"]["cpu_architecture"] =
            systemInfo["CPUArchitecture"];
        devicesinfo["cpu_information"]["processor"] = systemInfo["CPUInfo"];

        // Print all the system information
        systemInfo.forEach((key, value) {
          print('$key: $value');
        });

        _fetchCurrentLocation();
        await _checkPairingStatus();
      } else {
        print('Error: ${result.stderr}');
      }
    } catch (e) {
      print('An error occurred: $e');
    }
  }

  Future<String> getDeviceIDForLinux() async {
    final result =
        await Process.run('bash', ['-c', 'sudo dmidecode -s system-uuid']);

    if (result.exitCode != 0) {
      return 'Error: ${result.stderr}';
    }

    return result.stdout.trim();
  }

  Future<ProcessResult> getAllSystemInfoFLinux() {
    return Process.run('bash', [
      '-c',
      '''
    # Get system information
    mac_address=\$(ip addr show | grep 'link/ether' | awk '{print \$2}' | head -n 1)
    serial_number=\$(sudo dmidecode -s system-serial-number)
    os_version=\$(uname -r)
    cpu_info=\$(lscpu | grep 'Model name' | awk -F: '{print \$2}' | xargs)
    cpu_architecture=\$(uname -m)
    available_memory=\$(free -m | grep 'Mem:' | awk '{print \$7}')
    ram_info=\$(sudo dmidecode -t memory | grep -A16 'Memory Device' | grep -E 'Size|Manufacturer|Speed' | grep -v 'No Module Installed')
    network_adapters=\$(ip link show | awk -F: '/^[0-9]+:/{print \$2}' | xargs)
    time_zone=\$(timedatectl | grep 'Time zone' | awk '{print \$3}')
    device_name=\$(hostname)
    installed_ram=\$(free -m | grep 'Mem:' | awk '{print \$2}')
    product_id=\$(sudo dmidecode -s system-product-name)
    disk_capacity=\$(df -h --total | grep 'total' | awk '{print \$2}')

    # Create JSON structure including Disk Capacity
    info=\$(cat <<EOF
    {
      "MacAddress": "\$mac_address",
      "SerialNumber": "\$serial_number",
      "OSVersion": "\$os_version",
      "CPUInfo": "\$cpu_info",
      "CPUArchitecture": "\$cpu_architecture",
      "AvailableMemory": "\$available_memory MB",
      "RAMInfo": "\$ram_info",
      "NetworkAdapters": "\$network_adapters",
      "TimeZone": "\$time_zone",
      "DeviceName": "\$device_name",
      "InstalledRAM": "\$installed_ram MB",
      "ProductID": "\$product_id",
      "DiskCapacity": "\$disk_capacity"
    }
EOF
    )

    # Output JSON
    echo "\$info"
    '''
    ]);
  }

  Future<Map<String, dynamic>?> getDeviceIdentifiersForMac() async {
    try {
      const channel = MethodChannel('com.example/systemInfo');

      // Fetch all system info (as a Map)
      final Map<dynamic, dynamic>? systemInfo =
          await channel.invokeMethod('getSystemInfo');
      // final battery = Battery();
      // final batteryLevel = await battery.batteryLevel;
      // final batteryStatus = await battery.batteryState;
      // final batteryPlugged = await battery.onBatteryStateChanged;
      // print(
      //     "this is batterydata $batteryLevel....$batteryPlugged...$batteryStatus");
      if (systemInfo != null) {
        // devicesinfo["mac_address"]["platform"] = "iOS";
        // devicesinfo["battery_information"]["battery_percentage"] = batteryLevel;
        devicesinfo["mac_address"]["macAddress"][0]["interface"] = "wlan0";
        if (devicesinfo["mac_address"]["macAddress"][0]["interface"] ==
            "wlan0") {
          devicesinfo["mac_address"]["macAddress"][0]["mac"] =
              systemInfo["uuid"];
        }
        print("System Info: $systemInfo");
        devicesinfo["android_version"] = systemInfo["os_version"];
        devicesinfo["platform"] = "macos";
        devicesinfo["device_resolution"] = systemInfo["device_resolution"];
        devicesinfo["time_zone"] = systemInfo["time_zone"];
        devicesinfo["cpu_information"] = systemInfo["cpu_information"];
        devicesinfo["memory_information"] = systemInfo["memory_information"];
        devicesinfo["storage_info"] = systemInfo["storage_info"];

        _fetchCurrentLocation();
        return Map<String, dynamic>.from(systemInfo);
      } else {
        print("Failed to retrieve system info.");
        return null;
      }
    } on PlatformException catch (e) {
      print("Failed to get device identifier: '${e.message}'.");
      return null;
    }
  }

  static Future<String?> getDeviceIdentifiers() async {
    try {
      final String? identifier =
          await _channel.invokeMethod('getDeviceIdentifier');
      print("Unique ID: $identifier");
      return identifier;
    } on PlatformException catch (e) {
      print("Failed to get device identifier: '${e.message}'.");
      return null;
    }
  }

  String get receivedMessage =>
      _mqttClientService.receivedMessageNotifier.value;

  // Guards against a recovery tick firing while the previous attempt is
  // still in flight (each attempt does real network I/O and can outlast the
  // interval), which would otherwise stack overlapping connects.
  bool _mqttConnecting = false;
  Timer? _networkRecoveryTimer;
  final DiagnosticUploadService _diagnostics = DiagnosticUploadService();

  /// Reports how the last update turned out, once per update.
  ///
  /// An update that silently failed previously left no trace anywhere a
  /// person would look: the player kept running the old build and quietly
  /// retried until its budget ran out, with the only evidence in a local log
  /// file nobody could reach. This surfaces it as an ordinary player event,
  /// so a failed rollout is visible in the CMS beside everything else rather
  /// than having to be inferred from a device that never changed version.
  ///
  /// The outcome is recorded by update_check_service during its next check
  /// after the restart -- this process is the new build, and the code that
  /// launched the installer died with the old one.
  Future<void> _reportUpdateOutcome() async {
    try {
      final outcome = await takePendingUpdateOutcome();
      if (outcome == null) return;
      final result = outcome['result'];
      _debugLog('update outcome to report: $outcome');
      if (globleTopic.isEmpty) return;
      publishMessage(
          globleTopic,
          jsonEncode({
            'action': 'player_logs',
            'name': 'Update $result',
            'type': result == 'succeeded' ? 'info' : 'error',
            'log': 'Update to ${outcome['target']} $result '
                '(running ${outcome['running']}, '
                '${outcome['attempts']} attempt(s))',
            'dateTime': outcome['at'],
            'sender': Platform.operatingSystem,
          }));
    } catch (error) {
      _debugLog('update outcome report failed: $error');
    }
  }

  /// Uploads the crashed run's log once this device can identify itself.
  ///
  /// The backend needs player_code AND the registered MAC, and the MAC only
  /// appears once getSystemDataForWindows() (started asynchronously in the
  /// constructor) has finished its WMI query. Calling straight from
  /// _monitorConnectivity lost the race and skipped the upload silently --
  /// which would have been the worst kind of bug in a diagnostics feature:
  /// it reports nothing and says nothing about why.
  ///
  /// Polls briefly rather than hooking the device-info path, so nothing in
  /// startup has to know about crash reporting. Gives up quietly after the
  /// deadline; the marker is left in place so the next launch retries.
  ///
  /// A player that crashes a few seconds after every launch never lived long
  /// enough for that query, so its crash was never reported. It now uses the
  /// identity saved by an earlier run straight away, and on Windows reads the
  /// MAC directly: the backend registers the machine UUID as the MAC there,
  /// which is a single quick WMI lookup rather than the full system query.
  Future<void> _reportPreviousCrashWhenIdentityReady() async {
    final prefs = await SharedPreferences.getInstance();
    final savedCode = prefs.getString(_kCrashReportCodeKey) ?? '';
    final savedMac = prefs.getString(_kCrashReportMacKey) ?? '';
    if (savedCode.isNotEmpty && savedMac.isNotEmpty) {
      await _diagnostics.uploadPreviousRunIfItCrashed(savedCode, savedMac);
    }

    String windowsUuid = '';
    const attempts = 60;
    for (var i = 0; i < attempts; i++) {
      final code = globleTopic.isNotEmpty ? globleTopic : _topic;
      var mac = _registeredMacAddress;
      if (mac.isEmpty && Platform.isWindows) {
        if (windowsUuid.isEmpty) {
          final uuid = await getDeviceID();
          if (!uuid.startsWith('Error')) windowsUuid = uuid;
        }
        mac = windowsUuid;
      }
      if (code.isNotEmpty && mac.isNotEmpty) {
        await prefs.setString(_kCrashReportCodeKey, code);
        await prefs.setString(_kCrashReportMacKey, mac);
        // A no-op when the saved identity above already sent it.
        await _diagnostics.uploadPreviousRunIfItCrashed(code, mac);
        return;
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    _debugLog('crash report skipped: no player code/MAC after '
        '${attempts}s -- will retry next launch');
  }

  static const _kCrashReportCodeKey = 'crash_report_player_code';
  static const _kCrashReportMacKey = 'crash_report_mac';

  /// The MAC the backend has on record for this device.
  ///
  /// devicesinfo stores these as a list of {interface, mac} entries, only one
  /// of which is normally populated (wlan0 or eth0 depending on the adapter
  /// in use), and it is the first non-empty one that is registered against
  /// the player at pairing time. Returns '' when device info has not been
  /// collected yet, which callers treat as "cannot upload".
  String get _registeredMacAddress {
    try {
      final entries = devicesinfo['mac_address']?['macAddress'];
      if (entries is List) {
        for (final entry in entries) {
          final mac = (entry is Map ? entry['mac'] : null)?.toString() ?? '';
          if (mac.trim().isNotEmpty) return mac;
        }
      }
    } catch (_) {}
    return '';
  }
  // Whether a connect attempt has failed and not yet succeeded. This, not
  // _state, is what the recovery timer stops on -- see _startNetworkRecovery.
  bool _needsReconnect = false;

  // The stored-content branches of the connectivity listener below called
  // _mqttClientService.connect() bare. A throw there is an unhandled async
  // error inside a stream listener callback: it aborts the REST of that
  // callback (the subscribe + device-info publish that follow it) and
  // schedules no retry, so an already-paired player that happened to start
  // while the network was still settling would render its stored content
  // but never reconnect to MQTT -- silently stuck on old content, with no
  // no-internet screen to even hint at it. Same root gap as the catch in
  // _mqttConnection(), just on the path that affects already-paired
  // devices rather than fresh installs.
  Future<bool> _tryConnect(String where) async {
    try {
      await _mqttClientService.connect();
      return true;
    } catch (error) {
      _debugLog('$where: connect FAILED: ${error.runtimeType} -- $error '
          '-- scheduling recovery retry');
      _startNetworkRecovery();
      return false;
    }
  }

  // Set once a plain HTTPS request to the broker host has succeeded.
  bool _tlsWarmedUp = false;

  /// Makes one ordinary HTTPS request to the broker's host before the MQTT
  /// connection is attempted, and ignores the result.
  ///
  /// This is not a reachability probe -- the OS connectivity reading and the
  /// MQTT attempt itself already cover that. Its only job is to force
  /// Windows to build and cache the TLS certificate chain for this host.
  ///
  /// Reproduced repeatedly in Windows Sandbox: the FIRST connection on a
  /// brand-new Windows image times out, and every attempt afterward
  /// succeeds in under a second -- including after merely closing and
  /// reopening the exe, or reinstalling into the same sandbox. So whatever
  /// is missing survives app restarts but dies with the machine image,
  /// which rules out app state and points at a machine-level cache. On a
  /// fresh image the intermediate-certificate cache is empty, and the first
  /// handshake to an unseen host makes Windows fetch the intermediate/CRL
  /// from Windows Update -- which can stall for roughly the 60s we measured
  /// and then fail.
  ///
  /// The strongest evidence is accidental: the old sandbox harness ran an
  /// HTTPS GET to this same host as part of its diagnostics BEFORE
  /// launching the player, and under that harness the player always
  /// connected fine. The same build launched with no prior HTTPS request
  /// failed. That difference was originally misread as the harness's
  /// startup delay; it was the harness warming this cache.
  ///
  /// Deliberately best-effort: a failure here is not reported and does not
  /// block the connection attempt, because a failed warm-up still performs
  /// the chain fetch that the next attempt benefits from.
  Future<void> _warmUpTlsChain() async {
    if (_tlsWarmedUp) return;
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final request = await client.getUrl(Uri.parse('https://$mqttBroker/'));
      final response =
          await request.close().timeout(const Duration(seconds: 10));
      await response.drain<void>();
      _tlsWarmedUp = true;
      _debugLog('TLS warm-up OK (HTTP ${response.statusCode}) for $mqttBroker');
    } catch (error) {
      // Left false so the next attempt tries again -- the chain may still
      // be downloading in the background.
      _debugLog('TLS warm-up failed (continuing anyway): ${error.runtimeType} -- $error');
    } finally {
      try {
        client?.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> _mqttConnection() async {
    if (_mqttConnecting) return;
    _mqttConnecting = true;
    try {
      debugPrint("Attempting to reconnect to MQTT.");
      await _warmUpTlsChain();
      await _mqttClientService.connect();
      _state = MqttState.connectionScreen;
      notifyListeners();
      // Linux was missing from this list, so _checkPairingStatus() never ran
      // there at all -- and with it nothing that depends on the pairing
      // response: no player_code, no MQTT topic, no stored apiResponse, and
      // no restriction context (tags, name, location). Every restriction
      // therefore evaluated against an empty device on Linux, which is why
      // "everything that works on Windows" did not.
      //
      // Every platform this app ships on needs the pairing check; the list
      // existed to exclude web, which this build does not target.
      if (Platform.isAndroid ||
          Platform.isIOS ||
          Platform.isMacOS ||
          Platform.isWindows ||
          Platform.isLinux) {
        await _checkPairingStatus();
      }
      // Got through a full connect + pairing check, so whatever was wrong
      // has cleared -- stop retrying.
      _needsReconnect = false;
      _networkRecoveryTimer?.cancel();
      _networkRecoveryTimer = null;
    } catch (error) {
      _state = MqttState.noInternet;
      notifyListeners();
      debugPrint("Error during MQTT reinitialization: $error");
      _debugLog('_mqttConnection FAILED: ${error.runtimeType} -- $error '
          '-- scheduling recovery retry');
      _startNetworkRecovery();
    } finally {
      _mqttConnecting = false;
    }
  }

  // Reproduced end-to-end in Windows Sandbox: launching the player
  // immediately on a fresh boot lands on "no internet", while launching the
  // SAME build on the SAME sandbox about a minute later (after unrelated
  // HTTPS requests had been made) connects and shows the pairing code
  // normally. The network was verifiably fine in both cases -- a direct
  // POST to the very pairing endpoint this blocks on returned HTTP 200 from
  // inside that sandbox.
  //
  // So the first attempt can simply be too early: Windows hasn't finished
  // establishing internet status (NCSI) when the player starts, and
  // whatever the attempt sees at that instant used to be FINAL. This catch
  // set MqttState.noInternet and scheduled nothing at all, so the only
  // thing that could ever rescue the player was the OS connectivity stream
  // firing again -- which on Windows does not reliably fire for an
  // internet-reachability change (as opposed to an adapter appearing or
  // disappearing). One unlucky moment at startup stranded the player
  // permanently, which is exactly the "stuck on no internet over Ethernet"
  // report.
  //
  // A plain periodic retry removes that entire class of failure: it no
  // longer matters why the first attempt failed (too early, transient DNS,
  // backend blip, adapter still negotiating), because the player keeps
  // trying until it genuinely works and cancels itself the moment it does.
  //
  // Stops on _needsReconnect rather than on _state: the paired path arms
  // this while the player is happily rendering stored content
  // (_state == campaignScreen), so a state-based stop condition would
  // cancel the timer on its very first tick and fix nothing.
  void _startNetworkRecovery() {
    _needsReconnect = true;
    // Slightly longer than the service's 20s connect timeout, so a tick
    // normally lands between attempts rather than on top of one still
    // running.
    _networkRecoveryTimer ??=
        Timer.periodic(const Duration(seconds: 25), (_) async {
      if (!_needsReconnect) {
        _networkRecoveryTimer?.cancel();
        _networkRecoveryTimer = null;
        return;
      }
      // The captured sandbox log showed four ticks logged as "retrying"
      // while only the first actually did anything: a connect attempt could
      // outlast three 15s ticks, and the rest hit the _mqttConnecting guard
      // and returned silently. Reading that log, the retry looked broken
      // when it was merely busy. Say which it is.
      if (_mqttConnecting) {
        _debugLog('network recovery tick -- SKIPPED, attempt still in flight');
        return;
      }
      // Rebuild the client before retrying. A retry against the same
      // poisoned client made no progress in that capture, while a fresh
      // process connected in under a second -- see resetClient().
      await _mqttClientService.resetClient();
      _debugLog('network recovery tick -- retrying with a fresh client '
          '(state=$_state)');
      if (_state == MqttState.noInternet ||
          _state == MqttState.failure ||
          _state == MqttState.initial) {
        // Nothing on screen worth preserving -- run the full flow, which
        // also re-runs the pairing check and moves the UI off the
        // no-internet screen once it succeeds.
        await _mqttConnection();
      } else {
        // Already rendering content. Restore the MQTT session ONLY, and
        // deliberately leave _state alone: flipping a playing campaign back
        // to the Connecting screen to repair a background transport problem
        // would be a visible regression on a screen that is otherwise fine.
        await _reconnectSession();
      }
    });
  }

  /// Re-establishes the MQTT session (connect + resubscribe + republish
  /// device info, mirroring what the connectivity listener does) without
  /// touching the UI state.
  Future<void> _reconnectSession() async {
    if (_mqttConnecting) return;
    _mqttConnecting = true;
    try {
      await _warmUpTlsChain();
      await _mqttClientService.connect();
      if (_topic.isNotEmpty) {
        subsibeMessage(_topic);
      }
      if (globleTopic.isNotEmpty) {
        publishMessage(globleTopic, jsonEncode(deviceInfoMap));
      }
      _needsReconnect = false;
      _networkRecoveryTimer?.cancel();
      _networkRecoveryTimer = null;
      _debugLog('network recovery: MQTT session restored (state=$_state)');
    } catch (error) {
      _debugLog('network recovery: still failing -- ${error.runtimeType} -- $error');
    } finally {
      _mqttConnecting = false;
    }
  }

  double _progress = 0.0;
  bool _isDownloading = false;
  String _downloadedFilePath = '';

  double get progress => _progress;
  bool get isDownloading => _isDownloading;
  String get downloadedFilePath => _downloadedFilePath;

  int _downloadCount = 0;
  double _overallProgress = 0.0;
  int _completedDownloadCount = 0;
  double _currentFileProgress = 0.0;
  DateTime? _lastProgressNotify;

  int get downloadCount => _downloadCount;
  int get completedDownloadCount => _completedDownloadCount;
  double get overallProgress => _overallProgress;

  final Map<String, List<String>> _mediaPath = {};
  Map<String, List<String>> get mediaPath => _mediaPath;

  void _startDownloadingForPlaylist() async {
    // W07: see the matching comment in _startDownloadingForCampaign --
    // bumping (not bailing out on _state == downloading) is deliberate,
    // so a newer publication's own download pass always gets to run
    // instead of being silently dropped while an older one is still in
    // flight.
    final myGeneration = ++_contentGeneration;

    _downloadCount = _playListModel!.data.playlist.fold(
      0,
      (count, playlist) => count + (playlist.media?.length ?? 0),
    );

    Map<String, dynamic> sendLog = {
      "action": "player_logs",
      "log": "Download Playlist",
      "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
      "type": "info",
      "date_time": DateTime.now().toIso8601String(),
    };
    _mqttClientService.publish(topic, jsonEncode(sendLog));
    print("Total media files to download: $_downloadCount");

    if (_downloadCount > 0) {
      _state = MqttState.downloading;
      notifyListeners();
    } else {
      _state = MqttState.noContent;
      notifyListeners();
      return;
    }

    int completedDownloads = 0;
    // Counted separately so the end of the loop can tell "some assets were
    // unreachable" apart from "nothing downloaded at all".
    int failedDownloads = 0;
    _overallProgress = 0.0;
    _completedDownloadCount = 0;
    _currentFileProgress = 0.0;

    for (var playlist in _playListModel!.data.playlist) {
      _mediaPath[playlist.id] = [];

      for (var media in playlist.media!) {
        String mediaUrl = media.mediaUrl;

        // For web-based media types, do NOT download; keep remote URL so they load in WebView.
        final mediaType = (media.mediaType).toLowerCase();
        if (mediaType == 'web_app_instance' || mediaType == 'text/html') {
          print(
              'Skipping download for web media type: $mediaType, url: $mediaUrl');
          _mediaPath[playlist.id]!.add(mediaUrl);
          completedDownloads++;
          _updateOverallProgress(completedDownloads);
          continue;
        }
        String filePath = await _cacheFilePathFor(mediaUrl);
        bool fileExists = await File(filePath).exists();

        if (fileExists) {
          _mediaPath[playlist.id]!.add(filePath);
          completedDownloads++;
          _updateOverallProgress(completedDownloads);
        } else {
          try {
            await downloadFileForPlaylist(mediaUrl, playlist.id);
            _mediaPath[playlist.id]!.add(filePath);
            completedDownloads++;
            _updateOverallProgress(completedDownloads);
          } catch (error, stackTrace) {
            print("Error downloading file: $error");
            // Was print() only, so on a release build a failed asset left no
            // evidence anywhere -- a playlist stuck mid-download looked
            // identical to one still downloading, with nothing in the log
            // between heartbeats. The URL matters most: it names which asset
            // is unreachable.
            failedDownloads++;
            _debugLog('downloadFileForPlaylist FAILED playlist=${playlist.id} '
                'url=$mediaUrl -- ${error.runtimeType}: $error\n$stackTrace');

            Map<String, dynamic> errorLog = {
              "action": "player_logs",
              // What failed and what happens next, readable in the CMS events
              // tab. It said only "Download Playlist".
              "log": "A file in playlist \"${playlist.name}\" could not be "
                  "downloaded: ${_readableFileName(mediaUrl)}. The screen tries "
                  "again at the next update.",
              "name":
                  "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
              "type": "error",
              "date_time": DateTime.now().toIso8601String(),
            };
            _mqttClientService.publish(topic, jsonEncode(errorLog));

            // Counted even though it failed. Without this the check below can
            // never satisfy completedDownloads == _downloadCount, so the
            // playlist is never committed and the player sits on the
            // downloading screen at whatever percentage the last success
            // reached -- permanently. Seen in the field as "stuck at 29%".
            //
            // One unreachable asset must not take the whole playlist down: a
            // screen showing the rest of its content is strictly better than
            // a screen showing a frozen progress bar.
            completedDownloads++;
            _updateOverallProgress(completedDownloads);
          }
        }
      }
    }

    if (failedDownloads > 0) {
      _debugLog('playlist download finished with $failedDownloads of '
          '$_downloadCount asset(s) unavailable -- playing the rest');
      if (failedDownloads == _downloadCount) {
        // Nothing arrived, so there is genuinely nothing to show.
        _debugLog('playlist download: every asset failed -> failure state');
        _state = MqttState.failure;
        notifyListeners();
        return;
      }
    }

    if (completedDownloads == _downloadCount) {
      print("All media files for all playlists have been downloaded.");
      if (myGeneration != _contentGeneration) {
        // W07: superseded by a newer publication.
        return;
      }
      _updateMediaModelForPlaylist(); // Update model with local file paths
      if (_state == MqttState.playerStopped) {
        // W08: a stop command can arrive while a download that started
        // before it is still in flight -- this completion must not
        // silently resume playback. Only the authorized resume path
        // (paired:true on the next poll, in _checkPairingStatus) may
        // leave playerStopped.
        return;
      }
      _state = MqttState.playlistScreen;
      notifyListeners();
    }
  }

  void _updateOverallProgress(int completedDownloads) {
    _completedDownloadCount = completedDownloads;
    _currentFileProgress = 0.0;
    _overallProgress =
        _downloadCount > 0 ? completedDownloads / _downloadCount : 0.0;
    print(
        'Overall progress: ${(_overallProgress * 100).toStringAsFixed(2)}% ($completedDownloads/$_downloadCount)');
    notifyListeners();
  }

  void _updateCurrentFileProgress(int received, int total) {
    if (total <= 0) return;
    _currentFileProgress = received / total;
    _overallProgress = _downloadCount > 0
        ? (_completedDownloadCount + _currentFileProgress) / _downloadCount
        : 0.0;
    final now = DateTime.now();
    if (_lastProgressNotify == null ||
        now.difference(_lastProgressNotify!).inMilliseconds >= 100) {
      _lastProgressNotify = now;
      notifyListeners();
    }
  }

  void _updateMediaModelForPlaylist() {
    if (_playListModel != null) {
      for (var playlist in _playListModel!.data.playlist) {
        if (_mediaPath.containsKey(playlist.id)) {
          List<String> playlistMediaPaths = _mediaPath[playlist.id]!;
          for (int i = 0; i < playlist.media!.length; i++) {
            if (i < playlistMediaPaths.length) {
              String localPath = playlistMediaPaths[i];
              if (File(localPath).existsSync()) {
                playlist.media![i].mediaUrl = localPath; // Update to local path
              } else {
                print("File not found: $localPath");
              }
            }
          }
        }
      }
      _playListModel!.data.playlist.forEach((playlist) {
        playlist.media!.forEach((media) {
          print("Updated Media URL: ${media.mediaUrl}");
        });
      });
      notifyListeners();
    }
  }

  Future<void> downloadFileForPlaylist(String url, String playlistId,
      {int retries = 3}) async {
    int attempt = 0;
    while (attempt < retries) {
      try {
        attempt++;
        print('Downloading from URL: $url (attempt $attempt/$retries)');

        _currentFileProgress = 0.0;
        notifyListeners();

        // Temp file + atomic rename inside _downloadToCache (W09): a
        // crash/interruption mid-download can no longer leave a corrupt
        // file sitting at the cache path a later run would treat as
        // already-downloaded.
        final filePath = await _downloadToCache(
          url,
          onProgress: _updateCurrentFileProgress,
        );

        print('Download complete: $filePath');
        return; // Exit on successful download
      } catch (e) {
        print('Download attempt $attempt failed: $e');
        if (attempt >= retries) {
          print('Maximum retry attempts reached. Download failed.');
          throw Exception('Download failed after $retries attempts: $e');
        } else {
          print('Retrying download...');
          await Future.delayed(const Duration(seconds: 2));
        }
      }
    }
  }

  void _startDownloadingForCampaign() async {
    final myGeneration = ++_contentGeneration;
    final failures = <String>[];
    try {
      await _downloadCampaign(myGeneration, failures);
    } catch (e) {
      failures.add('campaign download failed: $e');
      rethrow;
    } finally {
      // A superseded pass leaves its pushes to the newer one, which carries
      // the full playback state and acknowledges every push still pending.
      if (myGeneration == _contentGeneration) _flushContentSyncAcks(failures);
    }
  }

  Future<void> _downloadCampaign(
      int myGeneration, List<String> failures) async {
    // W07: bumping (not bailing out when _state is already `downloading`)
    // is deliberate -- the old `if (_state == downloading) return;` guard
    // blocked exactly the case that needed to keep working: campaign B
    // published while campaign A's download pass was still running used
    // to make B's own call return immediately without ever downloading
    // B's assets, leaving only A's (stale, and about to be superseded)
    // download pass running -- whichever completes last then wins,
    // regardless of which was actually published last. Bumping the
    // generation here lets B's own pass proceed, and lets A's pass
    // recognize at its own completion (below) that it's been superseded.
    // (The bump itself happens in _startDownloadingForCampaign.)

    Map<String, dynamic> sendLog = {
      "action": "player_logs",
      "log": "Download Campaign",
      "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
      "type": "info",
      "date_time": DateTime.now().toIso8601String(),
    };

    _mqttClientService.publish(topic, jsonEncode(sendLog));

    // Collect ALL downloadable media items (including nested sub-zones inside campaign media).
    final downloadTargets = _collectCampaignMediaItemsForDownload(
      _campaignModel?.data?.playerCampaigns ?? const [],
    );
    _downloadCount = downloadTargets.length;

    print("Total files to download: $_downloadCount");

    final campaigns = _campaignModel?.data?.playerCampaigns ?? const [];
    final hasPlayableCampaignMedia = _campaignHasPlayableMediaItems(campaigns);

    // #region agent log
    _mqttAgentDebugLog(
      'mqtt_view_model.dart:_startDownloadingForCampaign',
      'download target summary',
      {
        'downloadCount': _downloadCount,
        'campaignCount': campaigns.length,
        'hasPlayableCampaignMedia': hasPlayableCampaignMedia,
      },
      'C',
    );
    // #endregion

    if (_downloadCount > 0) {
      _state = MqttState.downloading;
      notifyListeners();
    } else if (hasPlayableCampaignMedia) {
      // W07: a newer publication has since started -- this one is stale,
      // don't let it commit state for content that's no longer current.
      if (myGeneration != _contentGeneration) {
        // Confirmed real-world symptom: a web-app-only campaign was
        // received and parsed correctly, but the screen didn't switch to
        // it for 5+ minutes with zero prior evidence of why. This guard is
        // the one place a legitimate, fresh publish_campaign's own state-
        // commit gets silently dropped -- including by
        // _monitorConnectivity's connectivity-restore path, which ALSO
        // calls this same function (using possibly-stale storedJsonObj)
        // and would bump _contentGeneration out from under this call if it
        // fires concurrently. If this line shows up right after a
        // publish_campaign that never displays, that race is confirmed.
        _debugLog(
            'campaign download: myGeneration=$myGeneration != current='
            '$_contentGeneration -- discarding this campaign\'s own state commit');
        return;
      }
      // W08: don't let a stale in-flight publication resume playback out
      // from under an active stop command -- see the matching guard in
      // the playlist download-completion path above.
      if (_state == MqttState.playerStopped) return;
      print(
          'No downloadable files; showing campaign with web/inline media '
          '(${campaigns.length} campaign(s)).');
      _debugLog('campaign download: setting campaignScreen '
          '(${campaigns.length} campaign(s), generation=$myGeneration)');
      _selectCompositionCampaignIndexIfPresent();
      _state = MqttState.campaignScreen;
      notifyListeners();
      return;
    } else {
      _state = MqttState.noContent;
      notifyListeners();
      return;
    }

    int completedDownloads = 0;
    _overallProgress = 0.0;
    _completedDownloadCount = 0;
    _currentFileProgress = 0.0;

    for (final media in downloadTargets) {
      final originalUrl = _downloadSourceUrl(media);

      if (originalUrl == null || originalUrl.isEmpty) {
        completedDownloads++;
        _overallProgress = completedDownloads / _downloadCount;
        notifyListeners();
        continue;
      }

      _completedDownloadCount = completedDownloads;
      _currentFileProgress = 0.0;
      notifyListeners();

      try {
        final localPath = await ensureLocalMediaUrl(
          originalUrl,
          onProgress: _updateCurrentFileProgress,
        );
        _applyLocalMediaPath(media, originalUrl, localPath);
        completedDownloads++;
        _overallProgress = completedDownloads / _downloadCount;
        print(
            'Overall progress: ${(_overallProgress * 100).toStringAsFixed(2)}%');
        notifyListeners();
      } catch (error) {
        print("Error downloading file: $error");
        failures.add(
            'download failed: ${Uri.tryParse(originalUrl)?.pathSegments.lastOrNull ?? originalUrl} ($error)');
        Map<String, dynamic> sendLog = {
          "action": "player_logs",
          // It said only "Download Campaign".
          "log": "A file could not be downloaded: ${_readableFileName(originalUrl)}. "
              "The screen plays it from the network meanwhile and tries the "
              "download again at the next update.",
          "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
          "type": "error",
          "date_time": DateTime.now().toIso8601String(),
        };

        _mqttClientService.publish(topic, jsonEncode(sendLog));
        // Keep original URL so campaign view can still try to load from network.
        // Don't set failure – continue and show campaign with partial downloads.
        completedDownloads++;
        _overallProgress = completedDownloads / _downloadCount;
        notifyListeners();
      }
    }

    print("All files processed.");
    // Land on a non-paused campaign now that downloads are done, instead of
    // whatever _currentIndexOfCapmaign was left at -- otherwise a Paused
    // campaign that happened to be selected before downloading kicked in
    // would still be shown once playback actually starts.
    _selectCompositionCampaignIndexIfPresent();
    if (myGeneration != _contentGeneration) {
      // W07: superseded by a newer publication -- don't commit state for
      // content that's no longer current.
      return;
    }
    if (_state == MqttState.playerStopped) {
      // W08: same guard as the other two download-completion paths -- a
      // stop command that arrived while this download was in flight must
      // not be resumed by its completion.
      return;
    }
    final campaignsAfterDownload = _campaignModel?.data?.playerCampaigns ?? const [];
    if (campaignsAfterDownload.isNotEmpty &&
        !_campaignIsPlayable(campaignsAfterDownload[_currentIndexOfCapmaign])) {
      _state = MqttState.noContent;
    } else {
      _state = MqttState.campaignScreen;
    }
    notifyListeners();
  }

  /// The URL a media item's file is downloaded from.
  String? _downloadSourceUrl(MediaItem media) {
    final type = media.mediaType?.toLowerCase();
    if (type == 'sticker' || type == 'shape') {
      return media.settings?.remoteSrc ?? media.mediaUrl;
    }
    return media.mediaUrl;
  }

  /// Points [media] at its downloaded copy.
  void _applyLocalMediaPath(
      MediaItem media, String originalUrl, String localPath) {
    final type = media.mediaType?.toLowerCase();
    if (type == 'sticker' || type == 'shape') {
      // Stickers/shapes: always store local path in settings.remoteSrc so the UI uses it at render time
      media.settings ??= Settings();
      media.settings!.remoteSrc = localPath;
      media.mediaUrl = localPath; // keep mediaUrl in sync for fallback
    } else if (media.isAd || idLooksLikeAdSlot(media.id)) {
      media.settings ??= Settings();
      if (originalUrl.startsWith('http')) {
        media.settings!.creativeUrl = originalUrl;
      }
      media.mediaUrl = localPath;
    } else {
      media.mediaUrl = localPath;
    }
  }

  bool _isNestedCampaignMediaItem(MediaItem media) {
    final type = (media.mediaType ?? '').toLowerCase();
    return type == 'campaign' ||
        type == 'composition' ||
        (media.zones != null && media.zones!.isNotEmpty);
  }

  List<MediaItem> _collectCampaignMediaItemsForDownload(
      List<Campaign> campaigns) {
    final result = <MediaItem>[];

    void visitZones(List<CampaignZone> zones) {
      for (final zone in zones) {
        final items = zone.mediaItems ?? const <MediaItem>[];
        for (final media in items) {
          // Skip purely web-based / inline media: keep remote URLs or render in-app.
          final mediaType = (media.mediaType ?? '').toLowerCase();
          if (mediaType == 'web_app_instance' ||
              mediaType == 'text/html' ||
              mediaType == 'text') {
            continue;
          }
          if (mediaType == 'content' && mediaItemIsWebAppIframe(media)) {
            continue;
          }
          if (_isNestedCampaignMediaItem(media)) {
            visitZones(media.zones ?? const <CampaignZone>[]);
            continue;
          }
          // For stickers and shapes, prefer settings.remoteSrc (the CMS's
          // real pre-rendered asset URL, populated from download_url/
          // downloadUrl) over mediaUrl -- for shapes, mediaUrl is often
          // already-synthesized inline SVG markup with nothing left to
          // download, so the inline-svg check below must run against
          // whichever URL is actually selected here, not raw mediaUrl.
          String? url;
          if (media.isAd || idLooksLikeAdSlot(media.id)) {
            url = media.adCreativeUrl;
          } else if (mediaType == 'sticker' || mediaType == 'shape') {
            url = media.settings?.remoteSrc ?? media.mediaUrl;
          } else {
            url = media.mediaUrl;
          }
          if (url == null || url.isEmpty || url.contains('<svg')) {
            continue;
          }
          result.add(media);
        }
      }
    }

    for (final c in campaigns) {
      visitZones(c.zones ?? const <CampaignZone>[]);
    }
    return result;
  }

  bool _campaignHasPlayableMediaItems(List<Campaign> campaigns) {
    for (final campaign in campaigns) {
      if (campaign.isPaused == true) continue;
      final zones = campaign.zones;
      if (zones == null || zones.isEmpty) continue;

      bool zoneHasMedia(List<CampaignZone> zoneList) {
        for (final zone in zoneList) {
          final items = zone.mediaItems;
          if (items != null && items.isNotEmpty) return true;
        }
        return false;
      }

      if (zoneHasMedia(zones)) return true;
    }
    return false;
  }

  /// Downloads [url] to local storage and returns the cached file path, or
  /// the original URL if every retry failed. Public so widgets (e.g.
  /// VideoPlayerWidget) can self-heal a video that reaches them as a raw
  /// network URL -- because the upstream campaign-wide download pass
  /// missed it, or a retry is worth it -- instead of streaming it directly
  /// over the network on every play, which is slow and can hang for tens
  /// of seconds on a flaky connection.
  Future<String> ensureLocalMediaUrl(String url,
      {void Function(int received, int total)? onProgress}) async {
    final trimmed = url.trim();

    if (trimmed.startsWith('<svg') ||
        (trimmed.contains('<svg') && trimmed.contains('</svg>'))) {
      return trimmed;
    }

    String fullUrl = trimmed;
    if (trimmed.startsWith('/') &&
        !trimmed.startsWith('http://') &&
        !trimmed.startsWith('https://')) {
      fullUrl = '$apiOrigin$trimmed';
      print('Converting relative path to full URL: $trimmed -> $fullUrl');
    }

    if (!fullUrl.startsWith('http://') && !fullUrl.startsWith('https://')) {
      if (fullUrl.startsWith('/Users') ||
          fullUrl.startsWith('/tmp') ||
          fullUrl.startsWith('/var')) {
        return fullUrl;
      }
      // Otherwise, it might be a relative path we couldn't resolve
      return fullUrl;
    }

    final filePath = await _cacheFilePathFor(fullUrl);
    final exists = await File(filePath).exists();
    if (exists) {
      print('File already exists: $filePath');
      return filePath;
    }

    // W11: this used to run the *whole* URL through Uri.encodeFull, which
    // re-encodes already-valid percent-escapes too -- confirmed to turn
    // "video%20one.mp4?token=a%2Fb" into "video%2520one.mp4?token=a%252Fb".
    // That silently corrupts any URL that arrived already correctly
    // encoded, in particular a signed query parameter: a %2F inside a
    // signature becoming %252F invalidates it against whatever backend
    // verifies it, turning a previously-working asset into a 404/403.
    // The actual, confirmed real-world problem is narrower: a literal
    // unencoded space in a CMS asset path (e.g.
    // "/_next/static/media/Leaf 4.6bb812d5.svg") is invalid in the actual
    // HTTP request line, which made the download fail silently for every
    // asset whose filename happened to contain one ("some stickers load,
    // some don't" -- all 10 counted as "downloaded" in the progress UI
    // regardless, since a failed download still increments that counter --
    // see the catch block further down in this file). Encoding only
    // whitespace characters -- never touching an existing "%" escape, or
    // any other already-valid URI character -- fixes that specific,
    // confirmed problem without corrupting everything else.
    String downloadUrl = encodeUrlWhitespaceOnly(fullUrl);
    try {
      Uri.parse(downloadUrl);
    } catch (_) {
      // Still-illegal percent encoding (e.g. a lone "%" not followed by two
      // hex digits) despite the whitespace fix above -- escape any bare "%"
      // so the URL is at least parseable, without touching % sequences
      // that are already valid.
      downloadUrl = downloadUrl.replaceAllMapped(
          RegExp(r'%(?![0-9A-Fa-f]{2})'), (_) => '%25');
    }

    // W10: connectTimeout bounds a hanging-headers stall (connection
    // opens but the server never responds); receiveTimeout bounds a
    // hanging-body stall (gap between received chunks). Neither alone
    // bounds a slow-but-steady trickle transfer that never gaps long
    // enough to trip receiveTimeout -- the outer .timeout() below on the
    // whole download call is the actual overall deadline for that case.
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
    ));
    // Unique per call (not a fixed "$filePath.part"): two concurrent
    // callers resolving the same URL (W09 -- "concurrent requests for one
    // asset") each get their own temp file, so neither can corrupt the
    // other's write, and a stale .part left by a previous crashed run
    // can't collide with a fresh attempt either.
    final tempPath = '$filePath.${DateTime.now().microsecondsSinceEpoch}.part';
    const maxAttempts = 3;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      print(
          'Downloading from URL: $downloadUrl to $filePath (attempt $attempt/$maxAttempts)');
      try {
        // Temp file + atomic rename (W09): an interruption mid-download can
        // no longer leave a corrupt file at $filePath that a later call
        // would treat as already-cached via the exists() check above.
        await dio.download(
          downloadUrl,
          tempPath,
          onReceiveProgress: (received, total) {
            if (total > 0) onProgress?.call(received, total);
          },
        ).timeout(const Duration(minutes: 5)); // W10: overall deadline
        await File(tempPath).rename(filePath);
        print('Download complete: $filePath');
        return filePath;
      } catch (e) {
        print('Error downloading $downloadUrl (attempt $attempt/$maxAttempts): $e');
        try {
          if (await File(tempPath).exists()) await File(tempPath).delete();
        } catch (_) {}
        if (attempt >= maxAttempts) {
          // Out of retries -- return the original URL so the widget can try
          // to stream it directly as a last resort.
          return fullUrl;
        }
        await Future.delayed(const Duration(seconds: 2));
      }
    }
    return fullUrl;
  }

  Future<void> requestStoragePermission() async {
    var status = await Permission.storage.status;
    if (!status.isGranted) {
      var result = await Permission.storage.request();
      if (result.isGranted) {
        print('Storage permission granted');
      } else {
        print('Storage permission denied');
        throw Exception('Storage permission not granted');
      }
    }

    // For Android 11 and above
    if (Platform.isAndroid &&
        await Permission.manageExternalStorage.isGranted == false) {
      var result = await Permission.manageExternalStorage.request();
      if (result.isGranted) {
        print('External storage management permission granted');
      } else {
        print('External storage management permission denied');
        throw Exception('External storage management permission not granted');
      }
    }
  }

  // ── content-addressed media cache (W02 / W09) ───────────────────────────
  // The cache filename used to be extracted straight from the URL's own
  // basename (split on '/', strip a small set of characters) and written
  // under the user's real Downloads/Documents folder. That had two
  // separate problems:
  //   W02 - the decoded URL was only ever split on forward slash, so a
  //   backslash arriving from a source URL (e.g. a percent-encoded
  //   "..%5Coutside.mp4") passed straight through -- Windows treats a
  //   backslash as a path separator regardless of how the extraction code
  //   split the string, so that filename could write outside the intended
  //   directory. Reserved Windows device names and trailing dots weren't
  //   rejected either.
  //   W09 - two different URLs that happen to share a final path segment
  //   (e.g. .../a/video.mp4 and .../b/video.mp4) shared one cache file, an
  //   existing file was trusted on name+existence alone with no content
  //   identity/version check, and downloads wrote directly to the final
  //   path -- an interrupted write left a corrupt file that looked cached.
  //
  // The fix: the cache key is a hash of the *whole source URL*, not its
  // basename (different URLs can never collide), the extension is
  // extracted separately and validated against a strict whitelist (a
  // hash + a whitelisted 1-8 character extension can never contain a
  // path separator, a ".." segment, or resolve to a reserved device
  // name), the cache lives in a dedicated app-private directory instead
  // of the user's real Downloads/Documents, and writes land in a ".part"
  // temp file first, atomically renamed into place only once the download
  // actually completes -- so a crash/interruption mid-download can never
  // leave a corrupt file at the final path that a later run would treat
  // as already cached.

  Directory? _cacheRootCached;

  // A dedicated, app-private cache directory -- not the user's real
  // Downloads/Documents folder (W09), so cached media can never collide
  // with, be tampered with by, or be mistaken for the user's own files,
  // and a future eviction policy can safely operate on this directory
  // alone.
  /// Forgets everything this screen was given to play: what is on screen,
  /// the saved copy it restores from, its triggers, its downloaded files,
  /// and the broker's retained campaign for its player code.
  Future<void> _wipeContent(String why) async {
    _debugLog('wiping content: $why');
    // Any download pass still running is now stale and won't commit.
    ++_contentGeneration;
    _timerOfCampaign?.cancel();
    _timerOfCampaign = null;
    _timer?.cancel();
    _timer = null;
    _currentIndexOfCapmaign = 0;
    _currentIndex = 0;
    _campaignModel = null;
    _playListModel = null;
    storedJsonObj = {};
    _pendingContentSyncAcks.clear();
    interactivity.setList(
        InteractivityModel(action: '', interactivity: const [], raw: const {}));
    if (globleTopic.isNotEmpty) _mqttClientService.clearRetained(globleTopic);
    // The campaign and playlist views can't render without their model.
    if (_state != MqttState.pairedScreen) _state = MqttState.noContent;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('jsonObj');
    await prefs.remove(_interactivityPrefsKey);
    try {
      final dir = await _cacheRootDirectory();
      _cacheRootCached = null;
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      _debugLog('wiping content: could not delete media cache -- $e');
    }
  }

  Future<Directory> _cacheRootDirectory() async {
    if (_cacheRootCached != null) return _cacheRootCached!;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/media_cache');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheRootCached = dir;
    return dir;
  }

  /// Resolves the safe, content-addressed cache path for [url]. Every
  /// download/reuse call site must go through this -- never build a cache
  /// path from a URL's raw basename directly. The actual filename logic
  /// lives in cache_path_utils.dart (pure, unit-tested independently of
  /// this class).
  Future<String> _cacheFilePathFor(String url, {String? mediaType}) async {
    final name = cacheFilenameFor(url, mediaType: mediaType);
    final root = await _cacheRootDirectory();
    return '${root.path}/$name';
  }

  // Keyed by the resolved cache path (not the raw URL) so two different
  // URLs that happen to resolve to the same content-addressed path (i.e.
  // literally the same URL) share one in-flight download instead of two
  // concurrent writers racing on the same temp file (W09 -- "concurrent
  // requests for one asset").
  final Map<String, Future<String>> _inFlightCacheDownloads = {};

  /// Downloads [url] to its content-addressed cache path via a temp file
  /// plus atomic rename, so an interrupted write can never leave a
  /// corrupt file at the final path (W09). Returns the final path.
  /// Reuses an existing completed file without re-downloading -- a real
  /// freshness check needs a server-provided version/hash (see W09's
  /// backend-dependency note); this only guards against a *different* URL
  /// reusing another URL's file, not the same URL's bytes changing
  /// upstream.
  Future<String> _downloadToCache(
    String url, {
    String? mediaType,
    void Function(int received, int total)? onProgress,
  }) async {
    final finalPath = await _cacheFilePathFor(url, mediaType: mediaType);
    if (await File(finalPath).exists()) {
      return finalPath;
    }
    final existing = _inFlightCacheDownloads[finalPath];
    if (existing != null) {
      return existing;
    }
    final future = _downloadToCacheUncached(url, finalPath, onProgress);
    _inFlightCacheDownloads[finalPath] = future;
    try {
      return await future;
    } finally {
      _inFlightCacheDownloads.remove(finalPath);
    }
  }

  Future<String> _downloadToCacheUncached(
    String url,
    String finalPath,
    void Function(int received, int total)? onProgress,
  ) async {
    // Unique per attempt (not just "$finalPath.part"): even with the
    // in-flight dedup above, a previous crashed run could have left a
    // stale .part file around, and this guarantees a fresh download never
    // collides with it.
    final tempPath =
        '$finalPath.${DateTime.now().microsecondsSinceEpoch}.part';
    // W10: see the matching comment on the Dio instance in
    // ensureLocalMediaUrl -- connect/receive timeouts plus an outer overall
    // deadline, so a single unresponsive asset can't strand playback
    // preparation indefinitely.
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
    ));
    try {
      await dio.download(
        url,
        tempPath,
        onReceiveProgress: (received, total) {
          if (total > 0) onProgress?.call(received, total);
        },
      ).timeout(const Duration(minutes: 5));
      // Rename is atomic on the same volume (both paths share the cache
      // root), so a reader can never observe a partially-written file at
      // the final path.
      await File(tempPath).rename(finalPath);
      return finalPath;
    } catch (e) {
      try {
        if (await File(tempPath).exists()) await File(tempPath).delete();
      } catch (_) {}
      rethrow;
    }
  }

  // W17: reportAdProofOfPlay's catch block used to just print and drop the
  // report on any HTTP/network error -- a slot that failed to report during
  // a network blip was simply never recorded, with nothing to ever retry
  // it. This persists a failed report (SharedPreferences, capped size, one
  // entry per dedupKey so repeated failures for the same slot don't pile
  // up duplicates) and drains it opportunistically: on connectivity
  // restore (_monitorConnectivity's own reachability listener already
  // fires exactly when this becomes worth retrying) and once at startup.
  //
  // What this does NOT establish: proof the server actually recorded a
  // given report exactly once. postData treats any non-throwing response as
  // success with no receipt/idempotency key echoed back, so if a request
  // reached the server and it failed only on the response round-trip (e.g.
  // the connection dropped after the server committed it), a queued retry
  // could cause a real server-side duplicate. That needs a backend-side
  // idempotency contract this player can't unilaterally create.
  static const String _kAdProofOfPlayQueueKey = 'ad_proof_of_play_retry_queue';
  static const int _kMaxQueuedAdProofOfPlay = 500;

  Future<void> reportAdProofOfPlay(AdProofOfPlayRequest request) async {
    // Signage under a kiosk campaign is not seen by anyone: not a play. (The
    // zone already cuts an ad when a kiosk covers it; that partial play, sent
    // as the kiosk opens, is kept.)
    if (kioskCovering && request.status == 'completed') {
      _debugLog('[AdPoP] Skipped: a kiosk campaign covers the screen');
      return;
    }
    final url = '$baseurl$adCampaignProofOfPlayPath';
    if (playerCode.isEmpty) {
      print('[AdPoP] Skipped: player_code is empty (POST $url)');
      return;
    }
    final sent = await _postAdProofOfPlay(request);
    if (!sent) {
      await _enqueueFailedAdProofOfPlay(request);
    }
  }

  Future<bool> _postAdProofOfPlay(AdProofOfPlayRequest request) async {
    final url = '$baseurl$adCampaignProofOfPlayPath';
    try {
      final body = request.toJson();
      print('[AdPoP] POST $url');
      print('[AdPoP] Payload: $body');
      final response = await ApiRepository().postData(
        adCampaignProofOfPlayPath,
        body,
        null,
      );
      print('[AdPoP] Response: $response');
      print('[AdPoP] Report sent successfully');
      return true;
    } catch (e, st) {
      print('[AdPoP] HTTP/network error: $e');
      print('[AdPoP] Stack: $st');
      return false;
    }
  }

  Future<void> _enqueueFailedAdProofOfPlay(AdProofOfPlayRequest request) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList(_kAdProofOfPlayQueueKey) ?? [];
      final queue = raw
          .map((e) {
            try {
              return AdProofOfPlayRequest.fromJson(
                  jsonDecode(e) as Map<String, dynamic>);
            } catch (_) {
              return null;
            }
          })
          .whereType<AdProofOfPlayRequest>()
          .toList();
      queue.removeWhere((q) => q.dedupKey == request.dedupKey);
      queue.add(request);
      // Bounded, oldest-dropped-first -- this is best-effort delivery, not a
      // durable audit log; an unbounded queue on a device that's offline for
      // a long stretch would otherwise grow forever.
      while (queue.length > _kMaxQueuedAdProofOfPlay) {
        queue.removeAt(0);
      }
      await prefs.setStringList(
        _kAdProofOfPlayQueueKey,
        queue.map((q) => jsonEncode(q.toJson())).toList(),
      );
      print('[AdPoP] Queued for retry (queue size=${queue.length}): '
          '${request.dedupKey}');
    } catch (e) {
      print('[AdPoP] Failed to persist retry queue entry: $e');
    }
  }

  /// Drains the persisted proof-of-play retry queue -- called on
  /// connectivity restore and once at startup. Each entry is attempted at
  /// most once per call; a still-failing entry stays queued for the next
  /// call instead of being retried in a tight loop against a network that
  /// just proved it's still down.
  Future<void> retryQueuedAdProofOfPlay() async {
    List<String> raw;
    try {
      final prefs = await SharedPreferences.getInstance();
      raw = prefs.getStringList(_kAdProofOfPlayQueueKey) ?? [];
    } catch (e) {
      print('[AdPoP] retryQueuedAdProofOfPlay: failed to read queue: $e');
      return;
    }
    if (raw.isEmpty) return;

    print('[AdPoP] Retrying ${raw.length} queued proof-of-play report(s)');
    final stillFailed = <String>[];
    for (final entry in raw) {
      AdProofOfPlayRequest? request;
      try {
        request =
            AdProofOfPlayRequest.fromJson(jsonDecode(entry) as Map<String, dynamic>);
      } catch (_) {
        continue; // corrupt entry -- drop it, nothing to retry
      }
      final sent = await _postAdProofOfPlay(request);
      if (!sent) stillFailed.add(entry);
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      if (stillFailed.isEmpty) {
        await prefs.remove(_kAdProofOfPlayQueueKey);
      } else {
        await prefs.setStringList(_kAdProofOfPlayQueueKey, stillFailed);
      }
    } catch (e) {
      print('[AdPoP] retryQueuedAdProofOfPlay: failed to save queue: $e');
    }
  }

  Future<void> _checkPairingStatus() async {
    Map<String, dynamic> requestBody;

    if (Platform.isAndroid) {
      requestBody = {
        "platform": "android",
        "macAddress": [
          {"mac": macAddresses['wlan0'] ?? "123123", "interface": "wlan0"},
          {"mac": macAddresses['eth0'] ?? "123213", "interface": "eth0"}
        ]
      };
    } else if (Platform.isIOS || Platform.isMacOS) {
      final uuid = Platform.isIOS
          ? await getDeviceIdentifiers()
          : (await getDeviceIdentifiersForMac())?["uuid"];

      requestBody = {"platform": "ios", "uuid": uuid ?? "unknown"};
      print(requestBody);
    } else if (Platform.isWindows) {
      requestBody = {"platform": "windows", "uuid": await getDeviceID()};
      print("windows$requestBody");
    } else if (Platform.isLinux) {
      requestBody = {"platform": "linux", "uuid": await getDeviceIDForLinux()};
      print("windows$requestBody");
    } else {
      debugPrint("Unsupported platform");

      return;
    }

    debugPrint("Request body: $requestBody");

    try {
      final response = await ApiRepository().postData(
        "player/connection/",
        requestBody,
        null,
      );
      final jsonResponse = jsonEncode(response);

      SharedPreferences prefs = await SharedPreferences.getInstance();
      bool isSaved = await prefs.setString('apiResponse', jsonResponse);
      print("check status ::::$isSaved");

      // Also captured HERE, not only in retrieveStoredResponse(). That one
      // reads a response saved by a PREVIOUS launch, so a freshly paired
      // device had no tags, name or location until it was restarted -- and
      // player_name / player_tag / location restrictions were evaluated
      // against empty values on exactly the devices most likely to be under
      // test. Capturing at both ends means it is populated from the moment
      // the device knows who it is.
      if (response is Map<String, dynamic>) {
        _captureRestrictionContext(response);
      }

      _topic = response["player_code"] ?? "";

      if (_topic.isEmpty) {
        debugPrint("Warning: player_code is empty or null in API response");
        _state = MqttState.failure;
        notifyListeners();
        return;
      }

      globleTopic = _topic;
      if (response is Map<String, dynamic>) {
        await _applyConnectionSettings(response);
      }

      // The MQTT socket is normally connected by the backend-reachability
      // listener in _monitorConnectivity(), but that's an independent async
      // race against this pairing check -- on Windows, getSystemDataForWindows()
      // calls _checkPairingStatus() directly from the constructor path with no
      // guarantee that listener has fired yet. If it hasn't, subsibeMessage()
      // below calls into a client that was never told to connect, which
      // throws and gets swallowed by the catch block as if the pairing
      // request itself had failed -- leaving the state stuck on
      // "connecting" even though this HTTP response came back fine.
      if (!_mqttClientService.isConnected) {
        _debugLog('_checkPairingStatus: MQTT not connected yet, connecting before subscribe');
        await _mqttClientService.connect();
      } else if (!_mqttClientService.hasWillFor(globleTopic)) {
        // Connected before the player code was known, so with no Last Will:
        // closing the player would leave the CMS showing it online (and
        // Synced) indefinitely. Reconnect once so the will is registered.
        _debugLog('_checkPairingStatus: no Last Will for $globleTopic, reconnecting to register it');
        await _mqttClientService.connect();
      }

      subsibeMessage(_topic);
      _announceRemoteViewV2();
      _mqttClientService.publish(
        '$globleTopic/player_status',
        jsonEncode({'status': 'online'}),
      );
      _debugLog(
          '_checkPairingStatus: published online presence to $globleTopic/player_status');
      _debugLog('_checkPairingStatus: publishing deviceInfoMap to $globleTopic: ${jsonEncode(deviceInfoMap)}');
      publishMessage(globleTopic, jsonEncode(deviceInfoMap));

      // Reset retry counter on successful connection
      _pairingRetryCount = 0;

      if (response["paired"] == false &&
          response["action"] == "action_stop_player") {
        // PLAYER_STOP_REASON_CONTRACT: this player IS paired -- the backend
        // stopped it for a licence/subscription/account reason, which is
        // completely different from never having been paired at all.
        // Deliberately does NOT touch storeState/prefs (that would make
        // action_setup_player's `storeState == false` gate re-run
        // _checkPairingStatus and, worse, would make the pairedScreen QR
        // code briefly flash on every resume too), does NOT call
        // _stopPeriodicReporting() (the player is still up and reporting
        // fine, it's just not displaying anything), and does NOT clear any
        // cached campaign/media state -- _getScreenForState swapping to
        // PlayerStoppedView is what actually stops the content from
        // showing; nothing underneath it is torn down, so a resume is
        // instant. An unrecognised reason value still lands here and is
        // handled generically by PlayerStoppedView -- never falls through
        // to the pairing-code screen.
        _stopReason = (response["reason"] ?? "").toString();
        _state = MqttState.playerStopped;

        // Same poll-until-resumed mechanism as the unpaired case below --
        // per the contract there's no push on restore, only the next poll.
        _pairingPollTimer ??=
            Timer.periodic(const Duration(seconds: 10), (_) async {
          await _checkPairingStatus();
        });
      } else if (response["paired"] == false) {
        print("this is state screeen ${response["paired"]}");
        // Arriving at the pairing code from anywhere else means this screen
        // was deleted or unpaired in the CMS (or reinstalled). Its old
        // content must not come back once it is paired again, and the player
        // code is derived from the device, so a re-paired screen subscribes
        // to the same topic and the broker would replay the old retained
        // campaign. Set before any await so a retained push arriving now
        // already sees the pairing screen and is ignored.
        final enteringPairing = _state != MqttState.pairedScreen;
        _stopPeriodicReporting();
        _state = MqttState.pairedScreen;
        if (enteringPairing) await _wipeContent('player is not paired');

        await prefs.setBool('storeState', response["paired"]);
        storeState = false;

        _pairingPollTimer ??=
            Timer.periodic(const Duration(seconds: 10), (_) async {
          await _checkPairingStatus();
        });
      } else if (response["paired"] == true) {
        _stopReason = null;
        _pairingPollTimer?.cancel();
        _pairingPollTimer = null;
        // A healthy player must keep asking, or it never finds out it has
        // been stopped. The fast poll above exists only to notice a RESUME;
        // cancelling it here left a running player asking nothing at all, so
        // a licence removed while it was playing was invisible until the app
        // happened to restart or reconnect. Reported as "removed the licence
        // and the player showed no reason at all".
        _startStatusPoll();

        // Persist paired=true so the action_setup_player handler's
        // `storeState == false` gate (mqtt_view_model.dart ~2280) stops
        // re-running this whole pairing check on every subsequent
        // action_setup_player message from the broker. Without this, storeState
        // stayed false forever once a device had ever been unpaired, so every
        // action_setup_player echo re-ran _checkPairingStatus and forced
        // _state back to MqttState.noContent below -- blanking whatever
        // campaign/video was actively playing, repeatedly, which is what
        // looked like "video not playing".
        await prefs.setBool('storeState', true);
        storeState = true;

        final plan = pairedConfirmationPlan(_state,
            reporting: _heartbeatTimer != null,
            hasCampaign: _campaignModel != null,
            hasPlaylist: _playListModel != null);
        if (plan.startReporting) _startPeriodicReporting();
        _state = plan.state;
      } else {
        _state = MqttState.failure;
      }
      notifyListeners();
    } catch (error) {
      debugPrint("Error during pairing check: $error");
      // This catch is what puts the player on the "Connecting..." screen,
      // and until now it only ever explained itself through debugPrint --
      // invisible in a release build. That made every "it won't connect"
      // report (notably: works on Wi-Fi, stuck on Connecting over
      // Ethernet) an unreadable black box: no way to tell a DNS failure
      // from a TLS failure from a timeout from an HTTP 4xx/5xx, which are
      // four completely different problems with four different fixes.
      // The error's runtimeType matters as much as its message here --
      // SocketException vs HandshakeException vs TimeoutException is
      // exactly the distinction that identifies an Ethernet-specific
      // network fault.
      _debugLog('_checkPairingStatus FAILED: ${error.runtimeType} -- $error '
          '(retryCount=$_pairingRetryCount state=$_state)');

      // Don't restart or retry if already on the pairing screen, or
      // currently stopped -- both already have _pairingPollTimer quietly
      // retrying every 10s, so a transient network error here shouldn't
      // force a disruptive full app restart on top of that.
      if (_state == MqttState.pairedScreen ||
          _state == MqttState.playerStopped) {
        debugPrint(
            "Device is already paired or stopped. Skipping retry and restart.");
        return;
      }

      _pairingRetryCount++;

      // Check if error is a 500 server error
      final errorString = error.toString();
      final isServerError = errorString.contains('500') ||
          errorString.contains('Error During Communication');

      if (isServerError && _pairingRetryCount >= _maxPairingRetries) {
        debugPrint(
            "Max retries ($_maxPairingRetries) reached for pairing check. "
            "Attempting restartApp (no confirmed Windows handler -- see "
            "restartApp) and falling back to periodic recovery polling "
            "regardless of whether that actually restarts anything.");
        _pairingRetryCount = 0; // Reset counter
        await Future.delayed(const Duration(seconds: 2));
        await restartApp();
        // W21: if restartApp actually works on this platform, the process
        // is about to end anyway and this never matters. If it's a no-op
        // (confirmed: no matching Windows handler), this is what actually
        // recovers the device instead of leaving it stuck forever.
        _state = MqttState.connectionScreen;
        notifyListeners();
        _pairingPollTimer ??=
            Timer.periodic(const Duration(seconds: 10), (_) async {
          await _checkPairingStatus();
        });
        return;
      }

      // Retry with exponential backoff
      if (_pairingRetryCount < _maxPairingRetries) {
        final delaySeconds = _pairingRetryCount * 2; // 2, 4, 6 seconds
        debugPrint(
            "Retrying pairing check in $delaySeconds seconds (attempt $_pairingRetryCount/$_maxPairingRetries)");
        await Future.delayed(Duration(seconds: delaySeconds));
        // Retry the pairing check
        _state = MqttState.connectionScreen;
        notifyListeners();
        await _checkPairingStatus();
        return;
      }

      // W21: retries exhausted for a non-server error (DNS failure, generic
      // timeout, unreachable host, etc.) -- this used to just show
      // connectionScreen and stop, with nothing ever calling
      // _checkPairingStatus() again until some unrelated external trigger
      // (a connectivity-change event, a manual restart) happened to fire.
      // A fresh player could stay stuck on "connecting" indefinitely.
      // Falling back to the same periodic-poll recovery used for the
      // paired:false/playerStopped cases means this is never a dead end.
      _state = MqttState.connectionScreen;
      debugPrint("Error: $error");
      _pairingPollTimer ??=
          Timer.periodic(const Duration(seconds: 10), (_) async {
        await _checkPairingStatus();
      });
    }

    // Reset retry counter on success
    _pairingRetryCount = 0;
    notifyListeners();
  }

  void subsibeMessage(String topic) {
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot subscribe - topic is empty');
      return;
    }
    // {topic}/# also brings the retained {topic}/kiosk schedule.
    _mqttClientService.subscribe(topic);
    KioskCampaignService.instance.start(topic);
  }

  void publishMessage(String topic, String message) {
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot publish - topic is empty');
      return;
    }
    _mqttClientService.publish(topic, message);
  }

  Future<void> restartApp() async {
    try {
      await _channel.invokeMethod('com.example/restartApp');
    } catch (e) {
      // W21: was `on PlatformException catch` only -- a channel with no
      // matching native-side handler at all (confirmed: no handler for
      // this method in the Windows runner) throws MissingPluginException,
      // a different type that specific clause never caught, so this could
      // propagate as an unhandled error out of an already-in-progress
      // catch block in _checkPairingStatus. Catching broadly here is what
      // actually makes this a safe no-op on a platform without a handler,
      // instead of a second, unrelated crash on top of the original error.
      print("Failed to restart app: $e");
    }
  }

  String? _msg;
  String? get msg => _msg;
  String? _key;
  String? get key => _key;
  double? tapX;
  double? tapY;

  // Retry counter for pairing status check
  int _pairingRetryCount = 0;
  static const int _maxPairingRetries = 3;

  // Polls _checkPairingStatus while stuck on the pairing/QR screen instead of
  // relying solely on the backend pushing an action_setup_player MQTT
  // message once the device is paired in the CMS. That push is a single,
  // unacknowledged, best-effort message -- if it's ever missed (subscribe
  // timing, broker hiccup, or the pairing action landing on a different
  // environment's backend than this build talks to), the device sat on the
  // pairing screen forever with no way to recover except an app restart,
  // which looked identical to "player not connecting" from the CMS side.
  Timer? _pairingPollTimer;

  /// Slow poll that runs while the player is healthy, so a stop issued by
  /// the backend is actually noticed.
  ///
  /// PLAYER_STOP_REASON_CONTRACT assumes the player keeps asking
  /// /v1/player/connection on its normal cadence -- that is how both the
  /// stop and the later resume reach it, since neither is pushed. A paired
  /// player polled nothing, so removing a licence changed nothing on screen
  /// until the next restart.
  ///
  /// Deliberately does NOT call _checkPairingStatus: that re-persists
  /// pairing state, republishes device info and re-subscribes, none of which
  /// should happen once a minute underneath content that is playing fine.
  /// This only looks for a stop, and hands over to the existing fast poll if
  /// it finds one.
  Timer? _statusPollTimer;

  void _startStatusPoll() {
    _statusPollTimer ??=
        Timer.periodic(const Duration(seconds: 60), (_) async {
      // While stopped, the 10s pairing poll is already running and is the
      // one that detects a resume -- no need for both.
      if (_state == MqttState.playerStopped) return;
      try {
        Map<String, dynamic> requestBody;
        if (Platform.isAndroid) {
          requestBody = {
            "platform": "android",
            "macAddress": [
              {"mac": macAddresses['wlan0'] ?? "123123", "interface": "wlan0"},
              {"mac": macAddresses['eth0'] ?? "123213", "interface": "eth0"}
            ]
          };
        } else if (Platform.isLinux) {
          requestBody = {
            "platform": "linux",
            "uuid": await getDeviceIDForLinux()
          };
        } else if (Platform.isWindows) {
          requestBody = {"platform": "windows", "uuid": await getDeviceID()};
        } else {
          return;
        }

        final response = await ApiRepository().postData(
          "player/connection/",
          requestBody,
          null,
        );
        if (response is! Map<String, dynamic>) return;

        // Attributes are free here -- this response carries the same tags,
        // name and location the restriction rules are evaluated against.
        _captureRestrictionContext(response);
        // A Configuration save whose MQTT message was missed (offline,
        // broker restart) is picked up here; an unchanged revision is a no-op.
        await _applyConnectionSettings(response, onlyIfChanged: true);

        if (response["paired"] == false &&
            response["action"] == "action_stop_player") {
          _stopReason = (response["reason"] ?? "").toString();
          _debugLog('status poll: backend stopped this player '
              '(reason=$_stopReason)');
          _state = MqttState.playerStopped;
          notifyListeners();
          // Hand over to the fast poll so the resume is picked up promptly.
          _pairingPollTimer ??=
              Timer.periodic(const Duration(seconds: 10), (_) async {
            await _checkPairingStatus();
          });
        }
      } catch (error) {
        // A failed status poll must never interrupt playback; the next tick
        // tries again.
        _debugLog('status poll failed: $error');
      }
    });
  }

  // Screens that report taps/keys themselves (the no-content view) still
  // call these, but they only record the value now. Interactivity is driven
  // from MqttProvider's one app-wide listener, straight into [interactivity],
  // so a tap or key that reaches two listeners can't fire a trigger twice.
  /// A line in the CMS Events tab (player_logs). The backend's screen health
  /// reads some of them (a frozen web page, see WBViewWidget).
  /// A media file's name for a log line people read: the last part of its
  /// URL, decoded, without the id prefixes storage adds.
  static String _readableFileName(String url) {
    final last = Uri.tryParse(url)?.pathSegments.lastOrNull ?? url;
    final decoded = Uri.decodeComponent(last);
    final cleaned = decoded.replaceFirst(
        RegExp(r'^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}-?)+'), '');
    return cleaned.trim().isEmpty ? 'a media file' : '"${cleaned.trim()}"';
  }

  void reportPlayerLog(String message, String type) {
    if (topic.isEmpty) return;
    _mqttClientService.publish(
        topic,
        jsonEncode({
          'action': 'player_logs',
          'log': message,
          'type': type,
          'date_time': DateTime.now().toIso8601String(),
        }),
        retain: false);
  }

  /// Last resort of the frozen web page watchdog.
  Future<void> rebootForFrozenContent() => deviceSettings.rebootDeviceForWindows();

  /// The web app SDK host and plugins need these from the player.
  void _wireAppSdk() {
    AppSdkController.instance.env = AppSdkEnvironment(
      playerId: () => _devicePlayerId ?? '',
      playerName: () => _devicePlayerName.isEmpty ? '' : _devicePlayerName.first,
      playerVersion: () =>
          '${devicesinfo["player_version"] ?? ''}'.replaceFirst('Version: ', ''),
      playerTags: () => List<String>.from(_devicePlayerTags),
      location: () {
        final lat = devicesinfo['latitude'];
        final lng = devicesinfo['longitude'];
        if (lat is! num || lng is! num || (lat == 0 && lng == 0)) return null;
        return {'lat': lat.toDouble(), 'lng': lng.toDouble(), 'src': 'gps'};
      },
      publish: (message) {
        if (topic.isEmpty) return;
        _mqttClientService.publish(topic, jsonEncode(message), retain: false);
      },
      connected: () => topic.isNotEmpty && _mqttClientService.isConnected,
      stopCurrentCampaign: stopCurrentCampaign,
      triggerLocalApi: (value, params) =>
          interactivity.fireLocalApi(value, condition: 'local_api app $value').isNotEmpty,
    );
  }

  /// `signage.stopCurrentCampaign` (and `stopThisItem` with its campaign):
  /// the rotation moves on to the next item now.
  void stopCurrentCampaign() {
    if (_state != MqttState.campaignScreen) return;
    _debugLog('stopCurrentCampaign requested by a web app');
    _timerOfCampaign?.cancel();
    _updateIndexForCampain();
  }

  String? _devicePlayerId;

  DateTime? _lastPlaybackRequestAt;

  // Player Configuration -> Connectivity -> "Content update interval": the
  // screen asks for its content again every so many seconds, a safety net
  // for a push it missed (Android and Linux do the same). "realtime" (or no
  // value) sends nothing. Windows ignored the setting.
  static const _contentUpdateIntervalKey = 'content_update_interval_s';
  int? _contentUpdateIntervalSeconds;
  Timer? _contentSyncTimer;
  DateTime _lastIntervalRequest = DateTime.now();

  Future<void> _applyContentUpdateInterval(Object? value) async {
    int? seconds;
    if (value is Map) {
      final raw = value['interval'];
      if (raw != null && raw.toString() != 'realtime') {
        final n = int.tryParse(raw.toString());
        if (n != null && n >= 1 && n <= 86400) seconds = n;
      }
    }
    _contentUpdateIntervalSeconds = seconds;
    final prefs = await SharedPreferences.getInstance();
    if (seconds == null) {
      await prefs.remove(_contentUpdateIntervalKey);
    } else {
      await prefs.setInt(_contentUpdateIntervalKey, seconds);
    }
    _startContentSyncLoop();
  }

  Future<void> _restoreContentUpdateInterval() async {
    final prefs = await SharedPreferences.getInstance();
    _contentUpdateIntervalSeconds = prefs.getInt(_contentUpdateIntervalKey);
    _startContentSyncLoop();
  }

  void _startContentSyncLoop() {
    _contentSyncTimer?.cancel();
    _contentSyncTimer = null;
    if (_contentUpdateIntervalSeconds == null) return;
    _lastIntervalRequest = DateTime.now();
    _contentSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final seconds = _contentUpdateIntervalSeconds;
      if (seconds == null) return;
      if (DateTime.now().difference(_lastIntervalRequest).inSeconds < seconds) return;
      _lastIntervalRequest = DateTime.now();
      requestPlayback(reason: 'content update interval');
    });
  }

  /// Asks the backend to re-send this screen's current content
  /// (request_playback, as Linux and Android do). The backend answers at most
  /// once a minute per screen, so requests closer together are not sent.
  void requestPlayback({required String reason}) {
    if (topic.isEmpty || !_mqttClientService.isConnected) return;
    final now = DateTime.now();
    final last = _lastPlaybackRequestAt;
    if (last != null && now.difference(last) < const Duration(seconds: 60)) {
      return;
    }
    _lastPlaybackRequestAt = now;
    _debugLog('request_playback ($reason)');
    _mqttClientService.publish(
        topic, jsonEncode({'action': 'request_playback', 'sender': 'windows'}),
        retain: false);
  }

  void setTapPosition(double x, double y) {
    tapX = x;
    tapY = y;
    notifyListeners();
  }

  void getKey(String keydata) {
    _key = keydata;
    notifyListeners();
  }

  static const _interactivityPrefsKey = 'interactivityJson';

  /// Restores the last `create_interactivity` list, so triggers work from
  /// launch rather than only after the CMS next sends one.
  Future<void> _restoreInteractivity() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_interactivityPrefsKey);
      if (stored == null) return;
      interactivity.setList(interactivityModelFromJson(stored));
    } catch (error) {
      _debugLog('stored interactivity list unreadable: $error');
    }
  }

  /// Downloads trigger content with the campaign download machinery: the
  /// same targets (nested zones included) and the same local-path
  /// rewriting, so a tap shows the content at once and offline.
  Future<void> _localizeInteractivityMedia(List<Campaign> campaigns) async {
    for (final media in _collectCampaignMediaItemsForDownload(campaigns)) {
      final originalUrl = _downloadSourceUrl(media);
      if (originalUrl == null || originalUrl.isEmpty) continue;
      try {
        final localPath = await ensureLocalMediaUrl(originalUrl);
        _applyLocalMediaPath(media, originalUrl, localPath);
      } catch (error) {
        // Left on its remote URL -- the renderer can still try the network.
        _debugLog(
            'interactivity media download failed for $originalUrl: $error');
      }
    }
    notifyListeners();
  }

  // Keys that mean "this payload carries Player Configuration settings",
  // whether they arrive properly wrapped as {"action":"action_setup_player",
  // "settings":{...}} or -- confirmed from a real captured payload on the
  // player's own device-info topic -- as a flat, un-wrapped player record
  // with no "action" field at all (volume/brightness/reboot/screen_rotation
  // sitting as top-level siblings of the device-info fields). The second
  // shape used to hit the "no action field -- ignoring" early return below
  // and get silently dropped, which is why volume/brightness/rotation
  // updates from the CMS often never reached the player at all.
  static const _settingsKeys = [
    'mute_audio',
    'brightness',
    'volume',
    'screen_rotation',
    'touch_feedback',
    'hide_no_campaign_messages',
  ];

  // The backend echoes the full player record (including brightness/volume/
  // screen_rotation) back on essentially every heartbeat cycle, not just
  // when a setting actually changes -- confirmed from the debug log,
  // showing setWindowsVolume() firing 5 times within 5 seconds and
  // brightness's stored value jumping around between consecutive echoes a
  // few seconds apart. Unconditionally re-applying on every echo meant
  // brightness (and everything else) kept getting silently forced back to
  // whatever the backend currently had stored, on its own cadence,
  // completely independent of and unrelated to any actual volume change --
  // which is what looked like "changing volume changes brightness". Only
  // actually call the OS-level setter when the value differs from the last
  // one we applied.
  bool? _lastAppliedMute;
  int? _lastAppliedBrightness;
  int? _lastAppliedVolume;

  Future<void> _applySettingsMap(Map<String, dynamic>? settings) async {
    if (settings == null) return;
    _debugLog('applySettingsMap: ${jsonEncode(settings)}');
    if (settings.containsKey('content_update_interval')) {
      await _applyContentUpdateInterval(settings['content_update_interval']);
    }

    // The Player Configuration form in the CMS submits mute_audio,
    // brightness, and volume together in a single settings payload -- these
    // used to be one big if/else-if chain, so whichever setting was checked
    // first (mute_audio, then brightness) "won" and silently swallowed the
    // rest. That's why brightness worked but volume never applied:
    // brightness's branch matched first and volume's branch never even ran.
    // Independent ifs so every setting present in the payload actually gets
    // applied.
    if (settings["mute_audio"] == true && _lastAppliedMute != true) {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Mute Audio",
        "name": "Player ${deviceInfo?["hardware_details"]?["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };
      _mqttClientService.publish(topic, jsonEncode(sendLog));
      if (Platform.isMacOS) {
        deviceSettings.muteVolumeForMac();
        _lastAppliedMute = true;
      } else if (Platform.isAndroid) {
        deviceSettings.muteVolumeForAndroid();
        _lastAppliedMute = true;
      } else if (Platform.isWindows) {
        // W16: only record this as applied once the native call actually
        // reports success (awaited -- was previously fired without
        // awaiting at all) -- a failed mute used to still be marked
        // applied, so a retried/re-echoed identical settings payload would
        // be silently skipped by the != _lastAppliedMute guard above and
        // never actually retried.
        if (await deviceSettings.muteVolumeForWindows()) {
          _lastAppliedMute = true;
        }
      } else if (Platform.isLinux) {
        deviceSettings.muteVolumeForLinux();
        _lastAppliedMute = true;
      }
    }
    if (settings["mute_audio"] == false && _lastAppliedMute != false) {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Unmute Audio",
        "name": "Player $globleTopic}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };
      _mqttClientService.publish(topic, jsonEncode(sendLog));
      if (Platform.isMacOS) {
        deviceSettings.unmuteVolumeForMac();
        _lastAppliedMute = false;
      } else if (Platform.isAndroid) {
        deviceSettings.unmuteVolumeForAndroid();
        _lastAppliedMute = false;
      } else if (Platform.isWindows) {
        if (await deviceSettings.unmuteVolumeForWindows()) {
          _lastAppliedMute = false;
        }
      } else if (Platform.isLinux) {
        deviceSettings.unmuteVolumeForLinux();
        _lastAppliedMute = false;
      }
    }
    final brightnessValue = settings["brightness"] != null
        ? _asNum(settings["brightness"]['value'])?.round()
        : null;
    if (brightnessValue != null && brightnessValue != _lastAppliedBrightness) {
      _lastAppliedBrightness = brightnessValue;
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "brightness",
        "name": "Player ${deviceInfo?["hardware_details"]?["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };
      _mqttClientService.publish(topic, jsonEncode(sendLog));
      if (Platform.isMacOS) {
        print("No brightness For Mac");
      } else if (Platform.isAndroid) {
        deviceSettings.setAppBrightnessForAndroid(brightnessValue.toDouble());
      } else if (Platform.isWindows) {
        deviceSettings.adjustBrightnessForWindows(brightnessValue);
      } else if (Platform.isLinux) {
        deviceSettings.changeBrightnessForLinux(brightnessValue.toString());
      }
    }
    final volumeValue =
        settings["volume"] != null ? _asNum(settings["volume"])?.round() : null;
    if (volumeValue != null && volumeValue != _lastAppliedVolume) {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Volume",
        "name": "Player ${deviceInfo?["hardware_details"]?["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };
      _mqttClientService.publish(topic, jsonEncode(sendLog));
      if (Platform.isMacOS) {
        deviceSettings.setVolumeForMac(volumeValue);
        _lastAppliedVolume = volumeValue;
      } else if (Platform.isAndroid) {
        deviceSettings.setVolumeForAndroid(volumeValue);
        _lastAppliedVolume = volumeValue;
      } else if (Platform.isWindows) {
        // W16: same "record success only after checking the result" fix as
        // mute above.
        if (await deviceSettings.changeVolumeForWindows(volumeValue)) {
          _lastAppliedVolume = volumeValue;
        }
      } else if (Platform.isLinux) {
        deviceSettings.changeVolumeForLinux(volumeValue.toString());
        _lastAppliedVolume = volumeValue;
      }
    }
    // Screen Rotation / Show touch feedback / Hide helpful messages --
    // field names (screen_rotation, touch_feedback,
    // hide_no_campaign_messages) confirmed against the working Android
    // player's Setting model. These are pure Flutter widget-tree concerns
    // (a RotatedBox around the whole app, a tap-feedback overlay, a
    // no-campaign-screen gate), so they apply the same way on every
    // platform rather than needing a per-platform native call like
    // volume/brightness do.
    if (settings["screen_rotation"] != null) {
      final raw = settings["screen_rotation"].toString();
      final normalized = raw.toLowerCase() == "landscape" ? "0" : raw;
      final degrees = int.tryParse(normalized);
      if (degrees != null) {
        screenRotationDegrees.value = ((degrees % 360) + 360) % 360;
        _debugLog('screen_rotation applied: $degrees degrees');
      }
    }
    if (settings["touch_feedback"] != null) {
      touchFeedbackEnabled.value = settings["touch_feedback"] == true;
    }
    if (settings["hide_no_campaign_messages"] != null) {
      hideNoCampaignMessages.value = settings["hide_no_campaign_messages"] == true;
    }
  }

  void _handleIncomingMessage(String message) async {
    print('Received message in ViewModel: $message');

    print('Received message in store state: $storeState');
    print('i am in recive msgss:');
// await restartApp();
    // An empty payload is a cleared retained message -- usually our own,
    // from _wipeContent -- not a broken one.
    if (message.trim().isEmpty) return;
    Map<String, dynamic> jsonObj;
    try {
      jsonObj = jsonDecode(message) as Map<String, dynamic>;
    } catch (e) {
      _debugLog('_handleIncomingMessage: FAILED to decode JSON -- $e');
      return;
    }

    // Our own acknowledgement, echoed back because we subscribe to the topic
    // we publish it on.
    if (jsonObj["action"] == "content_synced" ||
        jsonObj["action"] == "request_playback" ||
        jsonObj["action"] == NowPlaying.action ||
        jsonObj["action"] == "app_event" ||
        jsonObj["action"] == "player_attributes") return;

    final action = jsonObj["action"];
    try {
      await _applyIncomingMessage(jsonObj);
    } catch (e) {
      if (action == "publish_campaign" || _syncAckOnApply.contains(action)) {
        _sendContentSynced(jsonObj, error: 'failed to apply $action: $e');
      }
      rethrow;
    }
    // publish_campaign is acknowledged later, by the download pass that
    // actually puts it on screen -- see _flushContentSyncAcks.
    if (_syncAckOnApply.contains(action)) _sendContentSynced(jsonObj);
  }

  // Pushes acknowledged as soon as they have been handled. See
  // docs/PLAYER_SYNC_CONTRACT.md for the full list and why the device
  // commands and run_interactivity are left out.
  static const _syncAckOnApply = {
    "remove_campaign",
    "remove_playlist",
    "remove_content",
    "remove_composition",
    "remove_web_app_instance",
    "create_interactivity",
  };

  // publish_campaign pushes received but not yet on screen. A newer push can
  // supersede an older one mid-download (W07); the pass that finally commits
  // the newest state acknowledges all of them, since it is the full state.
  final List<Map<String, dynamic>> _pendingContentSyncAcks = [];

  /// Tells the CMS a push has been applied, or why it could not be.
  /// [push] needs only its "action" and, when the CMS sent one, "sync_id".
  /// [held]: waiting for the Connectivity download rules (contentSyncedAck).
  void _sendContentSynced(Map<String, dynamic> push,
      {String? error, bool held = false}) {
    final ack = contentSyncedAck(push, error: error, held: held);
    _debugLog('content_synced: ${jsonEncode(ack)}');
    _mqttClientService.publishSyncAck(topic, jsonEncode(ack));
  }

  void _flushContentSyncAcks(List<String> failures) {
    if (_pendingContentSyncAcks.isEmpty) return;
    final error = failures.isEmpty
        ? null
        : failures.length == 1
            ? failures.first
            : '${failures.first} (+${failures.length - 1} more)';
    final pending = List.of(_pendingContentSyncAcks);
    _pendingContentSyncAcks.clear();
    for (final push in pending) {
      _sendContentSynced(push, error: error);
    }
  }

  Future<void> _applyIncomingMessage(Map<String, dynamic> jsonObj) async {
    print('Saving JSON Object: $jsonObj');

    // Check if message has an action field
    if (jsonObj["action"] == null) {
      // A real captured payload on this player's own device-info topic
      // showed the backend echoing back the full player record with
      // volume/brightness/screen_rotation/mute_audio as flat top-level
      // fields and no "action" wrapper at all -- apply those instead of
      // dropping the message just because "action" is missing.
      if (_settingsKeys.any((k) => jsonObj[k] != null)) {
        if (Platform.isWindows) {
          await _applyConfiguration(jsonObj, onlyIfChanged: true);
        } else {
          await _applySettingsMap(jsonObj);
        }
        return;
      }
      // Message doesn't have an action field - likely device info or other data
      // Just log it and return, don't process it as a command
      print('MQTT_LOGS:: Received message without action field - ignoring');
      return;
    }

    // Remote View + its interactive controls, matching the working Android
    // player's action names (case-insensitive there; normalized to
    // lowercase here) and its start/stop-on-demand handshake instead of a
    // fixed timer -- the backend only wants frames while its Remote View
    // panel for this player is actually open.
    final normalizedAction = (jsonObj["action"] ?? "").toString().toLowerCase();
    switch (normalizedAction) {
      case "start_remote_view":
      case "stop_remote_view":
      case "press_home":
      case "press_back":
      case "send_text":
      case "click":
        // Legacy remote view v1: unsigned (anyone on the shared broker could
        // click or type on this PC) and its frames were plain JPEGs of the
        // whole desktop. The CMS only uses the signed, sealed v2 session
        // (RemoteViewV2: click, drag, type, Back incl. kiosk Back, Home),
        // which also feeds the CMS live preview. Ignored, as on Android.
        _debugLog('ignored legacy remote v1 $normalizedAction (remote view v2 only)');
        return;
    }

    if ((jsonObj["action"] == "publish_playlist" ||
            jsonObj["action"] == "publish_campaign") &&
        _state == MqttState.pairedScreen) {
      // Content for a screen showing its pairing code is what the broker
      // still had retained from before it was deleted. Once it is paired
      // again the CMS publishes afresh, and the next subscribe delivers it.
      _debugLog('${jsonObj["action"]} ignored: player is not paired');
      return;
    }

    // An unchanged re-send (the backend repeats a screen's content when it
    // comes back online, or when asked with request_playback) is not a new
    // publish: acknowledge it and keep playing. It used to restart playback
    // and every zone from the first item, a visible blink on each reconnect.
    // Android and Linux skip it the same way.
    if ((jsonObj["action"] == "publish_playlist" ||
            jsonObj["action"] == "publish_campaign") &&
        (_state == MqttState.campaignScreen ||
            _state == MqttState.playlistScreen)) {
      final previous = (await SharedPreferences.getInstance()).getString('jsonObj');
      if (previous != null && sameContent(previous, jsonObj)) {
        _debugLog('${jsonObj["action"]} unchanged (re-send): playback continues');
        _sendContentSynced(jsonObj);
        return;
      }
    }

    // Connectivity -> download schedule / Wi-Fi or wired only / data saving:
    // new content is held (the latest publish replaces an older held one)
    // and the screen keeps playing what it has. It is applied, and only
    // then acknowledged, once downloads are allowed (the CMS: "until then
    // the device keeps playing what it already has").
    if (Platform.isWindows &&
        (jsonObj["action"] == "publish_playlist" ||
            jsonObj["action"] == "publish_campaign")) {
      final blocked = await _config.downloadBlockReason();
      // Only new downloads wait: a publish whose files are all on disk
      // already (reordered, removed, re-timed items) applies at once.
      if (blocked != null &&
          holdPublishForDownloadPolicy(
              blockReason: blocked,
              allMediaCached: await _allMediaCached(jsonObj))) {
        _deferredContent = jsonObj;
        await (await SharedPreferences.getInstance())
            .setString(_deferredContentKey, jsonEncode(jsonObj));
        _publishConfigLog('New content waits: $blocked', 'info');
        // Received and waiting: the CMS shows Syncing, not Sync Issue. "ok"
        // follows when _releaseDeferredContent applies it.
        _sendContentSynced(jsonObj, held: true);
        return;
      }
      if (_deferredContent != null) {
        // This publish is newer than the held one: the held one is obsolete.
        _deferredContent = null;
        await (await SharedPreferences.getInstance())
            .remove(_deferredContentKey);
      }
    }

    if (jsonObj["action"] == "publish_playlist" ||
        jsonObj["action"] == "publish_campaign") {
      // Refresh tags / name / location before the restrictions attached to
      // this publication are evaluated, so a tag added in the CMS moments ago
      // is actually visible to them. Only on publish, so this is not a poll.
      unawaited(_refreshDeviceAttributes());
      SharedPreferences prefs = await SharedPreferences.getInstance();
      bool isSaved = await prefs.setString('jsonObj', jsonEncode(jsonObj));
      // Keep the in-memory restore payload in sync with what was just published.
      // Previously only SharedPreferences was updated, so a later connectivity
      // change (which restores playback from storedJsonObj) could revert to the
      // PREVIOUS campaign/playlist.
      storedJsonObj = jsonObj;

      if (isSaved) {
        print('Data successfully saved to SharedPreferences');
      } else {
        print('Failed to save data to SharedPreferences');
      }
    }
    print(jsonObj["action"]);
    if (jsonObj["action"] == "action_reboot") {
      print("action rebooot");
      Map<String, dynamic> sendLog = {
        "action": "Action Reboot",
        // deviceInfo is only populated by the iOS-oriented getDeviceInfo path;
        // Windows fills a different map, so deviceInfo can be null here. The
        // force-unwrap threw before the reboot command was ever issued -- make
        // the log line null-safe so the reboot below actually runs.
        "name": "Player ${deviceInfo?["hardware_details"]?["model"] ?? ""}",
        "type": "info",
        "dateTime": DateTime.now().toIso8601String(),
      };

      _mqttClientService.publish(topic, jsonEncode(sendLog));
      var data = {"success": true};
      publishMessage(globleTopic, jsonEncode(data));

      if (Platform.isMacOS) {
        deviceSettings.rebootDeviceForMacOS();
      } else if (Platform.isAndroid) {
        print("i am here for andorind");
        deviceSettings.rebootDeviceForAndroid();
      } else if (Platform.isWindows) {
        deviceSettings.rebootDeviceForWindows();
      } else if (Platform.isLinux) {
        deviceSettings.rebootDeviceForLinux();
      }
    } else if (jsonObj["action"] == "action_setup_player") {
      Map<String, dynamic> sendLog = {
        "action": "Action Setup Player",
        "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
        "type": "info",
        "dateTime": DateTime.now().toIso8601String(),
      };

      _mqttClientService.publish(topic, jsonEncode(sendLog));
      if (storeState != null) {
        if (storeState == false) {
          await _checkPairingStatus();
        }
      }
      if (Platform.isWindows) {
        final settings = jsonObj["settings"];
        if (settings is Map) {
          await _applyConfiguration(Map<String, dynamic>.from(settings));
        }
      } else {
        await _applySettingsMap(jsonObj["settings"] as Map<String, dynamic>?);
      }
      var data = {"success": true};
      publishMessage(globleTopic, jsonEncode(data));
    } else if (jsonObj["action"] == "action_send_logs") {
      // Lets an operator pull this device's debug log from the CMS instead
      // of asking whoever is near the screen to find it on disk and send it
      // over -- a round trip that costs hours and repeatedly produced the
      // wrong file (a stale build's log, or one already rotated away).
      final url = await _diagnostics.upload(
        playerCode: globleTopic.isNotEmpty ? globleTopic : _topic,
        macAddress: _registeredMacAddress,
        reason: 'manual',
      );
      publishMessage(
          globleTopic,
          jsonEncode({
            'action': 'logs_uploaded',
            'success': url != null,
            if (url != null) 'url': url,
          }));
    } else if (jsonObj["action"] == "action click") {
      print(" i am in action  click");
    } else if (jsonObj["action"] == "publish_player_plugins") {
      // {code}/plugins (retained): the complete list of plugins to run.
      await PluginRunner.instance.update(jsonObj["data"]);
    } else if (jsonObj["action"] == "update_player_attributes") {
      // {code}/attrs (retained) and live changes from the CMS.
      await PlayerAttributes.instance.load();
      PlayerAttributes.instance.applyFromCms(jsonObj["data"]);
    } else if (jsonObj["action"] == "capture_proof_screenshot") {
      // Reports: a proof screenshot now (backend screenshot.service).
      if (Platform.isWindows) {
        unawaited(ProofScreenshots.instance.takeNow(jsonObj["data"]));
      }
    } else if (jsonObj["action"] == "proof_screenshot_schedule") {
      if (Platform.isWindows) {
        unawaited(ProofScreenshots.instance.applySchedule(jsonObj["data"]));
      }
    } else if (jsonObj["action"] == "play_on_demand") {
      _playOnDemand(jsonObj);
    } else if (jsonObj["action"] == "stop_on_demand") {
      _stopOnDemand();
    } else if (jsonObj["action"] == NowPlaying.requestAction) {
      final last = _lastNowPlaying;
      if (last != null) _publishNowPlaying(last, remember: false);
    } else if (jsonObj["action"] == "publish_playlist") {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Publish Playlist",
        "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };

      _mqttClientService.publish(topic, jsonEncode(sendLog));
// Deserialize the JSON into the model
      // await _checkPairingStatus();
      _playListModel = playListModelFromJson(jsonEncode(jsonObj));
      // W14: a fresh playlist can be shorter than the previous one -- reset
      // rather than leaving _currentIndex pointing past the end of the new
      // list, which would throw a RangeError on the very next
      // currentDuration/_durationForPlaylistAt access.
      _currentIndex = 0;
      _timer?.cancel();
      final hasPlaylistMedia = _playListModel!.data.playlist.any(
        (playlist) => playlist.media?.isNotEmpty ?? false,
      );
      if (!hasPlaylistMedia) {
        _state = MqttState.noContent;
        notifyListeners();
        return;
      }
      // Ensure any listening UI updates immediately
      notifyListeners();
      // if (_playListModel!.data.playlist.isEmpty) {
      //   debugPrint("remove playlist and update screen");
      //   Map<String, dynamic> sendLog = {
      //     "action": "player_logs",
      //     "log": "Remove Campaign",
      //     "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
      //     "type": "info",
      //     "date_time": DateTime.now().toIso8601String(),
      //   };

      //   _mqttClientService.publish(topic, jsonEncode(sendLog));
      //   SharedPreferences prefs = await SharedPreferences.getInstance();
      //   prefs.clear();
      //   await _checkPairingStatus();
      // }
      print("model data ${_playListModel!.data.playlist}");

      // W07 follow-up: _startDownloadingForPlaylist() already iterates every
      // playlist/media item itself -- calling it once per media item queued
      // one full redundant download pass per item (an N-item playlist
      // launched N complete passes, with only the last generation allowed to
      // commit final state). hasPlaylistMedia was already computed above.
      _startDownloadingForPlaylist();
    } else if (jsonObj["action"] == "publish_campaign") {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Publish Campaign",
        "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };

      _mqttClientService.publish(topic, jsonEncode(sendLog));
      _msg = jsonObj["action"];
      final incomingCampaignModel = normalizeCampaignResponse(
        campaignModelFromJson(jsonEncode(jsonObj)),
        jsonObj,
      );
      final campaigns = incomingCampaignModel.data?.playerCampaigns;
      final count = campaigns?.length ?? 0;
      _pendingContentSyncAcks.add({
        "action": jsonObj["action"],
        if (jsonObj["sync_id"] != null) "sync_id": jsonObj["sync_id"],
      });
      _debugLog(
          'publish_campaign received: $count campaign(s) currentIndex=$_currentIndexOfCapmaign '
          '${campaigns?.map((c) => "[id=${c.campaignId} name=${c.campaignName} composition=${c.isCompositionLayout}]").join(" ")}');
      if (count == 0) {
        _campaignModel = incomingCampaignModel;
        // The device tags the backend attached to this publication.
        _adoptPlayerTagsFromCampaigns(
            _campaignModel?.data?.playerCampaigns);
        _timerOfCampaign?.cancel();
        _timerOfCampaign = null;
        _currentIndexOfCapmaign = 0;
        _state = MqttState.noContent;
        _debugLog(
            'publish_campaign contains no campaigns; showing no-content screen');
        notifyListeners();
        // Nothing to download, so no download pass will acknowledge it.
        _flushContentSyncAcks(const []);
        return;
      }
      _campaignModel = incomingCampaignModel;
      // The device tags the backend attached to this publication.
      _adoptPlayerTagsFromCampaigns(
          _campaignModel?.data?.playerCampaigns);
      for (var i = 0; i < count; i++) {
        final c = campaigns![i];
        print(
            '[CampaignList] $i: ${c.campaignName} '
            'zones=${c.zones?.length ?? 0} '
            'composition=${c.isCompositionLayout} '
            'alwaysPlay=${c.campaignSchedule?.alwaysPlay}');
      }
      // #region agent log
      _mqttAgentDebugLog(
        'mqtt_view_model.dart:publish_campaign',
        'rotation campaign list',
        {
          'count': count,
          'campaigns': campaigns
                  ?.map(
                    (c) => {
                      'name': c.campaignName,
                      'zones': c.zones?.length ?? 0,
                      'composition': c.isCompositionLayout,
                      'alwaysPlay': c.campaignSchedule?.alwaysPlay,
                    },
                  )
                  .toList() ??
              [],
        },
        'H',
      );
      // #endregion
      // Keep campaign index in bounds when campaign list changes (e.g. single campaign)
      if (count > 0) {
        _selectCompositionCampaignIndexIfPresent();
        if (_currentIndexOfCapmaign >= count) {
          _currentIndexOfCapmaign = 0;
        }
      }
      // Deliberately NOT calling notifyListeners() here (before downloads
      // for any newly-added media even start) -- CampaignView listens
      // reactively via Provider.of<MqttViewModel>(context), so this would
      // rebuild it with _campaignModel already pointing at zones/stickers
      // whose files haven't been fetched yet. On a fresh app start that
      // race can't happen: _startDownloadingForCampaign() gates the whole
      // campaign behind MqttState.downloading until every file is on disk,
      // and only then flips to campaignScreen. But for a LIVE update on an
      // already-running player (e.g. adding stickers to a campaign that's
      // already showing), this used to notify immediately and only call
      // _startDownloadingForCampaign() several lines later, so newly-added
      // zones rendered right away against not-yet-downloaded files --
      // confirmed via signagex_debug.log as the cause of "downloaded 10
      // stickers but only 5 displayed, fixed by restarting the app" (a
      // fresh start doesn't hit this race; a live update did). Every branch
      // inside _startDownloadingForCampaign() (below) already calls
      // notifyListeners() itself once state is actually ready to show, so
      // this one is redundant, not just early.
      //
      // (This call used to matter for a different reason -- avoiding a
      // Phoenix.rebirth() full-app restart on every publish_campaign
      // message, which used to tear down and reconnect the MQTT client on
      // every CMS edit. That's still fixed; it just doesn't require an
      // immediate notifyListeners() here specifically.)
      // Safely check media URL with proper null/empty checks
      String? mediaUrl = 'N/A';
      try {
        final campaigns = _campaignModel?.data?.playerCampaigns;
        if (campaigns != null && campaigns.isNotEmpty) {
          final zones = campaigns[0].zones;
          if (zones != null && zones.isNotEmpty) {
            final mediaItems = zones[0].mediaItems;
            if (mediaItems != null && mediaItems.isNotEmpty) {
              mediaUrl = mediaItems[0].mediaUrl ?? 'N/A';
            }
          }
        }
      } catch (e) {
        debugPrint('MQTT_LOGS:: Error checking media URL: $e');
        mediaUrl = 'N/A';
      }
      print("checking media on model $mediaUrl");
      // if (_campaignModel!.data.playerCampaigns.isEmpty) {
      //   debugPrint("remove playlist and update screen");
      //   Map<String, dynamic> sendLog = {
      //     "action": "player_logs",
      //     "log": "Remove Campaign",
      //     "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
      //     "type": "info",
      //     "date_time": DateTime.now().toIso8601String(),
      //   };

      //   _mqttClientService.publish(topic, jsonEncode(sendLog));
      //   SharedPreferences prefs = await SharedPreferences.getInstance();
      //   prefs.clear();
      //   await _checkPairingStatus();
      // }

      print("i am in ccccccc");

      // await _checkPairingStatus();
      if (count > 0) {
        _startDownloadingForCampaign();
      }
    } else if (jsonObj["action"] == "create_interactivity" ||
        jsonObj["action"] == "publish_interactivity") {
      // The backend sends the player's FULL current list as
      // create_interactivity on every create, update and delete.
      // publish_interactivity is what this used to listen for -- nothing
      // sends it -- kept only as an alias.
      interactivity.setList(InteractivityModel.fromJson(jsonObj));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_interactivityPrefsKey, jsonEncode(jsonObj));
    } else if (jsonObj["action"] == "run_interactivity") {
      // The CMS's "On demand" button.
      final data = jsonObj["data"];
      final id = data is Map ? data["interactivity_id"]?.toString() : null;
      if (id != null && id.isNotEmpty) interactivity.runById(id);
    } else if (jsonObj["action"] == "remove_playlist" ||
        jsonObj["action"] == "remove_campaign") {
      // The backend sends remove_* when a screen leaves a group, right AFTER
      // the publish_campaign that already carries what the screen should now
      // show, and the CMS removes content with a fresh publish_campaign.
      // Blanking here wiped that new content until the next check, so, as on
      // Android, the push is only logged (and acknowledged, see
      // _syncAckOnApply); asking the backend for the current list covers a
      // removal whose publish this screen missed.
      _mqttClientService.publish(
          topic,
          jsonEncode({
            "action": "player_logs",
            "log": jsonObj["action"] == "remove_playlist"
                ? "Remove Playlist"
                : "Remove Campaign",
            "name": "Player ${deviceInfo?["hardware_details"]?["model"] ?? ""}",
            "type": "info",
            "date_time": DateTime.now().toIso8601String(),
          }));
      requestPlayback(reason: '${jsonObj["action"]}');
    } else if (jsonObj["action"] == "action_delete") {
      Map<String, dynamic> sendLog = {
        "action": "player_logs",
        "log": "Action Delete",
        "name": "Player ${deviceInfo?["hardware_details"]["model"] ?? ""}",
        "type": "info",
        "date_time": DateTime.now().toIso8601String(),
      };

      _mqttClientService.publish(topic, jsonEncode(sendLog));
      debugPrint("remove playlist and update screen");
      // prefs.clear() alone left the campaign playing from memory and its
      // files on disk, so a re-paired screen came back showing it.
      await _wipeContent('action_delete');
      // Unpaired: the old pairing's attribute values and plugins go with it.
      PlayerAttributes.instance.clear();
      await PluginRunner.instance.stopAll();
      _deferredContent = null;
      SharedPreferences prefs = await SharedPreferences.getInstance();
      prefs.clear();
      // A new pairing starts a new settings revision count; what the screen
      // shows now (rotation, volume) stays until new settings arrive.
      if (Platform.isWindows) await _config.forget();
      await _checkPairingStatus();
      await getStoredState();
    }
    notifyListeners();
  }

  // W07: bumped by every fresh _startDownloadingForCampaign/
  // _startDownloadingForPlaylist call, so an overlapping publication
  // (campaign A still downloading when campaign B is published) can tell
  // its own download pass is stale once a newer one has started, and
  // discard its completion instead of overwriting B's state with A's
  // data (or vice versa, whichever finishes "second" by wall-clock time
  // rather than by publication order).
  int _contentGeneration = 0;

  int _currentIndexOfCapmaign = 0;

  // isPaused was parsed off every campaign but never actually checked
  // anywhere the player decides what to show -- a Paused campaign rotated
  // into view and played exactly like any other, which is what QA reported
  // as "Pause not working" (Unpublish was already handled separately by the
  // count==0 branch above).
  bool _campaignIsPlayable(Campaign c) =>
      c.isPaused != true && _onDemand.allows(c.campaignId, c.isOnDemand);

  /// play_on_demand / stop_on_demand (see OnDemandState). Content published
  /// "on demand" used to play in the normal rotation on Windows.
  final OnDemandState _onDemand = OnDemandState();

  /// Last now_playing report, re-sent on request_now_playing.
  Map<String, dynamic>? _lastNowPlaying;

  /// What the CMS was last told is playing (see [_announcePlaying]).
  String? _announcedPlaying;

  /// Tells the CMS what the screen started playing, worded like the Android
  /// and Linux players ("Playing campaign: <name> (<id>)"), and only when it
  /// CHANGES. It used to send "Current Campaign" on every rotation tick, even
  /// with one campaign looping, which buried everything else on the CMS's
  /// Device Events page. After a reconnect the same line goes once more
  /// ([_reannouncePlaying]); the CMS waits for it to know the screen still
  /// has its content. The Playing Loop follows now_playing, not this line.
  void _announcePlaying(String? name, String? id) {
    final line = playingCampaignLine(name, id);
    if (line == _announcedPlaying) return;
    _announcedPlaying = line;
    _publishPlaying(line);
  }

  void _reannouncePlaying() {
    final line = _announcedPlaying;
    if (line != null) _publishPlaying(line);
  }

  void _publishPlaying(String line) {
    if (topic.isEmpty) return;
    // Not held by data saving: the CMS waits for this line after a reconnect.
    _mqttClientService.publishUnbatched(
        topic,
        jsonEncode({
          "action": "player_logs",
          "log": line,
          "name": "",
          "type": "info",
          "date_time": DateTime.now().toIso8601String(),
        }));
  }

  /// CMS "Play on demand": the item named by data.campaign_id plays now
  /// (mode play) or at the next content boundary (queue / playqueue), for
  /// data.repeat loops (0 = until stopped or midnight). Same as Linux/Android.
  void _playOnDemand(Map jsonObj) {
    final data = jsonObj['data'] is Map ? jsonObj['data'] as Map : jsonObj;
    final id = data['campaign_id']?.toString();
    final repeat = int.tryParse('${data['repeat'] ?? 1}') ?? 1;
    final mode = data['mode']?.toString() ?? 'play';
    if (KioskCampaignService.instance.showing) {
      // It would play hidden under the kiosk: say so instead.
      _mqttClientService.publish(
          topic,
          jsonEncode({
            'action': 'player_logs',
            'log': 'On-demand $id not played: a kiosk campaign is showing on this screen',
            'type': 'warning',
            'date_time': DateTime.now().toIso8601String(),
          }),
          retain: false);
      return;
    }
    final campaigns = _campaignModel?.data?.playerCampaigns ?? const <Campaign>[];
    final index = campaigns.indexWhere((c) => c.campaignId == id);
    if (index < 0) {
      _mqttClientService.publish(
          topic,
          jsonEncode({
            'action': 'player_logs',
            'log': 'On-demand $id skipped: not published to this player',
            'type': 'warning',
            'date_time': DateTime.now().toIso8601String(),
          }),
          retain: false);
      return;
    }
    if (!_onDemand.start(id, repeat, mode, DateTime.now())) return;
    _debugLog('on-demand $id started (repeat $repeat, mode ${_onDemand.mode})');
    if (_onDemand.mode == 'play') {
      // Interrupt now: the scan in _updateIndexForCampain starts after the
      // current index, so point just before the on-demand item.
      _currentIndexOfCapmaign = (index - 1 + campaigns.length) % campaigns.length;
      _timerOfCampaign?.cancel();
      _updateIndexForCampain();
    }
  }

  void _stopOnDemand() {
    if (!_onDemand.active) return;
    _debugLog('on-demand ${_onDemand.campaignId} stopped by the CMS');
    _onDemand.stop();
    _timerOfCampaign?.cancel();
    _updateIndexForCampain();
  }

  void _publishNowPlaying(Map<String, dynamic> message, {bool remember = true}) {
    if (remember) _lastNowPlaying = message;
    if (topic.isEmpty || !_mqttClientService.isConnected) return;
    _mqttClientService.publish(topic, jsonEncode(message), retain: false);
  }

  /// Index of the next playable (non-paused) campaign at or after [start],
  /// wrapping around at most once. Null if every campaign is paused.
  int? _nextPlayableCampaignIndex(List<Campaign> campaigns, int start) {
    final count = campaigns.length;
    if (count == 0) return null;
    for (var i = 0; i < count; i++) {
      final idx = (start + i) % count;
      if (_campaignIsPlayable(campaigns[idx])) return idx;
    }
    return null;
  }

  void _selectCompositionCampaignIndexIfPresent() {
    final campaigns = _campaignModel?.data?.playerCampaigns;
    if (campaigns == null || campaigns.isEmpty) return;

    if (_currentIndexOfCapmaign >= campaigns.length) {
      _currentIndexOfCapmaign = 0;
    }

    if (!_campaignIsPlayable(campaigns[_currentIndexOfCapmaign])) {
      final playableIdx =
          _nextPlayableCampaignIndex(campaigns, _currentIndexOfCapmaign);
      if (playableIdx != null) {
        _currentIndexOfCapmaign = playableIdx;
      }
      // If every campaign is paused, leave the index as-is -- callers check
      // playability themselves before committing to campaignScreen.
    }

    final current = campaigns[_currentIndexOfCapmaign];
    print(
        '[Campaign] Active campaign index $_currentIndexOfCapmaign '
        '(${current.campaignName}, composition=${current.isCompositionLayout}, '
        '${current.zones?.length ?? 0} zones)');

    // #region agent log
    _mqttAgentDebugLog(
      'mqtt_view_model.dart:_selectCompositionCampaignIndexIfPresent',
      'campaign index resolved',
      {
        'index': _currentIndexOfCapmaign,
        'totalCampaigns': campaigns.length,
        'compositionCount':
            campaigns.where((c) => c.isCompositionLayout).length,
        'regularCount':
            campaigns.where((c) => !c.isCompositionLayout).length,
        'campaignName': current.campaignName,
        'isComposition': current.isCompositionLayout,
      },
      'G',
    );
    // #endregion
  }
  Timer? _timerOfCampaign;

  Timer? _heartbeatTimer;
  Timer? _resourceUsageTimer;
  final DateTime _appStartTime = DateTime.now();

  // Device info/resource stats used to only ever be sent once, right after
  // pairing -- after that the backend had no way to tell the player apart
  // from one that had gone offline, so it kept reporting Sync Issue /
  // Offline / empty Resource Usage graphs even while content was actively
  // playing. Re-send both on a recurring basis instead.
  //
  // No screenshots here. This used to send a JPEG of the whole desktop to
  // {code}/remote every 15 s, unencrypted, on the shared broker, whatever
  // window was in front (and under data saving too). The CMS live preview
  // and Remote View use the signed v2 session (RemoteViewV2), which only
  // captures while a viewer holds a lease, and seals every frame.
  void _startPeriodicReporting() {
    _debugLog('_startPeriodicReporting: heartbeat/resource-usage timers starting for topic $globleTopic');
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (globleTopic.isEmpty) return;
      // {'status': 'online'} used to be published to <topic>/player_status
      // exactly once, inside _checkPairingStatus() -- which, after the
      // storeState==true persistence fix, now only ever runs on the very
      // first successful pairing check for the whole app session. If the
      // backend treats that topic as a presence/TTL signal (a common MQTT
      // pattern, e.g. paired with a last-will "offline" default), it would
      // go stale and flip to offline after some idle window even while the
      // heartbeat below and actual playback keep going fine -- which is
      // what QA reported as "status shows offline even though it's
      // playing". Republish it on every heartbeat tick so presence keeps
      // refreshing for as long as the player is actually alive.
      _mqttClientService.publish(
        '$globleTopic/player_status',
        jsonEncode({'status': 'online'}),
      );
      if (Platform.isWindows) {
        await _refreshWindowsHeartbeatStats();
      } else {
        devicesinfo["last_seen"] = DateTime.now().toIso8601String();
      }
      await fetchNetworkInfo();
      _announceRemoteViewV2();
      _debugLog('heartbeat: publishing deviceInfoMap: ${jsonEncode(deviceInfoMap)}');
      publishMessage(globleTopic, jsonEncode(deviceInfoMap));
    });

    _resourceUsageTimer?.cancel();
    _resourceUsageTimer =
        Timer.periodic(const Duration(minutes: 5), (_) => _sendResourceUsage());
    _sendResourceUsage();
  }

  void _stopPeriodicReporting() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _resourceUsageTimer?.cancel();
    _resourceUsageTimer = null;
  }

  int get currentIndexOfCapmaign => _currentIndexOfCapmaign;

  int get currentDurationOfCampaign =>
      _durationForCampaignAt(_currentIndexOfCapmaign);

  // W04: split out of the currentDurationOfCampaign getter so the bounded
  // eligibility scan in _updateIndexForCampain can evaluate a *candidate*
  // index's duration without first mutating _currentIndexOfCapmaign to
  // point at it.
  int _durationForCampaignAt(int index) {
    final scheduled = _scheduledDurationForCampaignAt(index);
    if (scheduled > 0) return scheduled;
    final c = campaignModel?.data?.playerCampaigns?[index];
    // An on-demand play always gets its slot, even outside its own rules.
    return c != null && _onDemand.isFor(c.campaignId) ? 15 : scheduled;
  }

  int _scheduledDurationForCampaignAt(int index) {
    final currentCampaign = campaignModel?.data?.playerCampaigns?[index];
    if (currentCampaign == null) return 0;

    final campaignSchedule = currentCampaign.campaignSchedule;
    if (campaignSchedule == null) {
      print(
          'Index: $index, Duration: 15 seconds, '
          'Always Play: true (default, no schedule)');
      return 15;
    }

    int durationcampagin = 0;

    // W12 (the part that was never actually fixed): this rotation-side
    // eligibility check and CampaignView._buildScreen's render-side check
    // were two completely different systems answering the same question,
    // and they disagreed for any restriction-scheduled campaign.
    //
    // _buildScreen decides "can this campaign play" as:
    //     alwaysPlay ? yes : (restrictions.isNotEmpty ? checkRestrictions(...) : no)
    // while this function only ever looked at alwaysPlay or the LEGACY
    // `period` block (date/days/time), never at `restrictions` at all.
    //
    // Confirmed end-to-end on a real device: a campaign with
    // alwaysPlay=false, no period, and one time/is-after restriction that
    // had genuinely passed rendered correctly (state -> campaignScreen,
    // checkRestrictions -> true), and then ~200ms later CampaignView's own
    // initState post-frame callback ran startPlaylistTimerForCampaign(),
    // landed here, scored the campaign duration 0 because `restrictions`
    // was invisible to this code, and _updateIndexForCampain concluded
    // "no playable+eligible campaign" and set MqttState.noContent --
    // tearing down the very screen the render path had just approved, and
    // then re-confirming that same wrong answer every 30s forever. That is
    // the "published with a restriction, player says No Content" report.
    //
    // Restrictions are checked here in the same order _buildScreen uses,
    // and only when a non-empty restrictions list actually exists, so the
    // legacy period path below is untouched for payloads that still use it.
    final restrictions = campaignSchedule.restrictions;
    final hasRestrictions = restrictions != null && restrictions.isNotEmpty;

    // Check if the item is in the schedule or should always play
    if ((campaignSchedule.alwaysPlay ?? false) ||
        (hasRestrictions && checkRestrictions(restrictions)) ||
        // Nothing restricts it: it plays, as on Android and Linux (it used
        // to be skipped as "not scheduled").
        (!hasRestrictions && campaignSchedule.period == null) ||
        (campaignSchedule.period != null &&
            campaignSchedule.period!.date != null &&
            campaignSchedule.period!.date!.start != null &&
            campaignSchedule.period!.date!.end != null &&
            _isPlaylistDateInRangeForCampagin(
                DateTime.parse(campaignSchedule.period!.date!.start!),
                DateTime.parse(campaignSchedule.period!.date!.end!)) &&
            _isCurrentDayAllowedForCampain(
              campaignSchedule.period!.days,
              DateTime.now(),
            ) &&
            campaignSchedule.period!.time != null &&
            campaignSchedule.period!.time!.from != null &&
            campaignSchedule.period!.time!.to != null &&
            _isTimeInRangeForCampaign(
              campaignSchedule.period!.time!.from!,
              campaignSchedule.period!.time!.to!,
            ))            ) {
      final durationValue = currentCampaign.campaignSettings?.duration;
      if (durationValue != null) {
        durationcampagin = int.tryParse(durationValue) ?? 0;
      }
      if (durationcampagin <= 0) {
        durationcampagin = 15;
      }
    }

    // Log the state
    print(
        "Index: $index, Duration: $durationcampagin seconds, Always Play: ${campaignSchedule.alwaysPlay}");
    _debugLog('_durationForCampaignAt($index) -> $durationcampagin '
        '(alwaysPlay=${campaignSchedule.alwaysPlay} '
        'restrictions=${restrictions?.length ?? 0} '
        'hasPeriod=${campaignSchedule.period != null})');

    // #region agent log
    _mqttAgentDebugLog(
      'mqtt_view_model.dart:currentDurationOfCampaign',
      'resolved campaign duration',
      {
        'campaignIndex': index,
        'durationSeconds': durationcampagin,
        'alwaysPlay': campaignSchedule.alwaysPlay,
        'rawDuration': currentCampaign.campaignSettings?.duration,
      },
      'F',
    );
    // #endregion

    return durationcampagin;
  }

  void startPlaylistTimerForCampaign() {
    _timerOfCampaign?.cancel();

    final duration = currentDurationOfCampaign;
    if (duration <= 0) {
      _updateIndexForCampain();
      print("Campaign not in schedule, skipping timer setup.");
    } else {
      final campaigns = campaignModel?.data?.playerCampaigns;
      if (campaigns != null && _currentIndexOfCapmaign < campaigns.length) {
        _startPlayTurn(_currentIndexOfCapmaign, duration,
            _onDemand.isFor(campaigns[_currentIndexOfCapmaign].campaignId));
      }
      _timerOfCampaign =
          Timer(Duration(seconds: duration), _updateIndexForCampain);
    }
  }

  /// Proof of play (contract v3): the campaign at [index] starts a turn of
  /// [seconds]. With nothing else to rotate to (the only playable campaign,
  /// or an on-demand run until stopped) the screen stays on it, so its turn
  /// has no length and an item alone in a zone counts in 300 s slices.
  void _startPlayTurn(int index, int seconds, bool onDemandNow) {
    final campaigns = campaignModel?.data?.playerCampaigns;
    if (campaigns == null || index < 0 || index >= campaigns.length) return;
    final untimed = onDemandNow ? _onDemand.untilStopped : _aloneInRotation(index);
    PlayTurns.instance.startMain(
      campaigns[index].campaignId,
      untimed ? null : seconds,
      reason: onDemandNow ? 'on_demand' : 'scheduled',
    );
  }

  /// No other campaign can take a turn now (paused, out of its schedule, or
  /// left out by an on-demand run).
  bool _aloneInRotation(int index) {
    final campaigns = campaignModel?.data?.playerCampaigns ?? const <Campaign>[];
    for (var j = 0; j < campaigns.length; j++) {
      if (j == index) continue;
      if (!_campaignIsPlayable(campaigns[j])) continue;
      if (_durationForCampaignAt(j) > 0) return false;
    }
    return true;
  }

  void publishLogsForPlayList(String name) {
    Map<String, dynamic> sendLog = {
      "action": "Playlist",
      "name": "$name",
      "type": "info",
      "dateTime": DateTime.now().toIso8601String(),
    };

    _mqttClientService.publish(topic, jsonEncode(sendLog));
  }

  void publishLogsForCampaign(String name) {
    Map<String, dynamic> sendLog = {
      "action": "Campaign",
      "name": "$name",
      "type": "info",
      "dateTime": DateTime.now().toIso8601String(),
    };

    _mqttClientService.publish(topic, jsonEncode(sendLog));
  }

  void _updateIndexForCampain() {
    // The loop is moving on: the point an enqueued trigger waits for.
    interactivity.onCampaignAdvance();

    final campaigns = _campaignModel?.data?.playerCampaigns;
    final count = campaigns?.length ?? 0;

    // If all campaigns are unpublished/removed, stop the timer and move to noContent.
    if (count == 0) {
      debugPrint(
          'MQTT_LOGS:: _updateIndexForCampain skipped (no campaigns). Cancelling campaign timer.');
      _timerOfCampaign?.cancel();
      _timerOfCampaign = null;
      _currentIndexOfCapmaign = 0;
      _state = MqttState.noContent;
      notifyListeners();
      return;
    }

    final playableCampaigns = campaigns!;
    // An on-demand play that used up its loops (or reached midnight) ends
    // here, so the scan below goes back to the normal rotation.
    if (_onDemand.expireIfDone(DateTime.now())) {
      _debugLog('on-demand finished; back to the normal rotation');
    }

    // W04: bounded scan (at most `count` candidates) for the next campaign
    // that is BOTH not paused AND currently schedule-eligible (a positive
    // duration) -- this used to only check "not paused" here, then rely on
    // startPlaylistTimerForCampaign() calling straight back into this
    // function whenever the chosen candidate turned out to be
    // schedule-ineligible (duration <= 0). That recursion had no bound: if
    // every campaign was currently outside its schedule window (or none
    // were ever eligible), it synchronously spun through the whole
    // rotation over and over -- reproduced at 1,000+ synchronous rotations
    // in the audit's standalone check, enough to starve the event loop or
    // overflow the stack. Folding both checks into one bounded loop means
    // this function always returns after at most `count` iterations,
    // never recurses into itself, and explicitly parks on a recheck timer
    // when nothing qualifies instead of spinning.
    int? eligibleIndex;
    int eligibleDuration = 0;
    for (var i = 1; i <= count; i++) {
      final idx = (_currentIndexOfCapmaign + i) % count;
      if (!_campaignIsPlayable(playableCampaigns[idx])) continue;
      final duration = _durationForCampaignAt(idx);
      if (duration > 0) {
        eligibleIndex = idx;
        eligibleDuration = duration;
        break;
      }
    }

    if (eligibleIndex == null) {
      // Nothing is both unpaused and inside its schedule window right
      // now. A restriction window can open on its own with no new content
      // ever being published, so recheck later instead of leaving this
      // permanently stuck -- but never by immediately recursing.
      debugPrint(
          'MQTT_LOGS:: _updateIndexForCampain: no playable+eligible campaign right now. Rechecking in 30s.');
      // This line silently tore down an actively-rendering campaign screen
      // and only ever announced it through debugPrint -- invisible in a
      // release build, which is why "state -> noContent" appeared in the
      // logs with no accompanying reason for it anywhere.
      _debugLog(
          '_updateIndexForCampain: no playable+eligible campaign among $count '
          '(durations all 0) -> noContent, recheck in 30s');
      _timerOfCampaign?.cancel();
      _timerOfCampaign =
          Timer(const Duration(seconds: 30), _updateIndexForCampain);
      _state = MqttState.noContent;
      _publishNowPlaying(NowPlaying.noContent(DateTime.now()));
      // Nothing on screen now: the next campaign is news again, even the same one.
      _announcedPlaying = null;
      notifyListeners();
      return;
    }
    _currentIndexOfCapmaign = eligibleIndex;
    {
      // What is on screen now, for the CMS Playing Loop (live).
      final picked = playableCampaigns[eligibleIndex];
      final onDemandNow = _onDemand.isFor(picked.campaignId);
      if (onDemandNow) _onDemand.countPlay();
      // Proof of play: the turn the zones measure their plays against.
      _startPlayTurn(eligibleIndex, eligibleDuration, onDemandNow);
      if ((picked.campaignId ?? '').isNotEmpty) {
        _publishNowPlaying(NowPlaying.campaign(
          campaignId: picked.campaignId!,
          name: picked.campaignName,
          playbackType: picked.playbackType,
          reason: onDemandNow ? 'on_demand' : 'scheduled',
          startedAt: DateTime.now(),
          durationSeconds: eligibleDuration,
          zoneCount: picked.zones?.length,
        ));
      }
    }

    final nextCampaign = playableCampaigns[_currentIndexOfCapmaign];
    print(
        '[Campaign] Rotating to index $_currentIndexOfCapmaign of $count '
        '(${nextCampaign.campaignName}, '
        'composition=${nextCampaign.isCompositionLayout})');

    // #region agent log
    _mqttAgentDebugLog(
      'mqtt_view_model.dart:_updateIndexForCampain',
      'campaign rotated',
      {
        'newIndex': _currentIndexOfCapmaign,
        'totalCampaigns': count,
        'campaignName': nextCampaign.campaignName,
        'isComposition': nextCampaign.isCompositionLayout,
      },
      'G',
    );
    // #endregion

    final currentCampaignName = (_currentIndexOfCapmaign < count)
        ? (playableCampaigns[_currentIndexOfCapmaign].campaignName ?? "")
        : "";

    _announcePlaying(nextCampaign.campaignName, nextCampaign.campaignId);

    // publishLogsForCampaign was written for exactly this ("Playing Loop"
    // representation) but was never actually called -- compositions were
    // rotating through _updateIndexForCampain like everything else, but
    // never reported here, so the dashboard timeline never saw them.
    publishLogsForCampaign(currentCampaignName);

    // Puts the screen back. The ineligible branch above parks the player on
    // MqttState.noContent when every campaign is outside its window, and
    // nothing here ever undid that -- so once a restriction window closed,
    // the player stayed on "No Content Available for Playback" even after a
    // later recheck found a campaign eligible again and rotated to it.
    //
    // Captured end to end: a window of [19:43, 19:49] correctly failed at
    // 19:42 and set noContent, durations went back to 30 and 35 at 19:43:17
    // and stayed positive for six minutes -- and no "state -> campaignScreen"
    // was ever logged, because this assignment did not exist. The player had
    // chosen a campaign to play and was still rendering the empty screen.
    //
    // Only noContent is overridden: downloading, playerStopped and the
    // pairing states are set deliberately elsewhere and must not be
    // clobbered by a rotation tick.
    if (_state == MqttState.noContent) {
      _debugLog('_updateIndexForCampain: campaign eligible again '
          '-> leaving noContent for campaignScreen');
      _state = MqttState.campaignScreen;
    }

    notifyListeners();
    // Sets the timer directly from the duration the bounded scan above
    // already confirmed is positive for this index, rather than calling
    // startPlaylistTimerForCampaign() again (which would just re-read the
    // same value via the getter) -- avoids recomputing it and keeps this
    // function's only path back into itself as a plain Timer callback,
    // never a synchronous call.
    _timerOfCampaign?.cancel();
    _timerOfCampaign =
        Timer(Duration(seconds: eligibleDuration), _updateIndexForCampain);
  }

  void resetTimerForCapmpain() {
    _timerOfCampaign?.cancel();
    notifyListeners();
  }

  bool _isPlaylistDateInRangeForCampagin(DateTime startDate, DateTime endDate) {
    DateTime now = DateTime.now();
    return now.isAfter(startDate) &&
        now.isBefore(endDate.add(const Duration(days: 1)));
  }

  bool _isCurrentDayAllowedForCampain(dynamic days, DateTime now) {
    switch (now.weekday) {
      case 1:
        return days.monday ?? false;
      case 2:
        return days.tuesday ?? false;
      case 3:
        return days.wednesday ?? false;
      case 4:
        return days.thursday ?? false;
      case 5:
        return days.friday ?? false;
      case 6:
        return days.saturday ?? false;
      case 7:
        return days.sunday ?? false;
      default:
        return false;
    }
  }

  bool _isTimeInRangeForCampaign(String timeFrom, String timeTo) {
    return isNowInTimeRange(timeFrom, timeTo);
  }

  void _updateMessage() {
    notifyListeners();
  }

  void reloadApp(BuildContext context) {
    Phoenix.rebirth(context); // App restart
  }

  int _currentIndex = 0;
  Timer? _timer;

  int get currentIndex => _currentIndex;

  int get currentDuration => _durationForPlaylistAt(_currentIndex);

  // W04: split out of the currentDuration getter (mirrors
  // _durationForCampaignAt above) so the bounded eligibility scan in
  // _updateIndex can evaluate a candidate index without first mutating
  // _currentIndex to point at it. Also fixes a real collision: the old
  // version used a literal `2` as both the "not eligible" sentinel
  // (checked via `if (currentDuration == 2)` in startPlaylistTimer) *and*
  // a value a genuinely-configured playlistDefault.duration could
  // legitimately parse to -- a real two-second playlist item was
  // therefore treated as "not in schedule" and skipped. `0` is the
  // sentinel now, and a configured non-positive duration is clamped to a
  // sane default instead of colliding with it.
  int _durationForPlaylistAt(int index) {
    final currentPlaylist = _playListModel!.data.playlist[index];
    final playlistSchedule = currentPlaylist.playlistSchedule;

    int duration = 0;

    // Check if the item is in the schedule or should always play
    if (playlistSchedule!.alwaysPlay ||
        _isPlaylistDateInRange(
              playlistSchedule.period!.date.start,
              playlistSchedule.period!.date.end,
            ) &&
            _isCurrentDayAllowed(
              playlistSchedule.period!.days,
              DateTime.now(),
            ) &&
            _isTimeInRange(
              playlistSchedule.period!.time.from,
              playlistSchedule.period!.time.to,
            )) {
      duration = int.tryParse(currentPlaylist.playlistDefault!.duration) ?? 0;
      if (duration <= 0) duration = 15;
    }

    // Log the state
    print(
        "Index: $index, Duration: $duration seconds, Always Play: ${playlistSchedule.alwaysPlay}");

    return duration;
  }

  void startPlaylistTimer() {
    _timer?.cancel();
    final duration = currentDuration;
    print("this is duration$duration");
    if (duration <= 0) {
      _updateIndex();
      print("Playlist item not in schedule, skipping timer setup.");
    } else {
      _timer = Timer(Duration(seconds: duration), _updateIndex);
    }
  }

  void _updateIndex() {
    final total = _playListModel?.data.playlist.length ?? 0;
    if (total == 0) {
      _timer?.cancel();
      notifyListeners();
      return;
    }

    // W04: bounded scan (at most `total` candidates) -- this used to
    // advance by exactly one and unconditionally call startPlaylistTimer()
    // again, which called straight back into this function whenever the
    // new index was ineligible. With no bound, that recursion could spin
    // synchronously through the whole playlist forever whenever nothing
    // was ever eligible -- reproduced at 1,000+ synchronous rotations in
    // the audit's standalone check. This version always returns after at
    // most `total` iterations and parks on a recheck timer instead of
    // spinning when nothing qualifies.
    int? eligibleIndex;
    int eligibleDuration = 0;
    for (var i = 1; i <= total; i++) {
      final idx = (_currentIndex + i) % total;
      final duration = _durationForPlaylistAt(idx);
      if (duration > 0) {
        eligibleIndex = idx;
        eligibleDuration = duration;
        break;
      }
    }

    if (eligibleIndex == null) {
      debugPrint(
          'MQTT_LOGS:: _updateIndex: no eligible playlist item right now. Rechecking in 30s.');
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 30), _updateIndex);
      notifyListeners();
      return;
    }

    _currentIndex = eligibleIndex;
    print(
        "current playlist ${_playListModel!.data.playlist[_currentIndex].name} ");

    _announcePlaying(_playListModel!.data.playlist[_currentIndex].name, null);

    notifyListeners();
    _timer?.cancel();
    _timer = Timer(Duration(seconds: eligibleDuration), _updateIndex);
  }

  void resetTimer() {
    _timer?.cancel();
    notifyListeners();
  }

// Clean up timer
  @override
  void dispose() {
    _timerOfCampaign?.cancel();
    _timer?.cancel();
    _pairingPollTimer?.cancel();
    _statusPollTimer?.cancel();
    KioskCampaignService.instance.removeListener(_onKioskChanged);
    interactivity.dispose();
    _networkRecoveryTimer?.cancel();
    _stopPeriodicReporting();
    // W03: releases the MQTT updates subscription too, not just this
    // view model's own timers.
    _mqttClientService.dispose();
    super.dispose();
  }

  bool _isPlaylistDateInRange(DateTime startDate, DateTime endDate) {
    DateTime now = DateTime.now();
    return now.isAfter(startDate) &&
        now.isBefore(endDate.add(const Duration(days: 1)));
  }

  bool _isCurrentDayAllowed(dynamic days, DateTime now) {
    switch (now.weekday) {
      case 1:
        return days.monday ?? false;
      case 2:
        return days.tuesday ?? false;
      case 3:
        return days.wednesday ?? false;
      case 4:
        return days.thursday ?? false;
      case 5:
        return days.friday ?? false;
      case 6:
        return days.saturday ?? false;
      case 7:
        return days.sunday ?? false;
      default:
        return false;
    }
  }

  bool _isTimeInRange(String timeFrom, String timeTo) {
    return isNowInTimeRange(timeFrom, timeTo);
  }

  /// Check if restrictions allow the campaign/media to play
  ///
  /// Every decision here previously only went through print() -- invisible
  /// in a release-mode Windows exe (no console), confirmed by a real device
  /// debug log from a session where a restriction had been configured: zero
  /// lines from this function anywhere in it. _debugLog goes to the actual
  /// persisted signagex_debug.log file instead, so the next report of
  /// "restrictions aren't working" has real evidence instead of another
  /// unlogged black box.
  /// Whether this campaign/media may play right now.
  ///
  /// The CMS can produce six restriction types, each with its own operator
  /// set (see the editors under components/players/tabs/triggers/restrictions
  /// and the backend's CampaignRestrictionTypeEnum):
  ///
  ///   date        is-between | is-before | is-after | on | not-on
  ///   time        is-between | is-before | is-after | on | not-on
  ///   location    is-inside | is-not-inside | is-inside-any | is-not-inside-any
  ///   player_tag  is | contains | empty | not-empty
  ///   player_name is | contains | empty | not-empty
  ///   player_os   is | is-not | contains | not-contains | empty | not-empty
  ///
  /// Only date and time were implemented. Everything else fell through to a
  /// branch that marked the restriction passed and logged "treating as always
  /// play", so location, tag, name and OS rules were not merely broken --
  /// they were silently ignored, and content played on every device
  /// regardless of what was configured.
  ///
  /// Restrictions also carry a logic_operator joining each to the previous
  /// one, which was never read: every set was evaluated as a flat AND, so an
  /// OR condition withheld content it should have played.
  bool checkRestrictions(List<Restriction>? restrictions) {
    if (restrictions == null || restrictions.isEmpty) {
      _debugLog('checkRestrictions: none provided -> allowed');
      return true;
    }

    final now = DateTime.now();

    // AND binds tighter than OR, the usual reading: A AND B OR C is
    // (A AND B) OR C. Consecutive AND-joined restrictions are collected into
    // a group, a group ends at each OR, and the result is true if any group
    // passes. The first restriction's operator is ignored -- there is
    // nothing before it to join to.
    final groups = <List<Restriction>>[];
    var current = <Restriction>[];
    for (var i = 0; i < restrictions.length; i++) {
      final joinsWithOr =
          i > 0 && (restrictions[i].logicOperator ?? 'AND').toUpperCase() == 'OR';
      if (joinsWithOr) {
        groups.add(current);
        current = <Restriction>[];
      }
      current.add(restrictions[i]);
    }
    groups.add(current);

    var allowed = false;
    final trace = <String>[];
    for (final group in groups) {
      var groupPasses = true;
      for (final restriction in group) {
        final pass = _evaluateRestriction(restriction, now);
        trace.add('${restriction.type}/${restriction.operator}/'
            '${restriction.values} -> ${pass ? "PASS" : "FAIL"}');
        if (!pass) {
          groupPasses = false;
          break; // rest of an AND group cannot rescue it
        }
      }
      if (groupPasses) {
        allowed = true;
        break; // any passing OR group is enough
      }
    }

    _debugLog('checkRestrictions: ${trace.join(" | ")} '
        '-> $allowed (groups=${groups.length})');
    return allowed;
  }

  /// One restriction, independent of how it joins to its neighbours.
  ///
  /// Returns true for anything it cannot evaluate -- an unknown type, or a
  /// device attribute the backend never sent. Failing OPEN is deliberate: a
  /// rule the player does not understand must not be able to blank an entire
  /// fleet at once, which is far worse on signage than showing content that
  /// should have been withheld. Every such case is logged rather than passed
  /// over silently.
  bool _evaluateRestriction(Restriction restriction, DateTime now) {
    final result = _evaluateRestrictionRule(restriction, now);
    // A "don't play when" rule the backend could not rewrite into the
    // opposite operator (device attribute, location, long date ranges)
    // arrives with logic_operator NOT: its result is negated, as on Android.
    // It used to be read as an ordinary rule, so it played the opposite way.
    final applied = applyLogicOperator(restriction.logicOperator, result);
    if (applied != result) {
      _debugLog('checkRestrictions: ${restriction.type} rule is negated '
          '(NOT): $result -> $applied');
    }
    return applied;
  }

  bool _evaluateRestrictionRule(Restriction restriction, DateTime now) {
    if (restriction.type == null || restriction.operator == null) {
      _debugLog('checkRestrictions: malformed restriction '
          '(type=${restriction.type} operator=${restriction.operator}) -> pass');
      return true;
    }

    switch (restriction.type) {
      case "date":
        return _checkDateRestriction(restriction, now);
      case "time":
        return _checkTimeRestriction(restriction, now);
      case "location":
        return _checkLocationRestriction(restriction);
      case "player_tag":
        return _checkTextRestriction(
            restriction, _devicePlayerTags, 'player_tag');
      case "player_name":
        return _checkTextRestriction(
            restriction, _devicePlayerName, 'player_name');
      case "player_os":
        return _checkTextRestriction(
            restriction, [Platform.operatingSystem], 'player_os');
      case "player_attribute":
        // Values set in the CMS (Device attributes); values[0] is the key.
        // They used to be ignored, so these rules always passed on Windows.
        return PlayerAttributes.instance
            .matches(restriction.operator, restriction.values);
      default:
        _debugLog("checkRestrictions: unknown type '${restriction.type}' "
            "-> pass (not evaluated)");
        return true;
    }
  }

  // -- Device attributes the non-date/time restrictions test against --
  //
  // All of these already arrive in the pairing payload and were simply never
  // read out of it: data.name, data.tags, data.locationName and
  // settings.latitude / settings.longitude.
  List<String> _devicePlayerTags = const [];
  List<String> _devicePlayerName = const [];
  String? _deviceLocationName;

  /// Adopts the device tags that arrive alongside a published campaign.
  ///
  /// The backend resolves this device's tags and attaches them to the
  /// campaign as player_tags. That -- not the pairing response -- is where
  /// they actually arrive, which is why player_tag restrictions never
  /// matched: the player was reading data['tags'] from the pairing payload,
  /// which stays empty, so the comparison ran against nothing.
  ///
  /// Anything already known from the pairing payload is kept and merged, so
  /// a device that does have tags there does not lose them when a campaign
  /// arrives without any.
  void _adoptPlayerTagsFromCampaigns(List<Campaign>? campaigns) {
    if (campaigns == null || campaigns.isEmpty) return;
    final fromCampaigns = <String>{};
    for (final campaign in campaigns) {
      for (final tag in campaign.playerTags ?? const <String>[]) {
        if (tag.trim().isNotEmpty) fromCampaigns.add(tag.trim());
      }
    }
    if (fromCampaigns.isEmpty) return;
    final merged = <String>{..._devicePlayerTags, ...fromCampaigns}.toList();
    if (merged.length != _devicePlayerTags.length) {
      _devicePlayerTags = merged;
      _debugLog('player tags from campaign payload: $fromCampaigns '
          '-> device tags now $_devicePlayerTags');
    }
  }

  /// Re-reads this device's own tags, name and location from the backend.
  ///
  /// These were captured once, from the pairing response, and never refreshed
  /// -- so a tag added in the CMS after the player paired never reached it.
  /// Confirmed in the field: a player tagged "windows9" in the CMS evaluated
  /// player_tag/is/[windows9] as FAIL, because its stored copy of data.tags
  /// was still the empty list it paired with. The rule was correct, the
  /// device's idea of itself was stale.
  ///
  /// Deliberately separate from _checkPairingStatus even though it calls the
  /// same endpoint: that method also drives pairing state and handles
  /// action_stop_player, and none of that should run just because a campaign
  /// was published. This only updates the attributes and is otherwise silent.
  Future<void> _refreshDeviceAttributes() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isAndroid) return;
    try {
      Map<String, dynamic> requestBody;
      if (Platform.isAndroid) {
        requestBody = {
          "platform": "android",
          "macAddress": [
            {"mac": macAddresses['wlan0'] ?? "123123", "interface": "wlan0"},
            {"mac": macAddresses['eth0'] ?? "123213", "interface": "eth0"}
          ]
        };
      } else if (Platform.isLinux) {
        requestBody = {"platform": "linux", "uuid": await getDeviceIDForLinux()};
      } else {
        requestBody = {"platform": "windows", "uuid": await getDeviceID()};
      }

      final response = await ApiRepository().postData(
        "player/connection/",
        requestBody,
        null,
      );
      if (response is Map<String, dynamic>) {
        _captureRestrictionContext(response);
        // Kept in step so a later launch restores the refreshed attributes
        // rather than the ones this device originally paired with.
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('apiResponse', jsonEncode(response));
      }
    } catch (error) {
      // Best effort: a failed refresh must not stop content being published.
      // The previously captured attributes stay in use.
      _debugLog('device attribute refresh failed: $error');
    }
  }

  /// Pulls the attributes restrictions are evaluated against out of the
  /// stored pairing response.
  void _captureRestrictionContext(Map<String, dynamic> response) {
    try {
      final data = response['data'];
      if (data is Map) {
        final id = data['id']?.toString();
        if (id != null && id.isNotEmpty) _devicePlayerId = id;
        // The pairing response carries the screen's attributes too (attrs).
        unawaited(PlayerAttributes.instance
            .load()
            .then((_) => PlayerAttributes.instance.applyFromCms(data)));
        // Tags applied directly AND tags inherited from player groups. The
        // backend models the latter separately (players.service.ts exposes
        // tagsFromGroups from player.playerGroups), and a tag inherited from
        // a group is still a tag as far as anyone configuring a restriction
        // is concerned -- reading only data['tags'] silently ignored every
        // group-assigned one.
        _devicePlayerTags = [
          ..._asStringList(data['tags']),
          ..._asStringList(data['playerGroups']),
        ];
        final name = data['name'];
        _devicePlayerName =
            (name is String && name.trim().isNotEmpty) ? [name] : const [];
        final location = data['locationName'];
        _deviceLocationName = (location is String && location.trim().isNotEmpty)
            ? location
            : null;
      }
      final settings = response['settings'];
      if (settings is Map) {
        final lat = settings['latitude'];
        final lon = settings['longitude'];
        if (lat is num && lon is num && !(lat == 0 && lon == 0)) {
          devicesinfo['latitude'] = lat.toDouble();
          devicesinfo['longitude'] = lon.toDouble();
        }
      }
      _debugLog('restriction context: tags=$_devicePlayerTags '
          '(direct=${_asStringList((response['data'] as Map?)?['tags'])} '
          'fromGroups=${_asStringList((response['data'] as Map?)?['playerGroups'])}) '
          'name=$_devicePlayerName location=$_deviceLocationName '
          'os=${Platform.operatingSystem}');
    } catch (error) {
      _debugLog('restriction context capture failed: $error');
    }
  }

  /// Tolerates a bare string as well as a list -- a single tag does not
  /// necessarily arrive wrapped in one, and objects carry their label under
  /// name or title.
  List<String> _asStringList(dynamic value) {
    if (value == null) return const [];
    if (value is List) {
      return value
          .map((e) =>
              e is Map ? (e['name'] ?? e['title'] ?? '').toString() : e.toString())
          .where((e) => e.trim().isNotEmpty)
          .toList();
    }
    if (value is String) {
      return value
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return const [];
  }

  /// player_tag, player_name and player_os:
  /// is | is-not | contains | not-contains | empty | not-empty.
  ///
  /// [deviceValues] is what this device carries for that attribute -- one
  /// entry for name and OS, potentially several for tags. A positive
  /// operator passes when ANY entry matches, which is what makes
  /// "tag is lobby" behave as expected on a device tagged lobby AND retail.
  /// Comparison ignores case and surrounding whitespace, since these are
  /// free text typed into the CMS.
  bool _checkTextRestriction(
      Restriction restriction, List<String> deviceValues, String label) {
    final operator = _normalizeRestrictionOperator(restriction.operator);
    final wanted = (restriction.values ?? const [])
        .map((v) => v.trim().toLowerCase())
        .where((v) => v.isNotEmpty)
        .toList();
    final have = deviceValues
        .map((v) => v.trim().toLowerCase())
        .where((v) => v.isNotEmpty)
        .toList();

    switch (operator) {
      case 'empty':
        return have.isEmpty;
      case 'not-empty':
        return have.isNotEmpty;
      case 'is':
        if (wanted.isEmpty) return true;
        return have.any(wanted.contains);
      case 'is-not':
        if (wanted.isEmpty) return true;
        return !have.any(wanted.contains);
      case 'contains':
        if (wanted.isEmpty) return true;
        return have.any((h) => wanted.any((w) => h.contains(w)));
      case 'not-contains':
        if (wanted.isEmpty) return true;
        return !have.any((h) => wanted.any((w) => h.contains(w)));
      default:
        _debugLog("checkRestrictions: $label has no handler for operator "
            "'$operator' -> pass (not evaluated)");
        return true;
    }
  }

  /// location: is-inside | is-not-inside | is-inside-any | is-not-inside-any.
  ///
  /// Matches the location NAME assigned to the player in the CMS. The "-any"
  /// variants differ only in that the CMS lets several locations be listed;
  /// the membership test is the same either way, so they share it.
  ///
  /// Coordinates are also accepted: when the values parse as latitude and
  /// longitude, the device's own reported position is compared against them
  /// with a radius (third value, default 500 m).
  bool _checkLocationRestriction(Restriction restriction) {
    final operator = _normalizeRestrictionOperator(restriction.operator);
    final values = restriction.values ?? const <String>[];
    final negated =
        operator == 'is-not-inside' || operator == 'is-not-inside-any';

    final coords = _tryParseCoordinates(values);
    // Player Configuration -> "Player Location Name": a picked place stands
    // in for the device's own position and location name.
    final manual = Platform.isWindows ? _config.manualLocation : null;
    if (coords != null) {
      final lat = manual?.lat ?? devicesinfo['latitude'];
      final lon = manual?.lng ?? devicesinfo['longitude'];
      if (lat is! num || lon is! num || (lat == 0 && lon == 0)) {
        _debugLog('checkRestrictions: location rule needs coordinates this '
            'device has not reported -> pass (not evaluated)');
        return true;
      }
      final metres =
          _metresBetween(lat.toDouble(), lon.toDouble(), coords[0], coords[1]);
      final inside = metres <= coords[2];
      _debugLog('checkRestrictions: location ${metres.round()}m from target, '
          'radius ${coords[2].round()}m -> inside=$inside');
      return negated ? !inside : inside;
    }

    final locationName = manual?.name ?? _deviceLocationName;
    if (locationName == null) {
      _debugLog('checkRestrictions: no location assigned to this player '
          '-> pass (not evaluated)');
      return true;
    }
    final have = locationName.trim().toLowerCase();
    final wanted = values
        .map((v) => v.trim().toLowerCase())
        .where((v) => v.isNotEmpty)
        .toList();
    if (wanted.isEmpty) return true;
    final inside = wanted.contains(have);
    return negated ? !inside : inside;
  }

  /// [lat, lon, radiusMetres] when the values look like coordinates.
  List<double>? _tryParseCoordinates(List<String> values) {
    if (values.length < 2) return null;
    final lat = double.tryParse(values[0].trim());
    final lon = double.tryParse(values[1].trim());
    if (lat == null || lon == null) return null;
    if (lat.abs() > 90 || lon.abs() > 180) return null;
    final radius =
        values.length > 2 ? (double.tryParse(values[2].trim()) ?? 500.0) : 500.0;
    return <double>[lat, lon, radius];
  }

  /// Great-circle distance in metres (haversine).
  double _metresBetween(double lat1, double lon1, double lat2, double lon2) {
    const earthRadius = 6371000.0;
    final dLat = _toRadians(lat2 - lat1);
    final dLon = _toRadians(lon2 - lon1);
    final a = math.pow(math.sin(dLat / 2), 2) +
        math.cos(_toRadians(lat1)) *
            math.cos(_toRadians(lat2)) *
            math.pow(math.sin(dLon / 2), 2);
    return 2 * earthRadius * math.asin(math.min(1.0, math.sqrt(a)));
  }

  double _toRadians(double degrees) => degrees * math.pi / 180.0;

  /// Check date restriction based on operator
  bool _checkDateRestriction(Restriction restriction, DateTime now) {
    if (restriction.values == null || restriction.values!.isEmpty) {
      return false;
    }

    final operator = _normalizeRestrictionOperator(restriction.operator);
    final values = restriction.values!;

    try {
      switch (operator) {
        case "is-between":
          if (values.length >= 2) {
            final startDate = DateTime.parse(values[0]);
            final endDate = DateTime.parse(values[1]);
            final startDateOnly =
                DateTime(startDate.year, startDate.month, startDate.day);
            final endDateOnly =
                DateTime(endDate.year, endDate.month, endDate.day);
            final nowDateOnly = DateTime(now.year, now.month, now.day);

            final shouldPlay = (nowDateOnly.isAfter(startDateOnly) ||
                    nowDateOnly.isAtSameMomentAs(startDateOnly)) &&
                (nowDateOnly.isBefore(endDateOnly) ||
                    nowDateOnly.isAtSameMomentAs(endDateOnly));

            print(
                "DATE_CHECK:: is-between - start: ${startDateOnly.toString().split(' ')[0]}, end: ${endDateOnly.toString().split(' ')[0]}, current: ${nowDateOnly.toString().split(' ')[0]}, shouldPlay: $shouldPlay");
            return shouldPlay;
          }
          return false;

        // The backend writes date rules with these meanings (it rewrites
        // "don't play before/after/between" into them), and Android reads
        // them the same way:
        //   on      -- today is one of the listed days
        //   not-on  -- today is none of the listed days
        //   is-before / is-after -- strictly before / after the day
        // "on" used to mean "on or after", "not-on" only looked at the first
        // day (so "don't play between A and B" blocked only day A) and
        // "is-after" included the day itself.
        case "on":
          {
            final shouldPlay = dateIsOneOf(values, now);
            print("DATE_CHECK:: on - targets: $values, shouldPlay: $shouldPlay");
            return shouldPlay;
          }

        case "is-before":
          return values.isNotEmpty && dateIsBefore(values[0], now);

        case "is-after":
          {
            final shouldPlay = values.isNotEmpty && dateIsAfter(values[0], now);
            print("DATE_CHECK:: is-after - target: ${values.isEmpty ? '-' : values[0]}, shouldPlay: $shouldPlay");
            return shouldPlay;
          }

        case "not-on":
          return !dateIsOneOf(values, now);

        default:
          print("Unknown date restriction operator: $operator");
          return false;
      }
    } catch (e) {
      print("Error parsing date restriction: $e");
      return false;
    }
  }

  /// Check time restriction based on operator
  bool _checkTimeRestriction(Restriction restriction, DateTime now) {
    const String reset = '\x1B[0m';
    const String red = '\x1B[31m';
    const String cyan = '\x1B[36m';

    // every-hour carries no values (the CMS's "play webapp every hour"
    // trigger): it holds for the first minute of every hour.
    if (_normalizeRestrictionOperator(restriction.operator) == 'every-hour') {
      return now.minute == 0;
    }

    if (restriction.values == null || restriction.values!.isEmpty) {
      print("${red}TIME_CHECK:: No values provided for time restriction$reset");
      return false;
    }

    final operator = _normalizeRestrictionOperator(restriction.operator);
    final values = restriction.values!;

    print(
        "${cyan}TIME_CHECK:: Checking time restriction - operator: $operator, values: $values, current time: ${now.hour}:${now.minute.toString().padLeft(2, '0')}$reset");

    try {
      switch (operator) {
        case "is-between":
          if (values.length >= 2) {
            final startTime = _parseTimeString(values[0]);
            final endTime = _parseTimeString(values[1]);
            final currentTime =
                DateTime(now.year, now.month, now.day, now.hour, now.minute);
            // Both ends are anchored to TODAY by _parseTimeString, so an
            // overnight window such as 22:00-06:00 could never be true: end
            // (06:00 today) is chronologically before start (22:00 today), so
            // "start <= now <= end" fails at every instant. When end is before
            // start the range wraps past midnight and the test is
            // "at/after start" OR "at/before end", not AND.
            //
            // Only reachable when end < start, a case that previously always
            // returned false, so this can turn "never plays" into "plays in
            // the intended window" and cannot change any window that works
            // today.
            final wrapsMidnight = endTime.isBefore(startTime);
            final atOrAfterStart = !currentTime.isBefore(startTime);
            final atOrBeforeEnd = !currentTime.isAfter(endTime);
            final result = wrapsMidnight
                ? (atOrAfterStart || atOrBeforeEnd)
                : (atOrAfterStart && atOrBeforeEnd);
            print(
                "${cyan}TIME_CHECK:: is-between - start: ${startTime.hour}:${startTime.minute.toString().padLeft(2, '0')}, end: ${endTime.hour}:${endTime.minute.toString().padLeft(2, '0')}, current: ${currentTime.hour}:${currentTime.minute.toString().padLeft(2, '0')}, result: $result$reset");
            return result;
          }
          return false;

        case "on":
          if (values.isNotEmpty) {
            final targetTime = _parseTimeString(values[0]);
            final targetHour = targetTime.hour;
            final targetMinute = targetTime.minute;
            final currentHour = now.hour;
            final currentMinute = now.minute;

            final shouldPlay =
                currentHour == targetHour && currentMinute == targetMinute;

            print(
                "${cyan}TIME_CHECK:: on - target: ${targetHour.toString().padLeft(2, '0')}:${targetMinute.toString().padLeft(2, '0')}, current: ${currentHour.toString().padLeft(2, '0')}:${currentMinute.toString().padLeft(2, '0')}, result: $shouldPlay$reset");
            return shouldPlay;
          }
          return false;

        case "is-before":
          if (values.isNotEmpty) {
            final targetTime = _parseTimeString(values[0]);
            final currentTime =
                DateTime(now.year, now.month, now.day, now.hour, now.minute);
            final result = currentTime.isBefore(targetTime);
            print(
                "TIME_CHECK:: is-before - target: ${targetTime.hour}:${targetTime.minute.toString().padLeft(2, '0')}, current: ${currentTime.hour}:${currentTime.minute.toString().padLeft(2, '0')}, result: $result");
            return result;
          }
          return false;

        case "is-after":
          if (values.isNotEmpty) {
            final targetTime = _parseTimeString(values[0]);
            final currentTime =
                DateTime(now.year, now.month, now.day, now.hour, now.minute);
            final result = currentTime.isAfter(targetTime) ||
                currentTime.isAtSameMomentAs(targetTime);
            print(
                "${cyan}TIME_CHECK:: is-after - target: ${targetTime.hour}:${targetTime.minute.toString().padLeft(2, '0')}, current: ${currentTime.hour}:${currentTime.minute.toString().padLeft(2, '0')}, result: $result$reset");
            return result;
          }
          return false;

        case "not-on":
          if (values.isNotEmpty) {
            final targetTime = _parseTimeString(values[0]);
            final currentTime =
                DateTime(now.year, now.month, now.day, now.hour, now.minute);
            final result = !(currentTime.isAtSameMomentAs(targetTime));
            print(
                "TIME_CHECK:: not-on - target: ${targetTime.hour}:${targetTime.minute.toString().padLeft(2, '0')}, current: ${currentTime.hour}:${currentTime.minute.toString().padLeft(2, '0')}, result: $result");
            return result;
          }
          return false;

        default:
          print("TIME_CHECK:: Unknown time restriction operator: $operator");
          return false;
      }
    } catch (e) {
      print("TIME_CHECK:: Error parsing time restriction: $e");
      return false;
    }
  }

  /// Parse time string (HH:mm or HH:mm:ss) to DateTime
  DateTime _parseTimeString(String timeStr) {
    // Trim whitespace from the time string to handle cases like "07: 04"
    final trimmed = timeStr.trim();
    final parts = trimmed.split(':');
    if (parts.length < 2) {
      throw FormatException("Invalid time format: $timeStr");
    }
    // Trim whitespace from each part to handle cases like "07: 04"
    final hour = int.parse(parts[0].trim());
    final minute = int.parse(parts[1].trim());
    final second = parts.length > 2 ? int.parse(parts[2].trim()) : 0;
    return DateTime(DateTime.now().year, DateTime.now().month,
        DateTime.now().day, hour, minute, second);
  }

  /// Normalize operator strings coming from backend.
  /// Accepts variants like: isbetween / is-between / is_between, noton / not-on, etc.
  String _normalizeRestrictionOperator(String? op) {
    if (op == null) return '';
    final raw = op.trim().toLowerCase();
    final compact = raw
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll('_', '')
        .replaceAll('-', '');

    switch (compact) {
      case 'isbetween':
        return 'is-between';
      case 'isbefore':
        return 'is-before';
      case 'isafter':
        return 'is-after';
      case 'noton':
        return 'not-on';
      // location
      case 'isinside':
        return 'is-inside';
      case 'isnotinside':
        return 'is-not-inside';
      case 'isinsideany':
        return 'is-inside-any';
      case 'isnotinsideany':
        return 'is-not-inside-any';
      // player_tag / player_name / player_os
      case 'is':
        return 'is';
      case 'isnot':
        return 'is-not';
      case 'contains':
        return 'contains';
      case 'notcontains':
      case 'doesnotcontain':
        return 'not-contains';
      case 'empty':
      case 'isempty':
        return 'empty';
      case 'notempty':
      case 'isnotempty':
        return 'not-empty';
      default:
        // Best-effort: normalize underscores to hyphens.
        return raw.replaceAll('_', '-');
    }
  }

  Future<void> launchUrl(String url) async {
    if (await canLaunch(url)) {
      await launch(url);
    } else {
      throw 'Could not launch $url';
    }
  }
}
