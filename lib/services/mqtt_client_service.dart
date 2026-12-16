import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:mqtt5_client/mqtt5_client.dart';
import 'package:mqtt5_client/mqtt5_server_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:typed_data/typed_data.dart';

import 'app_sdk.dart';
import 'content_pop.dart';
import 'data_saving_log_batcher.dart';

import 'package:digital_signage/utils/debug_log.dart' as debug;
import 'package:digital_signage/utils/globle_variable.dart';

const String mqttBroker = 'api.signagex.ai';
const int mqttPort = 443;
const String mqttWebSocketPath = '/mqtt';

// Diagnostic-only file logger -- see debug_log.dart for why this exists
// (release-mode Windows exes are GUI-subsystem, print() output goes
// nowhere visible no matter how the exe is launched) and why it funnels
// through a shared write queue instead of writing directly.
Future<void> _debugLog(String message) =>
    debug.debugLog('MqttClientService', message);

/// MQTT keep-alive, in seconds. It must also go in the CONNECT message
/// (keepAliveFor): a custom connect message without it sends 0, and the
/// broker then never drops a dead connection (nor publishes its Last Will).
const int mqttKeepAliveSeconds = 30;

/// The Last Will: this connection's `session` and when it connected, so the
/// backend can tell an older connection's offline from a real one.
Map<String, Object> offlineWillPayload(String session, DateTime connectedAt) => {
      'status': 'offline',
      'session': session,
      'connected_at': connectedAt.millisecondsSinceEpoch,
    };

/// A fresh id for one MQTT connection (status `session`).
String newStatusSession() {
  final random = Random.secure();
  final bytes = List<int>.generate(8, (_) => random.nextInt(256));
  return '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}-'
      '${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
}

/// Adds the connection's `session` to a `{status: online|offline}` message
/// that has none, and to an `online` its time (`ts`, ms), as the Linux player
/// sends them. Anything else is returned unchanged.
String withStatusSession(String message, String session, {DateTime? now}) {
  try {
    final decoded = jsonDecode(message);
    if (decoded is! Map || decoded['status'] == null) return message;
    final hasSession =
        decoded['session'] is String && (decoded['session'] as String).isNotEmpty;
    final needsTs = decoded['status'] == 'online' && decoded['ts'] == null;
    if (hasSession && !needsTs) return message;
    return jsonEncode({
      ...decoded,
      if (!hasSession) 'session': session,
      if (needsTs) 'ts': (now ?? DateTime.now()).millisecondsSinceEpoch,
    });
  } catch (_) {
    return message;
  }
}

/// Commands that must run only when sent, never when the broker replays a
/// retained copy after a reconnect.
const retainedOneShotActions = <String>{
  'action_reboot',
  'action_send_logs',
  'play_on_demand',
  'stop_on_demand',
  'run_interactivity',
  'request_now_playing',
  'capture_proof_screenshot',
  'start_remote_view',
  'stop_remote_view',
  'press_home',
  'press_back',
  'send_text',
  'click',
};

/// The screen's `{code}/#` subscription.
///
/// QoS 1 (at least once), the contract for every player topic: a command
/// sent while the link hiccups is redelivered instead of lost.
///
/// Retain As Published OFF: the retain flag then means what the one-shot
/// guard above needs, "a stored copy replayed because we (re)subscribed".
/// mqtt5_client turns it ON by default, so the broker forwarded LIVE
/// commands the backend publishes with retain=1 still flagged retained, and
/// the guard dropped them. Found in the live run on a PC: Reports >
/// Request screenshot (`capture_proof_screenshot`, published retained) was
/// ignored as "a retained one-shot command" every time.
MqttSubscription playerTopicSubscription(String wildcardTopic) =>
    MqttSubscription(
        MqttSubscriptionTopic(wildcardTopic),
        MqttSubscriptionOption()
          ..maximumQos = MqttQos.atLeastOnce
          ..retainAsPublished = false);

bool isRetainedOneShot(String payload) {
  try {
    final decoded = jsonDecode(payload);
    if (decoded is! Map) return false;
    final action = '${decoded['action'] ?? ''}'.toLowerCase();
    return retainedOneShotActions.contains(action);
  } catch (_) {
    return false;
  }
}

class MqttClientService {
  late MqttServerClient _client;

  String _session = newStatusSession();

  /// This connection's status session id (sent with every status).
  String get session => _session;
  final ValueNotifier<String> receivedMessageNotifier =
      ValueNotifier<String>('');

  Function(String)? onMessageReceived;

  /// `{code}/remote/v2/command` (payload, retained).
  void Function(String payload, bool retained)? onRemoteV2Command;
  /// Kiosk campaign messages ({playerCode}/kiosk), kept out of the content
  /// handler above.
  void Function(String)? onKioskMessageReceived;

  /// Called after every (re)connect. The player says what it plays only when
  /// that changes, so after a reconnect it says it once more: the CMS waits
  /// for that line before deciding a screen lost its content.
  void Function()? onBackOnline;

  void _notifyBackOnline() {
    try {
      onBackOnline?.call();
    } catch (error) {
      print('MQTT_LOGS:: onBackOnline failed: $error');
    }
  }

  // Feeds the "connectivity" block of the resource_usage payload, mirroring
  // MqttClientHelper.getMqttStats() on the Android player.
  int successRequests = 0;
  int failedRequests = 0;
  final DateTime _serviceStartTime = DateTime.now();
  Duration _totalConnectedDuration = Duration.zero;
  DateTime? _connectedSince;

  int get timeConnectedPercent {
    final totalMs =
        DateTime.now().difference(_serviceStartTime).inMilliseconds;
    if (totalMs <= 0) return 0;
    var connectedMs = _totalConnectedDuration.inMilliseconds;
    if (_connectedSince != null) {
      connectedMs += DateTime.now().difference(_connectedSince!).inMilliseconds;
    }
    return ((connectedMs * 100) / totalMs).clamp(0, 100).round();
  }

  MqttClientService() {
    _initializeClient();
  }

  void _initializeClient() {
    final fullUri = 'wss://$mqttBroker:$mqttPort$mqttWebSocketPath';
    _client = MqttServerClient.withPort(
      fullUri,
      'flutter_client_${DateTime.now().millisecondsSinceEpoch}',
      mqttPort,
    );

    _client.useWebSocket = true;
    // The alternate implementation hand-writes the upgrade request with a
    // trailing space after "HTTP/1.1", which api.signagex.ai's proxy rejects
    // with 400 Bad Request. The standard dart:io WebSocket sends a valid one.
    _client.useAlternateWebSocketImplementation = false;
    _client.secure = false;

    _client.websocketProtocols = ['mqtt'];

    _client.keepAlivePeriod = mqttKeepAliveSeconds;
    _client.logging(on: true);

    _client.autoReconnect = true;
    _client.resubscribeOnAutoReconnect = true;

    _client.onConnected = _onConnected;
    _client.onDisconnected = _onDisconnected;
    _client.onSubscribed = _onSubscribed;
    _client.onAutoReconnect = _onAutoReconnect;
    _client.onAutoReconnected = _onAutoReconnected;
  }

  // W03: connect() and subscribe() used to each call _client.updates.listen()
  // on every invocation (duplicate-delivery bug, fixed by a boolean
  // "attached once" guard). But mqtt5_client replaces its subscriptions
  // manager -- and therefore the `updates` stream instance -- on every
  // connect() (verified directly against the mqtt5_client 4.5.3 source),
  // so a one-time-only boolean guard just traded "duplicate delivery" for
  // a worse bug: after any reconnect (this service's own connect() calls
  // _client.disconnect() then reconnects when already connected/
  // connecting, and mqtt5_client's own autoReconnect can trigger it too),
  // the *new* updates stream has no listener on it at all -- the old
  // subscription is still technically active, but on a stream object nothing
  // publishes to anymore. Messages (including publish_campaign and every
  // remote-view command) then silently stop arriving, while the socket
  // itself reconnects and looks perfectly healthy. Owning a real
  // StreamSubscription and re-attaching it -- cancelling the old one
  // first -- on every successful connect fixes both: never more than one
  // live listener, and never a stale one pointed at a replaced stream.
  StreamSubscription<List<MqttReceivedMessage<MqttMessage?>>?>?
      _updatesSubscription;

  // W03: serializes connect() calls -- a manual reconnect (e.g. from
  // _monitorConnectivity's connectivity-restore path) overlapping with
  // mqtt5_client's own autoReconnect, or two manual calls in quick
  // succession, used to interleave against the same _client instance with
  // no coordination at all.
  Future<void>? _connectingFuture;

  // The Last Will topic the current connection registered, or '' for none.
  // The will can only be set when connecting, and on a fresh launch MQTT
  // connects before pairing has returned the player code -- so that first
  // connection has no will, and closing the player never told the CMS it
  // went offline. See [hasWillFor].
  String _willTopic = '';

  /// Whether the current connection will mark [playerCode] offline when it
  /// drops. False means the caller should reconnect now that it knows the
  /// code.
  bool hasWillFor(String playerCode) =>
      playerCode.isNotEmpty && _willTopic == '$playerCode/player_status';

  // ────────────────────────────────
  // Callbacks
  // ────────────────────────────────
  void _onConnected() {
    print('MQTT_LOGS:: Connected callback fired');
    print('MQTT_LOGS:: Connection state: ${_client.connectionStatus?.state}');
    _connectedSince = DateTime.now();
    // Back online: send the proof of play, app events and plugin values
    // queued while offline.
    unawaited(ContentProofOfPlay.instance.flush());
    Future<void>.delayed(const Duration(seconds: 2), AppSdkController.instance.flush);
  }

  void _onDisconnected() {
    print('MQTT_LOGS:: Disconnected callback fired');
    print('MQTT_LOGS:: Connection state: ${_client.connectionStatus?.state}');
    print(
        'MQTT_LOGS:: Disconnection origin: ${_client.connectionStatus?.disconnectionOrigin}');
    print('MQTT_LOGS:: Auto-reconnect enabled: ${_client.autoReconnect}');
    if (_connectedSince != null) {
      _totalConnectedDuration +=
          DateTime.now().difference(_connectedSince!);
      _connectedSince = null;
    }
  }

  void _onSubscribed(MqttSubscription subscription) {
    print('MQTT_LOGS:: Subscribed to topic: ${subscription.topic.rawTopic}');
  }

  void _onAutoReconnect() {
    print('MQTT_LOGS:: Auto-reconnecting...');
  }

  void _onAutoReconnected() {
    print('MQTT_LOGS:: Auto-reconnected successfully');
  }

  // A laptop sleep/resume (or any drop severe enough that the broker's own
  // keepalive-timeout detection, not our own disconnect, is what notices)
  // used to leave the CMS stuck showing "offline" indefinitely -- not just
  // for the sleep duration itself. Every connect() call generated a BRAND
  // NEW client ID from the current timestamp, so on resume the app opened
  // an entirely new broker session and immediately published "online",
  // while the *old* (pre-sleep) session -- still registered under its own
  // timestamp ID, with its own Last Will still pending -- got detected as
  // dead by the broker on its own schedule and fired {"status":"offline"}
  // (retained) afterwards, silently overwriting the fresh "online" status.
  // Nothing corrected it until the next 30s heartbeat, and if it happened
  // again before that landed, it could look stuck for a lot longer.
  // Reconnecting with the SAME client ID every time means the broker
  // recognizes it as the same session and supersedes the old one outright,
  // instead of racing two independent sessions' Last Wills against each
  // other.
  String? _stableClientId;

  Future<String> _getStableClientId() async {
    if (_stableClientId != null) return _stableClientId!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('mqtt_stable_client_id');
    if (id == null || id.isEmpty) {
      final rand = Random();
      id = 'signagex_${List.generate(20, (_) => rand.nextInt(16).toRadixString(16)).join()}';
      await prefs.setString('mqtt_stable_client_id', id);
    }
    _stableClientId = id;
    return id;
  }

  // ────────────────────────────────
  // Connect - using wss://api.signagex.ai/mqtt
  // ────────────────────────────────
  Future<void> connect() {
    // W03: if a connect is already in flight, wait for that one instead of
    // starting a second, overlapping attempt against the same client.
    final inFlight = _connectingFuture;
    if (inFlight != null) return inFlight;
    final future = _connectInternal();
    _connectingFuture = future;
    // whenComplete() returns a NEW future that completes with the SAME error
    // as the one it wraps. That derived future was discarded, so every
    // failed connect produced an unhandled async error -- nobody was
    // listening to it, even though the caller dutifully catches the original
    // future returned below.
    //
    // On Windows release builds that was fatal, not cosmetic: an unhandled
    // async error reaches PlatformDispatcher.onError, which returned false
    // ("not handled"), and the process was then torn down with
    // STATUS_FAIL_FAST_EXCEPTION (0xC0000602). Matches the watchdog log
    // exactly -- "player exit=3221227010" roughly 23 seconds after launch,
    // which is the 20s connect timeout plus startup. The watchdog then
    // correctly restarted it, which is what the reopening loop actually was:
    // not a watchdog bug, and not the window being closed, but the player
    // killing itself every time a connection attempt timed out.
    //
    // catchError here only silences the ORPHAN. The real error still
    // propagates to whoever awaits the future returned below.
    unawaited(future.whenComplete(() {
      if (identical(_connectingFuture, future)) _connectingFuture = null;
    }).catchError((Object _) {}));
    return future;
  }

  Future<void> _connectInternal() async {
    try {
      print(
          'MQTT_LOGS:: Connecting to wss://$mqttBroker:$mqttPort$mqttWebSocketPath');
      print('MQTT_LOGS:: Using mqtt5_client package with WSS');

      try {
        if (_client.connectionStatus?.state == MqttConnectionState.connected ||
            _client.connectionStatus?.state == MqttConnectionState.connecting) {
          _client.disconnect();
          await Future.delayed(const Duration(milliseconds: 500));
        }
      } catch (e) {}

      final clientId = await _getStableClientId();
      final connMessage = MqttConnectMessage()
          .withClientIdentifier(clientId)
          .keepAliveFor(mqttKeepAliveSeconds)
          .startClean();

      // Matches the working Android player's presence protocol: a Last Will
      // registered with the broker so it auto-publishes {"status":"offline"}
      // to <topic>/player_status the moment this client drops off
      // ungracefully (crash, power loss, network cut) -- this is what the
      // dashboard's Online/Offline actually reads. Without a will (the
      // previous state of this file), the backend had no way to ever learn
      // the player went offline except our own graceful disconnect, which
      // explains the stuck "Online" + "Sync Issue" combination reported in
      // the CMS.
      _willTopic = '';
      // Each connection gets its own session id, carried by the Last Will
      // and by every status this connection sends, so the backend can drop
      // an older connection's will that lands after a newer "online"
      // (mqtt-player.handler handlePlayerStatus).
      _session = newStatusSession();
      final connectedAt = DateTime.now();
      if (globleTopic.isNotEmpty) {
        final willPayload = Uint8Buffer();
        willPayload.addAll(utf8.encode(
            jsonEncode(offlineWillPayload(_session, connectedAt))));
        connMessage
            .will()
            .withWillTopic('$globleTopic/player_status')
            .withWillPayload(willPayload)
            .withWillQos(MqttQos.atLeastOnce)
            .withWillRetain();
        _willTopic = '$globleTopic/player_status';
      }

      _client.connectionMessage = connMessage;

      print(
          'MQTT_LOGS:: Connecting via WSS to wss://$mqttBroker:$mqttPort$mqttWebSocketPath');
      print('MQTT_LOGS:: Client ID: ${connMessage.payload.clientIdentifier}');
      print('MQTT_LOGS:: WebSocket enabled: ${_client.useWebSocket}');
      print('MQTT_LOGS:: Secure: ${_client.secure}');

      // Was 60 seconds, which is what made the "stuck on no internet"
      // report so much worse than it needed to be. Captured in Windows
      // Sandbox over Ethernet: the first attempt sat for a full minute
      // before reporting
      //   TimeoutException: Connection timeout - broker did not respond
      // while a plain HTTPS request to the same host from the same machine
      // at the same moment returned HTTP 200. So the network was fine and
      // the player still showed a no-internet screen for 60 seconds before
      // it could even begin to recover, and each retry cost another full
      // minute.
      //
      // 20s is well beyond a healthy WSS handshake (the successful
      // connection in that same capture completed in under a second) while
      // letting a failed attempt be retried three times in the time the old
      // value allowed one.
      await _client.connect().timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          print('MQTT_LOGS:: Connection timeout after 20 seconds');
          _client.disconnect();
          throw TimeoutException('Connection timeout - broker did not respond');
        },
      );

      int attempts = 0;
      const maxAttempts = 100;

      while (attempts < maxAttempts) {
        final connectionState = _client.connectionStatus?.state;

        if (connectionState == MqttConnectionState.connected) {
          print('MQTT_LOGS:: Successfully connected!');
          print('MQTT_LOGS:: Connection status: ${_client.connectionStatus}');
          _debugLog('connect(): SUCCESS, will topic set for globleTopic="$globleTopic"');

          // W03: cancel any subscription from a previous connect before
          // attaching a new one -- the previous stream instance may
          // already be defunct (mqtt5_client replaces it on every
          // connect), and this guarantees exactly one live listener
          // either way.
          await _updatesSubscription?.cancel();
          _updatesSubscription = _client.updates
              .listen((List<MqttReceivedMessage<MqttMessage?>>? c) {
            _handleReceivedMessage(c);
          });

          // Explicit "online" companion to the will registered above --
          // the will only fires on an *unexpected* drop, so we still need
          // to say "online" ourselves right after every successful connect
          // (including reconnects) for the dashboard to flip back from
          // whatever it last saw.
          if (globleTopic.isNotEmpty) {
            publish(
              '$globleTopic/player_status',
              jsonEncode({'status': 'online'}),
            );
          }
          _notifyBackOnline();

          return;
        } else if (connectionState == MqttConnectionState.faulted ||
            connectionState == MqttConnectionState.disconnected) {
          print('MQTT_LOGS:: Connection failed!');
          print('MQTT_LOGS:: State: $connectionState');
          print('MQTT_LOGS:: Connection status: ${_client.connectionStatus}');
          _client.disconnect();
          throw Exception('Failed to connect: State=$connectionState');
        }

        await Future.delayed(const Duration(milliseconds: 100));
        attempts++;
      }

      final finalState = _client.connectionStatus?.state;
      print('MQTT_LOGS:: Connection timeout, state: $finalState');
      _client.disconnect();
      throw Exception('Connection timeout: State=$finalState');
    } catch (e, st) {
      print('MQTT_LOGS:: Connection exception: $e');
      print('MQTT_LOGS:: Exception type: ${e.runtimeType}');
      if (_client.connectionStatus != null) {
        print('MQTT_LOGS:: Connection status: ${_client.connectionStatus}');
      }
      print('MQTT_LOGS:: Stack trace: $st');
      _debugLog('connect(): FAILED -- $e\n$st');
      try {
        _client.disconnect();
      } catch (_) {}
      rethrow;
    }
  }

  void disconnect() {
    if (_client.connectionStatus?.state == MqttConnectionState.connected) {
      _client.disconnect();
      print('MQTT_LOGS:: Disconnected');
    }
  }

  /// Throws the current client away and builds a brand-new one, so the next
  /// connect() starts from the same state a freshly-launched process would.
  ///
  /// Directly motivated by a captured sandbox failure: after the first
  /// connect timed out, retrying against this same _client made no progress,
  /// yet killing the process and relaunching it connected in UNDER A SECOND
  /// -- same machine, same network, seconds apart. The difference between
  /// those two paths is precisely this object: connect() reuses one _client
  /// for the life of the service (_initializeClient runs only in the
  /// constructor), so whatever state a timed-out attempt leaves behind --
  /// a half-open WebSocket, mqtt5_client's own autoReconnect machinery
  /// spinning, a broker-side session still holding our client id -- is
  /// carried into every subsequent retry forever.
  ///
  /// Retrying the operation was never going to fix a poisoned object. This
  /// makes the retry path reproduce what actually worked.
  Future<void> resetClient() async {
    _debugLog('resetClient(): discarding MQTT client and rebuilding');
    try {
      await _updatesSubscription?.cancel();
    } catch (_) {}
    _updatesSubscription = null;
    try {
      _client.autoReconnect = false; // stop it resurrecting the dead socket
      _client.disconnect();
    } catch (_) {}
    // Drop any in-flight connect bookkeeping; it refers to the old client.
    _connectingFuture = null;
    _initializeClient();
  }

  // W03: "clean up subscriptions on dispose" -- call when this service is
  // being torn down for good (not on an ordinary reconnect, which is
  // handled entirely inside connect() above).
  Future<void> dispose() async {
    await _updatesSubscription?.cancel();
    _updatesSubscription = null;
    disconnect();
  }

  void subscribe(String topic) {
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot subscribe - topic is empty');
      return;
    }
    // Subscribe with the multi-level wildcard, matching the working Android
    // player's MqttClientHelper.subscribe ("$topic/#") -- subscribing to
    // the bare topic only receives messages published to that exact topic,
    // not to sub-topics like "$topic/remote" (where Remote View's
    // press_home/press_back/send_text/click commands actually arrive), so
    // this player was silently never receiving those at all.
    final wildcardTopic = '$topic/#';
    print('MQTT_LOGS:: Subscribing to the topic: $wildcardTopic');
    // QoS 1, Retain As Published off: see [playerTopicSubscription]. Repeats
    // are harmless (identical content re-sends are skipped).
    _client.subscribeWithSubscription(playerTopicSubscription(wildcardTopic));
    _debugLog('subscribe($wildcardTopic)');

    // NOTE: _client.updates is listened to exactly once, guarded by
    // _updatesListenerAttached in connect()'s success branch -- do not add
    // another .listen() call here. See the comment on that field for why
    // (duplicate-delivery bug).
  }

  void _handleReceivedMessage(
      List<MqttReceivedMessage<MqttMessage?>>? messages) {
    if (messages == null || messages.isEmpty) return;

    final recMess = messages[0].payload as MqttPublishMessage;

    final payloadBytes = recMess.payload.message;
    if (payloadBytes == null) return;
    final payload = utf8.decode(payloadBytes.toList());
    final receivedTopic = messages[0].topic ?? '';

    // Remote View v2: signed, encrypted commands have their own handler,
    // which refuses retained copies itself.
    if (receivedTopic.endsWith('/remote/v2/command')) {
      onRemoteV2Command?.call(payload, recMess.header?.retain == true);
      return;
    }
    // Our own remote-view output, echoed back by the {code}/# subscription.
    if (receivedTopic.endsWith('/remote/v2/events') ||
        receivedTopic.endsWith('/remote/v2/hello') ||
        payload.startsWith('{"action":"sealed_v2"')) {
      return;
    }

    // A one-shot command the broker kept (retained) and replays on every
    // reconnect is not a new request: never reboot, play on demand or run a
    // trigger again because the connection came back.
    if (recMess.header?.retain == true && isRetainedOneShot(payload)) {
      _debugLog('ignored a retained one-shot command on ${messages[0].topic}');
      return;
    }

    // Kiosk campaigns ({playerCode}/kiosk, retained) have their own handler;
    // the content handler doesn't know these actions.
    if ((messages[0].topic ?? '').endsWith('/kiosk')) {
      onKioskMessageReceived?.call(payload);
      return;
    }

    if (onMessageReceived != null) {
      onMessageReceived!(payload);
    }

    receivedMessageNotifier.value = payload;
    print('MQTT_LOGS:: New data arrived payload is $payload');
    print(
        'MQTT_LOGS:: New data arrived: topic ...$globleTopic.... <${messages[0].topic}>, payload is $payload');

    try {
      jsonDecode(payload);
    } catch (e) {
      print('Failed to decode JSON: `$e');
    }
  }

  void publishMessage(String topic, Uint8List payload) {
    if (_client.connectionStatus!.state == MqttConnectionState.connected) {
      final Uint8Buffer buffer = Uint8Buffer();
      buffer.addAll(payload);

      _client.publishMessage(
        topic,
        MqttQos.atLeastOnce,
        buffer,
        retain: false,
      );

      print('Message published to topic: $topic');
      successRequests++;
    } else {
      print('Cannot publish: MQTT client not connected.');
      failedRequests++;
    }
  }

  // The backend distinguishes messages by origin via this field -- the CMS
  // web dashboard tags its own outgoing messages "signagex_web", and expects
  // every message the player publishes back to be tagged "windows" so it can
  // resolve the MQTT round trip (pairing confirmation, remote actions, etc.)
  // against the right sender. Centralized here so every publish() call site
  // gets this right without having to remember to set it individually.
  String _withSenderTag(String message) {
    try {
      final decoded = jsonDecode(message);
      if (decoded is Map<String, dynamic>) {
        decoded['sender'] = 'windows';
        return jsonEncode(decoded);
      }
    } catch (_) {}
    return message;
  }

  // Only <player_code>/player_status is retained by default, so the CMS reads
  // a screen's current online/offline state as soon as it subscribes.
  // Everything else used to be retained too, which on <player_code> replaced
  // the CMS's retained playback message with our own player_details or log
  // line: a screen that was closed while content was published reopened to
  // nothing, and never acknowledged it. content_synced also asks for QoS 1.
  /// Connectivity > data saving mode is on (set by the configuration): CMS
  /// log lines are batched every 15 minutes by [logBatcher].
  bool Function()? dataSaving;

  late final DataSavingLogBatcher logBatcher = DataSavingLogBatcher(
    send: (topic, message) => _publishNow(topic, message, MqttQos.atMostOnce, false),
    holding: () => dataSaving?.call() == true,
    canSend: () => isConnected,
  );

  void publish(String topic, String message,
      {MqttQos qos = MqttQos.atMostOnce, bool? retain}) {
    retain ??= topic.endsWith('/player_status');
    if (topic.endsWith('/player_status')) {
      message = withStatusSession(message, _session);
    }
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot publish - topic is empty');
      _debugLog('publish($topic): SKIPPED, topic is empty');
      return;
    }
    if (logBatcher.offer(topic, message)) {
      _debugLog('publish($topic): log line held for the data saving batch');
      return;
    }
    _publishNow(topic, message, qos, retain);
  }

  /// Sent now even in data saving mode. Only for the one log line the CMS
  /// needs promptly: what the screen is playing, which it waits for after a
  /// reconnect before deciding the screen lost its content.
  void publishUnbatched(String topic, String message) {
    if (topic.trim().isEmpty) return;
    _publishNow(topic, message, MqttQos.atMostOnce, false);
  }

  void _publishNow(String topic, String message, MqttQos qos, bool retain) {
    final taggedMessage = _withSenderTag(message);
    if (_client.connectionStatus?.state == MqttConnectionState.connected) {
      // Convert string to Uint8Buffer
      final Uint8Buffer buffer = Uint8Buffer();
      buffer.addAll(utf8.encode(taggedMessage));

      _client.publishMessage(
        topic,
        qos,
        buffer,
        retain: retain,
      );
      print('MQTT_LOGS:: Published message to topic $topic: $taggedMessage');
      successRequests++;
      _debugLog('publish($topic): SENT, ${taggedMessage.length} bytes');
    } else {
      print('MQTT_LOGS:: Cannot publish - client not connected');
      failedRequests++;
      _debugLog(
          'publish($topic): FAILED -- client state is ${_client.connectionStatus?.state}, NOT actually sent');
    }
  }

  /// For content_synced: QoS 1 and never retained (see [publish]).
  void publishSyncAck(String topic, String message) =>
      publish(topic, message, qos: MqttQos.atLeastOnce, retain: false);

  /// Removes the broker's retained message on [topic]: an empty retained
  /// payload is how MQTT deletes one.
  void clearRetained(String topic) =>
      publish(topic, '', qos: MqttQos.atLeastOnce, retain: true);

  bool get isConnected =>
      _client.connectionStatus?.state == MqttConnectionState.connected;
}
