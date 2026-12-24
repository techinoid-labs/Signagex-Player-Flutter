import '../services/screen_handover.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import '../widgets/linux_configured_surface.dart';
import '../widgets/linux_trigger_surface.dart';
import '../widgets/linux_kiosk_surface.dart';
import '../services/linux_interactivity.dart';
import '../services/linux_setup_hotspot.dart';
import '../services/linux_maintenance_shortcut.dart';
import 'dart:io';
import 'package:flutter/services.dart';

import 'package:provider/provider.dart';

import '../services/mqtt_client_service.dart';
import '../utils/debug_log.dart' as debug;
import '../view_models/mqtt_view_model.dart';
import '../view_models/system_apply_settings_vm.dart';
import '../views/campaign_view.dart';
import '../views/connecting_view.dart';
import '../views/digivision_view.dart';
import '../views/downloading_screen.dart';
import '../views/no_content_view.dart';
import '../views/no_internet_view.dart';
import '../views/play_list_view.dart';
import '../views/player_stopped_view.dart';
import '../views/setup_hotspot_view.dart';
import '../widgets/linux_plugin_host.dart';
import '../widgets/emergency_alert_surface.dart';
import '../services/linux_configuration.dart';

class MqttProvider extends StatefulWidget {
  final Widget child;

  const MqttProvider({required this.child, super.key});

  @override
  State<MqttProvider> createState() => _MqttProviderState();
}

class _MqttProviderState extends State<MqttProvider> {
  late FocusNode _focusNode;
  final _maintenance = LinuxMaintenanceShortcut();

  @override
  void initState() {
    super.initState();
    _maintenance.attach();
    _focusNode = FocusNode();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _maintenance.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onTap(TapUpDetails details) {
    final position = details.localPosition;
    print("Touched at position: $position");
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<MqttViewModel>(
          create: (context) => MqttViewModel(MqttClientService()),
        ),
        ChangeNotifierProvider<DeviceSettingsViewModel>(
          create: (context) => DeviceSettingsViewModel(),
        ),
      ],
      child: Consumer<MqttViewModel>(
        builder: (context, viewModel, child) {
          return Focus(
            focusNode: _focusNode,
            onKeyEvent: (_,event) => Platform.isLinux && event is KeyDownEvent && LinuxInteractivity.instance.key(event.logicalKey.keyLabel,consumeOnly:true) ? KeyEventResult.handled : KeyEventResult.ignored,
            child: GestureDetector(
              onTapUp: _onTap,
              child: _withEmergencyAlerts(LinuxConfiguredSurface(applySchedule: [MqttState.campaignScreen,MqttState.playlistScreen,MqttState.noContent].contains(viewModel.state),child: Platform.isLinux ? LinuxPluginHost(child: LinuxTriggerSurface(child: LinuxKioskSurface(state: viewModel.state, child: ScreenHandoverSurface(child: _linuxScreen(viewModel.state))))) : _getScreenForState(viewModel.state))),
            ),
          );
        },
      ),
    );
  }

  /// Linux: an emergency alert (Emergency alerts plugin) shows over
  /// everything, including the off-hours screen, kiosks and triggers, and
  /// mutes content audio while it shows.
  Widget _withEmergencyAlerts(Widget screen) => Platform.isLinux
      ? EmergencyAlertSurface(
          onShowingChanged: (showing) => unawaited(LinuxConfiguration.instance.setAlertMute(showing)),
          child: screen,
        )
      : screen;

  void _onKey(RawKeyEvent event) {
    if (event is RawKeyDownEvent) {
      if (Platform.isLinux) LinuxInteractivity.instance.key(event.logicalKey.keyLabel);
      print("Key pressed: ${event.logicalKey.debugName}");
    }
  }

  // Which screen is showing is the single most useful thing to know when a
  // player is reported stuck, and print() reaches nobody in a release
  // build. Logged on change only, not on every call -- this runs on every
  // notifyListeners(), and logging each one would bury the log in
  // duplicates for a screen that never changed.
  MqttState? _lastLoggedState;

  /// The setup hotspot screen replaces whatever is showing while it runs (only
  /// ever with no network, so nothing is playing that it could hide).
  Widget _linuxScreen(MqttState state) {
    final hotspot = LinuxSetupHotspot.instance;
    return ListenableBuilder(
      listenable: hotspot,
      builder: (context, _) => hotspot.info != null ? SetupHotspotView(hotspot: hotspot) : _getScreenForState(state),
    );
  }

  Widget _getScreenForState(MqttState state) {
    if (state != _lastLoggedState) {
      debug.debugLog('MqttProvider', 'state -> $state (was $_lastLoggedState)');
      _lastLoggedState = state;
    }
    switch (state) {
      case MqttState.initial:
        return const ConnectingView();
      case MqttState.noContent:
        return const NoContentView();
      case MqttState.connectionScreen:
        return const ConnectingView();
      case MqttState.downloading:
        return const DownloadingView();
      case MqttState.noInternet:
        return const NoInternetView();
      case MqttState.campaignScreen:
        return const CampaignView();
      case MqttState.pairedScreen:
        return const DigivisionView();
      case MqttState.playerStopped:
        return const PlayerStoppedView();
      case MqttState.playlistScreen:
        return const PlaylistScreen();
      case MqttState.failure:
        return const ConnectingView();
      default:
        return const Scaffold(
          body: Center(child: Text('Unknown State')),
        );
    }
  }
}
