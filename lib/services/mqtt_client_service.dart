import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mqtt5_client/mqtt5_client.dart';
import 'package:mqtt5_client/mqtt5_server_client.dart';
import 'package:typed_data/typed_data.dart';

import 'package:digital_signage/utils/globle_variable.dart';
import 'data_saving_log_batcher.dart';

const String mqttBroker = 'api.signagex.ai';
const int mqttPort = 443;
const String mqttWebSocketPath = '/mqtt';

/// Seconds between MQTT keep-alive pings, sent in the CONNECT message so the
/// broker also drops a dead connection (and publishes the Last Will).
int mqttKeepAliveSeconds() => Platform.isLinux ? 30 : 60;

/// A random id: hex of [bytes] random bytes.
String randomHexId([int bytes = 8]) {
  final random = Random.secure();
  return List.generate(bytes, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// The presence messages on `{code}/player_status`. Each names the
/// connection ([session]), so the backend can tell an older connection's
/// Last Will (published when that connection finally dies, possibly after
/// the screen reconnected) from a real `offline`.
Map<String, Object> onlineStatusPayload(String session, DateTime now) =>
    {'status': 'online', 'session': session, 'ts': now.millisecondsSinceEpoch};

Map<String, Object> offlineWillPayload(String session, DateTime connectedAt) =>
    {'status': 'offline', 'session': session, 'connected_at': connectedAt.millisecondsSinceEpoch};

/// The MQTT client id: one per device, kept across restarts. A new
/// `flutter_client_<time>` id on every connect let the old session linger on
/// the broker next to the new one until its Last Will fired.
Future<String> stableClientId({SharedPreferences? prefs}) async {
  const key = 'mqtt_client_id_v1';
  try {
    final store = prefs ?? await SharedPreferences.getInstance();
    final saved = store.getString(key);
    if (saved != null && saved.isNotEmpty) return saved;
    final id = 'sx_linux_${randomHexId()}';
    await store.setString(key, id);
    return id;
  } catch (_) {
    return 'flutter_client_${DateTime.now().millisecondsSinceEpoch}';
  }
}

class MqttClientService {
  late MqttServerClient _client;
  final ValueNotifier<String> receivedMessageNotifier =
      ValueNotifier<String>('');

  Function(String)? onMessageReceived;
  void Function(String, String, bool)? onRemoteMessageReceived;
  /// Kiosk campaign messages ({playerCode}/kiosk). Kept out of the legacy
  /// content handler, which would not know these actions.
  void Function(String)? onKioskMessageReceived;

  /// Guards against overlapping connect() calls racing each other and
  /// opening two live connections with two different client IDs — every
  /// caller in-flight shares this single attempt instead of starting a
  /// fresh one on top of it.
  Future<void>? _connectFuture;

  /// _client.updates is only safe to read once a connection has actually
  /// been established (it throws a null-check crash before that). We
  /// cancel and re-listen on every successful connect so there's never
  /// more than one active subscription, without ever touching .updates
  /// before the client is ready for it.
  StreamSubscription<List<MqttReceivedMessage<MqttMessage?>>?>?
      _updatesSubscription;

  /// The player code of the most recent connect, kept so presence can be
  /// republished after an automatic reconnect -- see _onAutoReconnected.
  String? _playerCode;

  /// This connection's id, in its presence messages (see onlineStatusPayload).
  String _session = randomHexId();

  final MqttServerClient Function()? _clientFactory;

  MqttClientService({MqttServerClient Function()? clientFactory})
      : _clientFactory = clientFactory {
    _initializeClient();
  }

  void _initializeClient() {
    final fullUri = 'wss://$mqttBroker:$mqttPort$mqttWebSocketPath';
    _client = _clientFactory?.call() ?? MqttServerClient.withPort(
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

    _client.keepAlivePeriod = mqttKeepAliveSeconds();
    // Without a response deadline, a socket on the old Wi-Fi address can
    // remain "connected" forever. The presence watchdog then never retries.
    // Force a reconnect if the Linux player's next PING receives no PONG;
    // recovery must not depend on InternetConnectionChecker noticing a loss
    // when both the old and new networks have working internet.
    _client.disconnectOnNoResponsePeriod = Platform.isLinux ? 15 : 0;
    _client.logging(on: false);

    _client.autoReconnect = true;
    _client.resubscribeOnAutoReconnect = true;

    _client.onConnected = _onConnected;
    _client.onDisconnected = _onDisconnected;
    _client.onSubscribed = _onSubscribed;
    _client.onAutoReconnect = _onAutoReconnect;
    _client.onAutoReconnected = _onAutoReconnected;
  }

  // ────────────────────────────────
  // Callbacks
  // ────────────────────────────────
  void _onConnected() {
    print('MQTT_LOGS:: Connected callback fired');
    print('MQTT_LOGS:: Connection state: ${_client.connectionStatus?.state}');
    _notifyBackOnline();
  }

  /// Called after every (re)connect. The player announces what it is playing
  /// only when that changes, so after a reconnect it says it once more: the
  /// CMS waits for that line before deciding a screen has lost its content.
  void Function()? onBackOnline;

  void _notifyBackOnline() {
    try {
      onBackOnline?.call();
    } catch (error) {
      print('MQTT_LOGS:: onBackOnline failed: $error');
    }
  }

  void _onDisconnected() {
    print('MQTT_LOGS:: Disconnected callback fired');
    print('MQTT_LOGS:: Connection state: ${_client.connectionStatus?.state}');
    print(
        'MQTT_LOGS:: Disconnection origin: ${_client.connectionStatus?.disconnectionOrigin}');
    print('MQTT_LOGS:: Auto-reconnect enabled: ${_client.autoReconnect}');
  }

  void _onSubscribed(MqttSubscription subscription) {
    print('MQTT_LOGS:: Subscribed to topic: ${subscription.topic.rawTopic}');
  }

  void _onAutoReconnect() {
    print('MQTT_LOGS:: Auto-reconnecting...');
  }

  void _onAutoReconnected() {
    print('MQTT_LOGS:: Auto-reconnected successfully');
    // Republishing presence is the whole point of this callback, and it was
    // missing.
    //
    // The connect message registers a Last Will of {"status":"offline"},
    // RETAINED, on <playerCode>/player_status. When the connection dies --
    // which is what a laptop going to sleep does to it -- the broker
    // publishes that will, and because it is retained it becomes the
    // standing value of the topic. The CMS reads it and shows the screen
    // offline, correctly.
    //
    // Coming back is the part that never happened. resubscribeOnAutoReconnect
    // restores the SUBSCRIPTIONS, but nothing republishes the online status,
    // so the retained "offline" stayed the last word on that topic
    // indefinitely. Only restarting the app fixed it, because a fresh
    // connect runs _publishOnlineStatus -- which is exactly the reported
    // behaviour: sleep the Mac, the CMS says offline, and it stays offline
    // until the player is launched again.
    final code = _playerCode;
    if (code != null && code.isNotEmpty) {
      _publishOnlineStatus(code);
    }
    _notifyBackOnline();
  }

  // ────────────────────────────────
  // Connect - using wss://api.signagex.ai/mqtt
  // ────────────────────────────────
  /// [playerCode] configures MQTT presence tracking, matching the Android
  /// app: a retained Last Will of {"status":"offline"} on
  /// `{playerCode}/player_status`, published automatically by the broker
  /// if this client disconnects ungracefully, plus an explicit retained
  /// {"status":"online"} publish to the same topic once connected. Without
  /// this, the CMS's online/offline indicator never hears from the player
  /// at all — the player_logs/heartbeat messages are a separate mechanism
  /// the CMS's presence tracking doesn't watch.
  Future<void> connect({String? playerCode}) {
    // Registration refreshes are not a request to tear down a healthy socket.
    if (isConnected && (playerCode == null || playerCode == _playerCode)) {
      return Future<void>.value();
    }
    final inFlight = _connectFuture;
    if (inFlight != null) {
      print('MQTT_LOGS:: connect() already in progress, awaiting it instead '
          'of starting a second connection');
      return inFlight;
    }
    final future = _connectInternal(playerCode);
    _connectFuture = future;
    // whenComplete() returns a NEW future that completes with the SAME error
    // as the one it wraps. That derived future was discarded, so every
    // failed connect produced an unhandled async error nobody was listening
    // to -- even though the caller dutifully catches the original future
    // returned below.
    //
    // An unhandled async error reaches PlatformDispatcher.onError, and on
    // the Windows build (where onError returned "not handled") the engine
    // tore the process down over it with STATUS_FAIL_FAST_EXCEPTION every
    // time a connect timed out -- the watchdog then restarted it, which is
    // what the "app keeps reopening" loop actually was. main.dart now
    // reports these as handled, but the orphan should not exist either way:
    // it turns every failed connect into engine-level error traffic for no
    // reason, and any zone that treats an uncaught error as fatal would do
    // the same thing here.
    //
    // catchError only silences the ORPHAN. The real error still propagates
    // to whoever awaits the future returned below.
    unawaited(future.whenComplete(() {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    }).catchError((Object _) {}));
    return future;
  }

  Future<void> _connectInternal(String? playerCode) async {
    if (playerCode != null && playerCode.isNotEmpty) {
      _playerCode = playerCode;
    }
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

      // keepAliveFor: this message replaces the client's default one, and it
      // used to leave the keep-alive at 0. The broker then never dropped a
      // dead connection: a screen could sit "connected" to nothing for hours
      // and its Last Will fired whenever the socket finally failed.
      _session = randomHexId();
      final connectedAt = DateTime.now();
      final connMessage = MqttConnectMessage()
          .withClientIdentifier(Platform.isLinux
              ? await stableClientId()
              : 'flutter_client_${DateTime.now().millisecondsSinceEpoch}')
          .keepAliveFor(mqttKeepAliveSeconds())
          .startClean();

      if (playerCode != null && playerCode.isNotEmpty) {
        final willPayload = Uint8Buffer()
          ..addAll(utf8.encode(jsonEncode(offlineWillPayload(_session, connectedAt))));
        connMessage
            .will()
            .withWillTopic('$playerCode/player_status')
            .withWillQos(MqttQos.atLeastOnce)
            .withWillRetain()
            .withWillPayload(willPayload);
      }

      _client.connectionMessage = connMessage;

      print(
          'MQTT_LOGS:: Connecting via WSS to wss://$mqttBroker:$mqttPort$mqttWebSocketPath');
      print('MQTT_LOGS:: Client ID: ${connMessage.payload.clientIdentifier}');
      print('MQTT_LOGS:: WebSocket enabled: ${_client.useWebSocket}');
      print('MQTT_LOGS:: Secure: ${_client.secure}');

      // Was 60 seconds, which is what made the "stuck on no internet"
      // report so much worse than it needed to be: the first attempt sat
      // for a full minute before reporting
      //   TimeoutException: Connection timeout - broker did not respond
      // while a plain HTTPS request to the same host from the same machine
      // at the same moment returned HTTP 200. So the network was fine and
      // the player still showed a no-internet screen for 60 seconds before
      // it could even begin to recover, and each retry cost another full
      // minute.
      //
      // 20s is well beyond a healthy WSS handshake -- a successful
      // connection completes in under a second -- while letting a failed
      // attempt be retried three times in the span the old value allowed
      // one.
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
          await _updatesSubscription?.cancel();
          _updatesSubscription = _client.updates
              .listen((List<MqttReceivedMessage<MqttMessage?>>? c) {
            _handleReceivedMessage(c);
          });
          if (playerCode != null && playerCode.isNotEmpty) {
            _publishOnlineStatus(playerCode);
          }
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
      try {
        _client.disconnect();
      } catch (_) {}
      rethrow;
    }
  }

  /// Repeats the retained `online` status on the current connection.
  void republishOnlineStatus() {
    final code = _playerCode;
    if (code == null || code.isEmpty || !isConnected) return;
    _publishOnlineStatus(code);
  }

  void _publishOnlineStatus(String playerCode) {
    try {
      final buffer = Uint8Buffer()
        ..addAll(utf8.encode(jsonEncode(onlineStatusPayload(_session, DateTime.now()))));
      _client.publishMessage(
        '$playerCode/player_status',
        MqttQos.atLeastOnce,
        buffer,
        retain: true,
      );
      print('MQTT_LOGS:: Published online status to $playerCode/player_status');
    } catch (e) {
      print('MQTT_LOGS:: Failed to publish online status: $e');
    }
  }

  /// Throws the current client away and builds a brand-new one, so the next
  /// connect() starts from the same state a freshly-launched process would.
  ///
  /// Directly motivated by a captured failure: after the first connect timed
  /// out, retrying against this same _client made no progress, yet killing
  /// the process and relaunching it connected in UNDER A SECOND -- same
  /// machine, same network, seconds apart. The difference between those two
  /// paths is precisely this object: connect() reuses one _client for the
  /// life of the service (_initializeClient runs only in the constructor),
  /// so whatever state a timed-out attempt leaves behind -- a half-open
  /// WebSocket, mqtt5_client's own autoReconnect machinery spinning, a
  /// broker-side session still holding our client id -- is carried into
  /// every subsequent retry forever.
  ///
  /// Retrying the operation was never going to fix a poisoned object. This
  /// makes the retry path reproduce what actually worked.
  Future<void> resetClient() async {
    print('MQTT_LOGS:: resetClient(): discarding MQTT client and rebuilding');
    try {
      await _updatesSubscription?.cancel();
    } catch (_) {}
    _updatesSubscription = null;
    try {
      // Stop it resurrecting the dead socket while we are replacing it.
      _client.autoReconnect = false;
      _client.disconnect();
    } catch (_) {}
    // Drop any in-flight connect bookkeeping; it refers to the old client.
    _connectFuture = null;
    _initializeClient();
  }

  void disconnect() {
    if (_client.connectionStatus?.state == MqttConnectionState.connected) {
      _client.disconnect();
      print('MQTT_LOGS:: Disconnected');
    }
  }

  void subscribe(String topic, {bool reliable = false}) {
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot subscribe - topic is empty');
      return;
    }
    print('MQTT_LOGS:: Subscribing to the topic: $topic');
    _client.subscribe(topic, reliable ? MqttQos.atLeastOnce : MqttQos.atMostOnce);
    // Message handling is wired up once per successful connect() (see
    // _connectInternal) — no listener registration here, so repeated
    // subscribe() calls don't pile up duplicate handlers for the same
    // message.
  }

  void _handleReceivedMessage(
      List<MqttReceivedMessage<MqttMessage?>>? messages) {
    if (messages == null || messages.isEmpty) return;
    if (messages.length > 1) {
      for (final message in messages) { _handleReceivedMessage([message]); }
      return;
    }

    final recMess = messages[0].payload as MqttPublishMessage;

    final payloadBytes = recMess.payload.message;
    if (payloadBytes == null) return;
    final payload = utf8.decode(payloadBytes.toList());

    // Signed remote commands have their own retained/replay-aware dispatcher.
    // Do not feed them into the legacy handler or general diagnostic logging.
    final receivedTopic = messages[0].topic ?? '';
    if (receivedTopic.endsWith('/kiosk')) {
      onKioskMessageReceived?.call(payload);
      return;
    }
    if (receivedTopic.endsWith('/remote/v2/command')) {
      onRemoteMessageReceived?.call(receivedTopic, payload, recMess.header?.retain == true);
      return;
    }

    if (Platform.isLinux) {
      try {
        final action = (jsonDecode(payload) as Map)['action'];
        if (['start_remote_view','stop_remote_view','high_res','low_res','click','scroll','long_press','send_text','press_back','press_home','remote_v2'].contains(action)) return;
      } catch (_) {}
    }

    if (onMessageReceived != null) {
      onMessageReceived!(payload);
    }

    receivedMessageNotifier.value = payload;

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


    } else {
      print('Cannot publish: MQTT client not connected.');
    }
  }

  // [qos] and [retain] default to what every existing caller has always sent.
  // content_synced overrides both: QoS 1, and never retained, because a
  // retained message on <player_code> would replace the CMS's retained
  // playback message and the screen would reconnect to nothing.
  /// Connectivity > data saving mode is on (set from the CMS configuration):
  /// CMS log lines are batched every 15 minutes by [logBatcher], as on
  /// Android and Windows.
  bool Function()? dataSaving;

  late final DataSavingLogBatcher logBatcher = DataSavingLogBatcher(
    send: (topic, message) =>
        _publishNow(topic, message, MqttQos.atMostOnce, false),
    holding: () => dataSaving?.call() == true,
    canSend: () => isConnected,
  );

  void publish(String topic, String message,
      {MqttQos qos = MqttQos.atMostOnce, bool retain = true}) {
    if (topic.isEmpty || topic.trim().isEmpty) {
      print('MQTT_LOGS:: Cannot publish - topic is empty');
      return;
    }
    if (logBatcher.offer(topic, message)) return;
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
    if (_client.connectionStatus?.state == MqttConnectionState.connected) {
      // Convert string to Uint8Buffer
      final Uint8Buffer buffer = Uint8Buffer();
      buffer.addAll(utf8.encode(message));

      _client.publishMessage(
        topic,
        qos,
        buffer,
        retain: retain,
      );

    } else {
      print('MQTT_LOGS:: Cannot publish - client not connected');
    }
  }

  /// For content_synced: QoS 1 and never retained (see [publish]).
  void publishSyncAck(String topic, String message) =>
      publish(topic, message, qos: MqttQos.atLeastOnce, retain: false);

  bool get isConnected =>
      _client.connectionStatus?.state == MqttConnectionState.connected;
}
