import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:provider/provider.dart';
import 'package:win32/win32.dart' as win32;

import '../services/mqtt_client_service.dart';
import '../utils/debug_log.dart' as debug;
import '../utils/zone_canvas.dart' show playbackAreaSize;
import '../services/plugins.dart' show PluginLayer;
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
import '../widgets/kiosk_surface.dart';
import '../widgets/configured_surface.dart';
import '../services/windows_configuration.dart';

class MqttProvider extends StatefulWidget {
  final Widget child;

  const MqttProvider({required this.child, super.key});

  @override
  State<MqttProvider> createState() => _MqttProviderState();
}

class _MqttProviderState extends State<MqttProvider> {
  late FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  // W22: this used to only print the tap position -- it was never actually
  // forwarded to the view model at all, so a configured hotspot could never
  // fire from here (only no_content_view.dart's own separate
  // RawKeyboardListener, on a different screen state, ever called into
  // MqttViewModel). This is the listener actually active during normal
  // playback (CampaignView/PlaylistScreen), so this is the reachability fix
  // that matters.
  //
  // A Listener, not a GestureDetector: a GestureDetector here lost the tap
  // arena to every screen's own tap handler underneath, so whether a tap
  // reached interactivity depended on which screen was showing. A
  // translucent Listener sees every pointer-down regardless, once.
  void _onTap(PointerDownEvent event, MqttViewModel viewModel,
      double screenWidth, double screenHeight) {
    final position = event.localPosition;
    print("Touched at position: $position");
    viewModel.setTapPosition(position.dx, position.dy);
    viewModel.interactivity
        .onTap(position.dx, position.dy, screenWidth, screenHeight);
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
          final interactive = viewModel.interactivity.activeCampaign;
          return RawKeyboardListener(
            focusNode: _focusNode,
            onKey: (event) => _onKey(event, viewModel),
            child: Listener(
              behavior: HitTestBehavior.translucent,
              // Touch positions are in the (possibly rotated) player's own
              // space, so the regions are mapped against that space too,
              // read at the moment of the touch.
              onPointerDown: (event) {
                final screen = playbackAreaSize(MediaQuery.of(context).size);
                _onTap(event, viewModel, screen.width, screen.height);
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Player plugins: hidden 1x1 pages, under everything.
                  const Positioned(
                    left: 0,
                    top: 0,
                    width: 1,
                    height: 1,
                    child: PluginLayer(),
                  ),
                  // A scheduled kiosk campaign covers signage (which keeps
                  // running offstage underneath).
                  // Outside the working schedule the playback screens (and
                  // a kiosk over them) give way to the off-hours screen.
                  ConfiguredScheduleGate(
                    applySchedule: const [
                      MqttState.campaignScreen,
                      MqttState.playlistScreen,
                      MqttState.noContent,
                    ].contains(viewModel.state),
                    child: KioskSurface(
                      state: viewModel.state,
                      child: _getScreenForState(viewModel.state),
                    ),
                  ),
                  // Trigger content, over whichever screen is showing. Over
                  // a kiosk only a Local API play-on-top trigger gets here.
                  if (interactive != null &&
                      (!Platform.isWindows ||
                          WindowsConfiguration.instance.working))
                    Positioned.fill(
                      child: InteractivityContentView(
                        key: ValueKey(
                            'interactivity_${viewModel.interactivity.activeSerial}'),
                        campaign: interactive,
                        serial: viewModel.interactivity.activeSerial,
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _onKey(RawKeyEvent event, MqttViewModel viewModel) {
    if (event is RawKeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _toggleFullscreen();
      }
      print("Key pressed: ${event.logicalKey.debugName}");
      // W22: same debugName format no_content_view.dart's own (separate)
      // key listener already uses when calling getKey() -- matching it
      // rather than a different key-string format keeps this consistent
      // with whatever the CMS's key_press configuration actually expects.
      // Keys typed into a kiosk campaign belong to the kiosk.
      if (viewModel.kioskCovering) return;
      if (event.logicalKey.debugName != null) {
        viewModel.getKey(event.logicalKey.debugName!);
      }
      // The CMS stores what was typed ("a", "s"), so match on the
      // character and the key label as well as the debug name ("Key A").
      viewModel.interactivity.onKey([
        event.character ?? '',
        event.logicalKey.keyLabel,
        event.logicalKey.debugName ?? '',
      ]);
    }
  }

  // Escape toggles between the kiosk borderless-fullscreen window
  // win32_window.cpp launches with and a normal bordered, movable window
  // that stays visible on screen -- not minimized to the taskbar. Pressing
  // Escape again returns to fullscreen. Done Dart-side via win32 FFI
  // (already a dependency here -- see windows_screen_capture.dart) rather
  // than in the native WndProc, since keyboard focus lives on the hosted
  // Flutter child HWND and it's Flutter's own input pipeline, not the
  // native top-level window, that actually delivers key events to this
  // listener regardless of which HWND technically has focus.
  //
  // Current state is read directly from the window's style (WS_CAPTION
  // present == windowed) rather than tracked in a Dart-side bool -- the
  // native side can also flip windowed -> fullscreen on its own (clicking
  // the OS maximize button / double-clicking the title bar, handled in
  // win32_window.cpp's WM_SYSCOMMAND case), so a locally-tracked flag would
  // go stale the moment that happens and Escape would need two presses to
  // actually do anything.
  void _toggleFullscreen() {
    if (!Platform.isWindows) return;
    try {
      final hwnd = win32.GetForegroundWindow();
      if (hwnd == 0) return;
      final style = win32.GetWindowLongPtr(hwnd, win32.GWL_STYLE);
      final isWindowed = (style & win32.WS_CAPTION) != 0;
      if (isWindowed) {
        _enterFullscreen(hwnd);
      } else {
        _exitFullscreen(hwnd);
      }
    } catch (_) {}
  }

  void _exitFullscreen(int hwnd) {
    win32.SetWindowLongPtr(
        hwnd, win32.GWL_STYLE, win32.WS_OVERLAPPEDWINDOW | win32.WS_VISIBLE);
    // Centered, reasonably sized windowed frame -- matches the size
    // main.cpp originally requested before this app became kiosk-fullscreen.
    final screenWidth = win32.GetSystemMetrics(win32.SM_CXSCREEN);
    final screenHeight = win32.GetSystemMetrics(win32.SM_CYSCREEN);
    const width = 1280;
    const height = 720;
    final x = ((screenWidth - width) / 2).round();
    final y = ((screenHeight - height) / 2).round();
    win32.SetWindowPos(hwnd, 0, x, y, width, height,
        win32.SWP_FRAMECHANGED | win32.SWP_NOZORDER);
  }

  void _enterFullscreen(int hwnd) {
    win32.SetWindowLongPtr(
        hwnd, win32.GWL_STYLE, win32.WS_POPUP | win32.WS_VISIBLE);
    final monitor =
        win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST);
    final info = calloc<win32.MONITORINFO>();
    try {
      info.ref.cbSize = sizeOf<win32.MONITORINFO>();
      if (win32.GetMonitorInfo(monitor, info) != 0) {
        final rc = info.ref.rcMonitor;
        win32.SetWindowPos(hwnd, 0, rc.left, rc.top, rc.right - rc.left,
            rc.bottom - rc.top, win32.SWP_FRAMECHANGED | win32.SWP_NOZORDER);
      }
    } finally {
      calloc.free(info);
    }
  }

  // Confirmed real blind spot: CampaignView's own State got disposed with
  // no Flutter framework error logged at all -- the only remaining
  // explanation is that this function returned something OTHER than
  // CampaignView on the very next call, meaning viewModel.state itself
  // changed to something other than campaignScreen right after. print()
  // here was invisible in a release build the whole time, so there was no
  // way to see it happen. This logs every single call, not just changes,
  // so the exact sequence around a disposal is fully visible.
  MqttState? _lastLoggedState;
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
