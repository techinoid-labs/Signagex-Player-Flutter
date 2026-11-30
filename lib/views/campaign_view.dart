import 'dart:async';
import '../services/linux_configuration.dart';
import '../services/linux_interactivity.dart';
import '../services/linux_playback_gate.dart';
import '../widgets/linux_configured_surface.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

import 'package:flutter_html/flutter_html.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import '../widgets/linux_web_view.dart';
import 'package:video_player/video_player.dart';

import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/utils/log_format.dart';
import 'package:digital_signage/utils/zone_canvas.dart';
import 'package:digital_signage/utils/media_items.dart';
import 'package:digital_signage/utils/ad_frequency.dart';
import '../services/app_sdk.dart' show AppPlayback;

import '../view_models/mqtt_view_model.dart';
import '../utils/transitions.dart';
import '../views/no_content_view.dart';
import '../widgets/center_image_widget.dart';
import '../widgets/text_widget.dart';
import '../services/linux_pop.dart';
import '../services/linux_kiosk_campaign.dart' show KioskCampaignService;
import '../services/data_feed_binding.dart';
import '../widgets/feed_bound.dart';

bool _isNetworkMediaUrl(String url) =>
    url.startsWith('http://') || url.startsWith('https://');

// #region agent log
void _agentDebugLog(
  String location,
  String message,
  Map<String, dynamic> data,
  String hypothesisId, {
  String runId = 'post-fix',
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

String? _normalizeLocalMediaPath(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  if (s.startsWith('file://')) {
    s = Uri.parse(s).toFilePath(windows: Platform.isWindows);
  }
  if (Platform.isWindows && s.contains('/')) {
    if (RegExp(r'^[A-Za-z]:[/\\]').hasMatch(s)) {
      final drive = s.substring(0, 2);
      s = drive + s.substring(2).replaceAll('/', Platform.pathSeparator);
    }
  }
  return s;
}

bool _svgNeedsHtmlRaster(String svg) {
  return svg.contains('<pattern') ||
      svg.contains('xlink:href') ||
      svg.contains('href="data:') ||
      svg.length > 8000;
}

/// SignageX stickers often wrap a PNG inside SVG (`<image xlink:href="data:image/png;base64,...">`).
Uint8List? _extractRasterBytesFromSvg(String svg) {
  final match = RegExp(
    r'''(?:xlink:href|href)\s*=\s*["']?(data:image/(?:png|jpeg|jpg|webp|gif);base64,([A-Za-z0-9+/=\s]+))''',
    caseSensitive: false,
  ).firstMatch(svg);
  if (match == null) return null;
  try {
    final payload = match.group(2)!.replaceAll(RegExp(r'\s+'), '');
    return base64Decode(payload);
  } catch (_) {
    return null;
  }
}

Widget _stickerRasterImage(Uint8List bytes, {Key? key}) {
  return SizedBox.expand(
    key: key,
    child: Image.memory(
      bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => const Center(
        child: Icon(Icons.broken_image_outlined, color: Colors.grey),
      ),
    ),
  );
}

Widget _buildStickerSvgContent(
  String svg, {
  required String transition,
  required VoidCallback onEnd,
  Key? key,
}) {
  final raster = _extractRasterBytesFromSvg(svg);
  if (raster != null) {
    return _stickerRasterImage(raster, key: key);
  }

  if (!_svgNeedsHtmlRaster(svg)) {
    return SizedBox.expand(
      key: key,
      child: SvgWidget(
        svgContent: _normalizeSvgForParser(svg),
        onSvgEnd: onEnd,
        transitionType: transition,
      ),
    );
  }

  // Last resort for complex inline SVG without extractable raster.
  final encoded = Uri.encodeComponent(svg);
  if (encoded.length > 120000) {
    return const Center(
      child: Icon(Icons.broken_image_outlined, color: Colors.grey),
    );
  }

  return SizedBox.expand(
    key: key,
    child: Html(
      data:
          '<div style="width:100%;height:100%;display:flex;align-items:center;'
          'justify-content:center;overflow:hidden;">'
          '<img src="data:image/svg+xml;charset=utf-8,$encoded" '
          'style="max-width:100%;max-height:100%;object-fit:contain;" alt="" />'
          '</div>',
      style: _stickerHtmlStyles,
    ),
  );
}

String _normalizeSvgForParser(String svg) {
  String s = svg.replaceAll('\\"', '"');

  s = s.replaceAllMapped(
      RegExp(r'points=\s*([0-9,\s\.\-]+)'), (m) => 'points="${m[1]!.trim()}"');

  s = s.replaceAllMapped(
      RegExp(r'\bd=\s*([^"\x27\s>][^>]*)'), (m) => 'd="${m[1]!.trim()}"');

  s = s.replaceAllMapped(RegExp(r'viewBox=\s*([^"\x27\s][^>]*)'),
      (m) => 'viewBox="${m[1]!.trim()}"');

  s = s.replaceAllMapped(RegExp('fill=\s*([^"\x27\\s][^>\\s/]*)'),
      (m) => 'fill="${m[1]!.trim()}"');
  s = s.replaceAllMapped(RegExp('stroke=\s*([^"\x27\\s][^>\\s/]*)'),
      (m) => 'stroke="${m[1]!.trim()}"');

  s = s.replaceAllMapped(RegExp(r'stroke-width=\s*([0-9.]+)'),
      (m) => 'stroke-width="${m[1]!.trim()}"');

  s = s.replaceAllMapped(
      RegExp(
          r'([a-zA-Z_][a-zA-Z0-9_.:-]*)=\s*([^"\x27\s][^>]*?)(?=\s+[a-zA-Z_][a-zA-Z0-9_.:-]*=|\s*\/?>)'),
      (m) => '${m[1]}="${m[2]!.trim()}"');

  return s;
}

/// SVG strokes are centered on the path — a shape whose radius/edges touch
/// the canvas boundary (common on server-authored circles/ellipses) has its
/// outer half-stroke clipped by the viewBox, showing as flat facets on an
/// otherwise round curve. Widen the viewBox by half the largest stroke-width
/// found so nothing gets clipped, without touching the shape's own geometry.
String _expandSvgViewBoxForStroke(String svg) {
  try {
    double maxStroke = 0;
    for (final m in RegExp(r'stroke-width\s*=\s*"([0-9.]+)"').allMatches(svg)) {
      final v = double.tryParse(m.group(1) ?? '');
      if (v != null && v > maxStroke) maxStroke = v;
    }
    if (maxStroke <= 0) return svg;
    final pad = maxStroke / 2;

    final rootTagMatch = RegExp(r'<svg\b[^>]*>').firstMatch(svg);
    if (rootTagMatch == null) return svg;
    final rootTag = rootTagMatch.group(0)!;

    double minX = 0, minY = 0, vbW = 0, vbH = 0;
    final viewBoxMatch =
        RegExp(r'viewBox\s*=\s*"([^"]+)"').firstMatch(rootTag);
    if (viewBoxMatch != null) {
      final parts = viewBoxMatch
          .group(1)!
          .trim()
          .split(RegExp(r'[\s,]+'))
          .map((p) => double.tryParse(p))
          .toList();
      if (parts.length == 4 && parts.every((p) => p != null)) {
        minX = parts[0]!;
        minY = parts[1]!;
        vbW = parts[2]!;
        vbH = parts[3]!;
      } else {
        return svg;
      }
    } else {
      final widthMatch = RegExp(r'\bwidth\s*=\s*"([0-9.]+)"').firstMatch(rootTag);
      final heightMatch =
          RegExp(r'\bheight\s*=\s*"([0-9.]+)"').firstMatch(rootTag);
      final w = double.tryParse(widthMatch?.group(1) ?? '');
      final h = double.tryParse(heightMatch?.group(1) ?? '');
      if (w == null || h == null) return svg;
      vbW = w;
      vbH = h;
    }

    final newViewBox =
        '${minX - pad} ${minY - pad} ${vbW + pad * 2} ${vbH + pad * 2}';
    final newRootTag = viewBoxMatch != null
        ? rootTag.replaceFirst(
            RegExp(r'viewBox\s*=\s*"[^"]+"'), 'viewBox="$newViewBox"')
        : rootTag.replaceFirst('<svg', '<svg viewBox="$newViewBox"');

    return svg.replaceFirst(rootTag, newRootTag);
  } catch (_) {
    return svg;
  }
}

String _stripDataUrlImagesFromSvg(String svg) {
  String s = svg;

  s = s.replaceAllMapped(RegExp(r'<image[^>]*\/?>', caseSensitive: false), (m) {
    return (m[0]!.contains('data:image')) ? '' : m[0]!;
  });

  s = s.replaceAllMapped(
      RegExp(r'<image[^>]*>[\s\S]*?<\/image>', caseSensitive: false), (m) {
    return (m[0]!.contains('data:image')) ? '' : m[0]!;
  });
  return s;
}

String _stripUnsupportedSvgBlocks(String svg) {
  String s = svg;
  s = s.replaceAll(
      RegExp(r'<style[^>]*>[\s\S]*?<\/style>', caseSensitive: false), '');
  s = s.replaceAll(
      RegExp(r'<script[^>]*>[\s\S]*?<\/script>', caseSensitive: false), '');
  return s;
}

class CampaignView extends StatefulWidget {
  const CampaignView({super.key});

  @override
  State<CampaignView> createState() => _CampaignViewState();
}

class _CampaignViewState extends State<CampaignView> {
  late FocusNode _focusNode;
  Timer? _restrictionCheckTimer;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
      mqttViewModel.startPlaylistTimerForCampaign();
    });

    _restrictionCheckTimer =
        Timer.periodic(const Duration(seconds: 8), (timer) {
      if (mounted) {
        setState(() {});
      } else {
        timer.cancel();
      }
    });
  }

  @override
  void dispose() {
    _restrictionCheckTimer?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mqttViewModel = Provider.of<MqttViewModel>(context);
    final campaignModel = mqttViewModel.campaignModel;

    final campaigns = campaignModel?.data?.playerCampaigns;
    if (campaigns == null || campaigns.isEmpty) {
      return const NoContentView();
    }

    final campaignIndex =
        mqttViewModel.currentIndexOfCapmaign.clamp(0, campaigns.length - 1);
    final campaign = campaigns[campaignIndex];

    final campaignSchedule = campaign.campaignSchedule;

    const String reset = '\x1B[0m';
    const String red = '\x1B[31m';
    const String green = '\x1B[32m';
    const String yellow = '\x1B[33m';
    const String blue = '\x1B[34m';
    const String cyan = '\x1B[36m';

    if (kDebugMode) print(
        '$cyan═══════════════════════════════════════════════════════════$reset');
    if (kDebugMode) print('$cyan🎬 CAMPAIGN RESTRICTION CHECK$reset');
    if (kDebugMode) print(
        '$cyan═══════════════════════════════════════════════════════════$reset');
    if (kDebugMode) print('$blue📋 Campaign: ${campaign.campaignName ?? "N/A"}$reset');
    if (kDebugMode) print(
        '$blue🧩 Composition layout: ${campaign.isCompositionLayout}, '
        'zones: ${campaign.zones?.length ?? 0}$reset');

    bool campaignCanPlay = false;

    if ((campaignSchedule?.alwaysPlay ?? false) ||
        mqttViewModel.isOnDemandNow(campaign.campaignId)) {
      campaignCanPlay = true;
      if (kDebugMode) print('$green✅ CAMPAIGN: alwaysPlay = true → Campaign can play$reset');
    } else {
      final restrictions = campaignSchedule?.restrictions;
      if (restrictions != null && restrictions.isNotEmpty) {
        if (kDebugMode) print(
            '$yellow🔍 CAMPAIGN: Checking ${restrictions.length} restriction(s)...$reset');
        campaignCanPlay = mqttViewModel.checkRestrictions(restrictions);
        if (campaignCanPlay) {
          if (kDebugMode) print(
              '$green✅ CAMPAIGN: Restrictions PASSED → Campaign can play$reset');
        } else {
          if (kDebugMode) print(
              '$red❌ CAMPAIGN: Restrictions FAILED → Campaign cannot play$reset');
        }
      } else {
        // No restrictions configured means nothing blocks playback, so allow it.
        campaignCanPlay = true;
        if (kDebugMode) print(
            '$green✅ CAMPAIGN: No restrictions configured → Campaign can play$reset');
      }
    }

    if (kDebugMode) print(
        '$cyan═══════════════════════════════════════════════════════════$reset');

    if (campaignCanPlay) {
      return _buildZones(campaign, campaigns, campaignCanPlay);
    } else {
      return Scaffold(
        backgroundColor: Colors.white,
        body: Stack(
          children: [
            Image.asset(
              "assets/images/background.png",
              fit: BoxFit.cover,
              height: MediaQuery.of(context).size.height,
              width: MediaQuery.of(context).size.width,
            ),
            const Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  CustomImageWidget(
                    imagePath: 'assets/images/Browser.png',
                  ),
                  SimpleText(
                    text: "Campaign Not Scheduled",
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                  SimpleText(
                    text: "Campaign is not scheduled to play at this time.",
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }
  }

  Widget _buildZones(
    PlayerCampaign campaign,
    List<Campaign> playerCampaigns,
    bool campaignCanPlay,
  ) {
    final screenSize = MediaQuery.of(context).size;
    final deviceWidth = screenSize.width;
    final deviceHeight = screenSize.height;

    // The layout's own canvas (portrait layouts included), else the older
    // resolution, as on Android and Windows (see ZoneCanvas). With neither,
    // the screen size as before.
    final zoneCanvas = (campaign.canvas == null && campaign.resolution == null)
        ? null
        : ZoneCanvas.resolve(
            canvas: campaign.canvas,
            fallback: campaign.resolution,
            zones: campaign.zones,
          );
    final campaignWidth = zoneCanvas?.width?.toDouble() ?? deviceWidth;
    final campaignHeight = zoneCanvas?.height?.toDouble() ?? deviceHeight;

    final scaleX = deviceWidth / campaignWidth;
    final scaleY = deviceHeight / campaignHeight;

    if (kDebugMode) print("Campaign resolution: ${campaignWidth}x${campaignHeight}");
    if (kDebugMode) print("Device resolution: ${deviceWidth}x${deviceHeight}");
    if (kDebugMode) print("Scale factors: X=$scaleX, Y=$scaleY");

    return Scaffold(
      backgroundColor: Colors.white,
      body: GestureDetector(
        onTapDown: (details) {
          final mqttViewModel =
              Provider.of<MqttViewModel>(context, listen: false);
          mqttViewModel.setTapPosition(
              details.localPosition.dx, details.localPosition.dy);
          print(
              "Tapped at: x=${details.localPosition.dx}, y=${details.localPosition.dy}");
        },
        child: Stack(
          children: (campaign.zones ?? []).map((zone) {
            final scaledX = (zone.x ?? 0) * scaleX;
            final scaledY = (zone.y ?? 0) * scaleY;
            final scaledWidth = (zone.width ?? 0) * scaleX;
            final scaledHeight = (zone.height ?? 0) * scaleY;
            if (kDebugMode) print(
                '[LOG] Zone ${zone.id} raw=(${zone.x}, ${zone.y}, ${zone.width}, ${zone.height}) '
                'scaled=($scaledX, $scaledY, $scaledWidth, $scaledHeight)');

            return Positioned(
              left: scaledX,
              top: scaledY,
              width: scaledWidth,
              height: scaledHeight,
              child: VideoPlaylistWidget(
                key: ValueKey('${campaign.campaignId}_${zone.id ?? 0}'),
                zoneId: (zone.id ?? 0).toString(),
                mediaItems: zone.mediaItems ?? [],
                campaignId: campaign.campaignId,
                playerCampaigns: playerCampaigns,
                campaignCanPlay: campaignCanPlay,
                campaignSchedule: campaign.campaignSchedule,
                coordinateBaseWidth: campaignWidth,
                coordinateBaseHeight: campaignHeight,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}

class VideoPlaylistWidget extends StatefulWidget {
  final String zoneId;
  final List<MediaItem> mediaItems;
  final String? campaignId;
  final List<Campaign> playerCampaigns;
  final bool campaignCanPlay;
  final CampaignSchedule? campaignSchedule;

  final double coordinateBaseWidth;
  final double coordinateBaseHeight;

  const VideoPlaylistWidget({
    super.key,
    required this.zoneId,
    required this.mediaItems,
    this.campaignId,
    this.playerCampaigns = const [],
    required this.campaignCanPlay,
    required this.campaignSchedule,
    required this.coordinateBaseWidth,
    required this.coordinateBaseHeight,
  });

  @override
  _VideoPlaylistWidgetState createState() => _VideoPlaylistWidgetState();
}

class _VideoPlaylistWidgetState extends State<VideoPlaylistWidget> {
  int _currentMediaIndex = 0;

  /// When the current item went on screen, for its proof of play.
  DateTime _popStartedAt = DateTime.now();
  Timer? _timer;
  Timer? _restrictionCheckTimer;
  Timer? _adSlotRecheckTimer;
  double _opacity = 1.0;
  VideoPlayerController? _videoController;
  DateTime? _videoStartTime;
  int? _targetDuration;
  MqttViewModel? _mqttViewModel;

  final Map<String, Widget Function()> _webViewWidgetBuilders = {};
  bool _adProofReported = false;
  bool _adScheduleFailReported = false;
  bool _scheduleAllowsPlayback = false;
  String? _adPlaybackSessionKey;

  @override
  void initState() {
    super.initState();
    _timer = Timer(Duration.zero, () {});
    _startRestrictionCheckTimer();
    _initializeNextMedia();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
  }

  void _startRestrictionCheckTimer() {
    _restrictionCheckTimer?.cancel();
    _restrictionCheckTimer =
        Timer.periodic(const Duration(seconds: 8), (timer) {
      if (_isDisposed || !mounted) {
        timer.cancel();
        return;
      }
      _checkCampaignRestrictions();
      _checkAdSlotSchedule();
    });
  }

  MediaItem _slotMediaForScheduleCheck() {
    if (_currentMediaIndex < 0 ||
        _currentMediaIndex >= widget.mediaItems.length) {
      return MediaItem();
    }
    return widget.mediaItems[_currentMediaIndex];
  }

  bool _isScheduleAllowedForCurrentMedia() {
    if (_isDisposed || !mounted) return false;
    if (!widget.campaignCanPlay) return false;
    final mqttViewModel = _mqttViewModel;
    if (mqttViewModel == null) return false;
    final slotMedia = _slotMediaForScheduleCheck();
    final mediaToCheck = mediaItemIsAdSlot(slotMedia)
        ? slotMedia
        : _resolvedMediaAt(_currentMediaIndex);
    return shouldPlayMediaForSchedule(
      mediaToCheck,
      checkRestrictions: mqttViewModel.checkRestrictions,
    );
  }

  void _checkAdSlotSchedule() {
    if (_isDisposed || !mounted) return;
    if (!widget.mediaItems.any((m) => mediaItemIsAdSlot(m))) return;

    final allowed = _isScheduleAllowedForCurrentMedia();
    if (allowed == _scheduleAllowsPlayback) return;

    _scheduleAllowsPlayback = allowed;
    if (allowed) {
      _adScheduleFailReported = false;
      _initializeNextMedia();
      return;
    }

    _stopMedia();
    final slot = _slotMediaForScheduleCheck();
    if (mediaItemIsAdSlot(slot) && !_adScheduleFailReported) {
      _adScheduleFailReported = true;
      _sendAdProofOfPlay(
        slot,
        status: 'failed',
        errorMessage: 'restrictions_failed',
      );
    }
    _scheduleAdSlotRecheck();
    if (mounted) setState(() {});
  }

  /// When the current item started (a web app's `playbackInfo`).
  DateTime _itemStartedAt = DateTime.now();
  Timer? _appStopTimer;

  AppPlayback _appPlaybackFor(MediaItem media) {
    String? campaignName;
    for (final c in widget.playerCampaigns) {
      if (c.campaignId == widget.campaignId) {
        campaignName = c.campaignName;
        break;
      }
    }
    return AppPlayback(
      campaignId: widget.campaignId,
      campaignName: campaignName,
      durationSeconds: _effectiveMediaDurationSeconds(media),
      startedAt: _itemStartedAt,
    );
  }

  /// A web app's `stopThisItem`: its item ends after [delayMs], as on
  /// Android and Windows. (Stopping the whole campaign is not offered.)
  void _onAppStopRequested(int delayMs, bool stopParent) {
    _appStopTimer?.cancel();
    _appStopTimer = Timer(Duration(milliseconds: delayMs), () {
      if (_isDisposed || !mounted) return;
      _onMediaEnd();
    });
  }

  /// Items skipped one after another without anything playing. Once every
  /// item of the zone was skipped, the zone waits before looking again.
  int _skipsInARow = 0;

  /// Moves past the current item without showing it (its rules, an ad's
  /// flight window, no creative yet). It used to re-check the same item every
  /// 8 s and never move on, so a playlist A, B (ruled out), C played A and
  /// then stayed blank: C never played. Now the next item starts at once, as
  /// on Android and Windows; only when every item was skipped in a row does
  /// the zone wait (blank) before looking again.
  void _skipCurrentItem() {
    _timer?.cancel();
    _adSlotRecheckTimer?.cancel();
    _skipsInARow++;
    if (widget.mediaItems.length <= 1 || _skipsInARow >= widget.mediaItems.length) {
      _skipsInARow = 0;
      _scheduleAdSlotRecheck();
      return;
    }
    // Not in the same frame: the next item may be skipped too.
    _adSlotRecheckTimer = Timer(Duration.zero, () {
      if (_isDisposed || !mounted || widget.mediaItems.isEmpty) return;
      _currentMediaIndex = (_currentMediaIndex + 1) % widget.mediaItems.length;
      _initializeNextMedia();
    });
  }

  void _scheduleAdSlotRecheck() {
    _adSlotRecheckTimer?.cancel();
    _adSlotRecheckTimer = Timer(const Duration(seconds: 8), () {
      if (_isDisposed || !mounted) return;
      _initializeNextMedia();
    });
  }

  void _checkCampaignRestrictions() {
    if (_isDisposed || !mounted) return;
    if (widget.campaignSchedule == null) return;

    final mqttViewModel = _mqttViewModel;
    if (mqttViewModel == null) return;
    const String reset = '\x1B[0m';
    const String red = '\x1B[31m';
    const String yellow = '\x1B[33m';
    const String cyan = '\x1B[36m';

    bool canPlay = false;

    if (widget.campaignSchedule?.alwaysPlay ?? false) {
      canPlay = true;
    } else {
      final restrictions = widget.campaignSchedule?.restrictions;
      if (restrictions != null && restrictions.isNotEmpty) {
        canPlay = mqttViewModel.checkRestrictions(restrictions);
      } else {
        // No restrictions configured means nothing blocks playback, so allow it.
        canPlay = true;
      }
    }

    if (!canPlay && widget.campaignCanPlay) {
      print(
          '$red🛑 PERIODIC CHECK: Campaign restrictions FAILED → Stopping media$reset');
      print(
          '$yellow⏸️  Media was playing but campaign restrictions no longer allow it$reset');
      _stopMedia();
    } else if (canPlay && !widget.campaignCanPlay) {
      print(
          '$cyan✅ PERIODIC CHECK: Campaign restrictions now PASS → Can resume media$reset');
    }
  }

  void _stopMedia() {
    _timer?.cancel();
    _videoController?.pause();
    _videoController?.removeListener(_checkVideoPlaybackDuration);
    setState(() {
      _opacity = 0.0;
    });
  }

  @override
  void didUpdateWidget(covariant VideoPlaylistWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.campaignId != widget.campaignId ||
        !sameMediaItems(oldWidget.mediaItems, widget.mediaItems) ||
        oldWidget.zoneId != widget.zoneId ||
        oldWidget.campaignCanPlay != widget.campaignCanPlay) {
      if (!widget.campaignCanPlay && oldWidget.campaignCanPlay) {}
      _resetState();
      return;
    }
    final oldUrl = _mediaUrlAt(_currentMediaIndex, oldWidget.mediaItems);
    final newUrl = _mediaUrlAt(_currentMediaIndex, widget.mediaItems);
    if (oldUrl != newUrl && newUrl.isNotEmpty) {
      print('[AdPoP] Ad creative URL became available, restarting slot session');
      _adProofReported = false;
      _adPlaybackSessionKey = null;
      _initializeNextMedia();
    }
  }

  String _mediaUrlAt(int index, List<MediaItem> items) {
    if (index < 0 || index >= items.length) return '';
    return items[index].adCreativeUrl;
  }

  void _resetState() {
    _currentMediaIndex = 0;
    _skipsInARow = 0;
    _adSlotRecheckTimer?.cancel();
    _timer?.cancel();
    _adPlaybackSessionKey = null;
    _adProofReported = false;
    _webViewWidgetBuilders.clear();
    _videoController?.removeListener(_checkVideoPlaybackDuration);
    LinuxPlaybackGate.instance.remove(_videoController);
    _videoController?.dispose();
    _videoController = null;
    _videoStartTime = null;
    _targetDuration = null;
    setState(() {
      _opacity = 1.0;
    });
    _initializeNextMedia();
  }

  bool _isNestedCampaign(MediaItem media) {
    final type = (media.mediaType ?? '').toLowerCase();
    final hasZones = media.zones != null && media.zones!.isNotEmpty;
    return hasZones || type == 'campaign' || type == 'composition';
  }

  String _mediaWidgetCacheKey(String kind, MediaItem media, String mediaUrl) {
    return '${widget.campaignId ?? ''}_${widget.zoneId}_${kind}_'
        '${media.id ?? ''}_${_currentMediaIndex}_${mediaUrl.hashCode}';
  }

  MediaItem _resolvedMediaAt(int index) {
    if (index < 0 || index >= widget.mediaItems.length) {
      return widget.mediaItems.isNotEmpty
          ? widget.mediaItems.first
          : MediaItem();
    }
    return resolveCompositionMediaItem(
      widget.mediaItems[index],
      widget.playerCampaigns,
    );
  }

  Widget _buildNestedZones(MediaItem media) {
    final zones = media.zones ?? const <CampaignZone>[];
    if (zones.isEmpty) {
      final linked = findLinkedCompositionCampaign(media, widget.playerCampaigns);
      print(
          '[Composition] Zone ${widget.zoneId}: no layers on media "${media.id}"; '
          'linked campaign=${linked?.campaignId ?? "none"}, '
          'playerCampaigns=${widget.playerCampaigns.length}');
      return Center(
        child: Text(
          'Composition "${media.id ?? ''}"\nNo layers (publish composition campaign in playerCampaigns)',
          textAlign: TextAlign.center,
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final linked =
            findLinkedCompositionCampaign(media, widget.playerCampaigns);
        double maxX = 0;
        double maxY = 0;
        for (final zone in zones) {
          final zoneRight = (zone.x ?? 0) + (zone.width ?? 0);
          final zoneBottom = (zone.y ?? 0) + (zone.height ?? 0);
          if (zoneRight > maxX) maxX = zoneRight.toDouble();
          if (zoneBottom > maxY) maxY = zoneBottom.toDouble();
        }

        // The nested campaign's own canvas when the backend sends it (so a
        // portrait layout, or one whose zones stop short of its edges, keeps
        // its shape), else the linked composition's size, else the furthest
        // zone edge as before (see ZoneCanvas).
        final nestedCanvas = ZoneCanvas.resolve(
          canvas: media.canvas,
          fallback: linked?.resolution,
          zones: zones,
        );
        final resW = nestedCanvas?.width?.toDouble();
        final resH = nestedCanvas?.height?.toDouble();
        final nestedCoordinateBaseWidth = (resW != null && resW > 0)
            ? resW
            : (maxX > 0 ? maxX : constraints.maxWidth);
        final nestedCoordinateBaseHeight = (resH != null && resH > 0)
            ? resH
            : (maxY > 0 ? maxY : constraints.maxHeight);

        final scaleX = constraints.maxWidth / nestedCoordinateBaseWidth;
        final scaleY = constraints.maxHeight / nestedCoordinateBaseHeight;

        if (kDebugMode) print("═══════════════════════════════════════════════════════════");
        print("Nested zones in zone ${widget.zoneId}:");
        print(
            "  Parent zone size: ${constraints.maxWidth}x${constraints.maxHeight}");
        print(
            "  Nested coordinate base: ${nestedCoordinateBaseWidth}x$nestedCoordinateBaseHeight");
        if (kDebugMode) print("  Scale factors: X=$scaleX, Y=$scaleY");
        print("  Number of nested zones: ${zones.length}");

        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: zones.map((z) {
              final left = (z.x ?? 0) * scaleX;
              final top = (z.y ?? 0) * scaleY;
              final width = (z.width ?? 0) * scaleX;
              final height = (z.height ?? 0) * scaleY;
              final zoneMedia = (z.mediaItems ?? const <MediaItem>[])
                  .map(
                    (m) => resolveCompositionMediaItem(
                      m,
                      widget.playerCampaigns,
                    ),
                  )
                  .toList();

              print(
                  "  Zone ${z.id}: design=(${z.x}, ${z.y}) size=(${z.width}x${z.height}) -> screen=(${left.toStringAsFixed(1)}, ${top.toStringAsFixed(1)}) size=(${width.toStringAsFixed(1)}x${height.toStringAsFixed(1)})");

              return Positioned(
                left: left,
                top: top,
                width: width,
                height: height,
                child: VideoPlaylistWidget(
                  key: ValueKey(
                      '${widget.campaignId ?? ''}_${widget.zoneId}.${z.id ?? 0}'),
                  zoneId: '${widget.zoneId}.${z.id ?? 0}',
                  mediaItems: zoneMedia,
                  campaignId: widget.campaignId,
                  playerCampaigns: widget.playerCampaigns,
                  campaignCanPlay: widget.campaignCanPlay,
                  campaignSchedule: widget.campaignSchedule,
                  coordinateBaseWidth: nestedCoordinateBaseWidth,
                  coordinateBaseHeight: nestedCoordinateBaseHeight,
                ),
              );
            }).toList(),
          ),
        );
      },
    );
  }

  void _initializeNextMedia() {
    if (widget.mediaItems.isEmpty) {
      print("Zone ${widget.zoneId}: No media items available.");
      return;
    }

    // Ensure _currentMediaIndex is within bounds
    if (_currentMediaIndex < 0 ||
        _currentMediaIndex >= widget.mediaItems.length) {
      print(
          "Zone ${widget.zoneId}: Media index $_currentMediaIndex is out of bounds (0-${widget.mediaItems.length - 1}), resetting to 0");
      _currentMediaIndex = 0;
    }

    const String reset = '\x1B[0m';
    const String red = '\x1B[31m';
    const String green = '\x1B[32m';
    const String yellow = '\x1B[33m';
    const String blue = '\x1B[34m';
    const String magenta = '\x1B[35m';
    const String cyan = '\x1B[36m';

    MediaItem currentMedia = _resolvedMediaAt(_currentMediaIndex);
    final adSessionKey = currentMedia.isAd
        ? '${currentMedia.id}|${currentMedia.adCreativeUrl}'
        : '';
    if (adSessionKey.isEmpty || adSessionKey != _adPlaybackSessionKey) {
      _adProofReported = false;
    }

    if (currentMedia.isAd) {
      print(
          '$cyan📢 AD: ${currentMedia.adCreativeName} (${currentMedia.adCreativeMediaType})$reset');
    }

    if (kDebugMode) print(
        '$magenta═══════════════════════════════════════════════════════════$reset');
    if (kDebugMode) print('$magenta🎥 MEDIA RESTRICTION CHECK$reset');
    if (kDebugMode) print(
        '$magenta═══════════════════════════════════════════════════════════$reset');
    if (kDebugMode) print('$blue📍 Zone: ${widget.zoneId}$reset');
    print('$blue🎬 Media ID: ${currentMedia.id ?? "N/A"}$reset');
    print(
        '$blue📁 Media URL: ${formatForLog(currentMedia.mediaUrl ?? "N/A")}$reset');
    print(
        '$cyan📊 Campaign can play: ${widget.campaignCanPlay ? "YES ✅" : "NO ❌"}$reset');

    if (!widget.campaignCanPlay) {
      print(
          '$red❌ MEDIA: Campaign restrictions FAILED → Media cannot play$reset');
      print('$red⏭️  MEDIA: Skipping media (campaign not allowed)$reset');
      if (kDebugMode) print(
          '$magenta═══════════════════════════════════════════════════════════$reset');
      _sendAdProofOfPlay(
        currentMedia,
        status: 'failed',
        errorMessage: 'campaign_not_allowed',
      );
      // _onMediaEnd() here retried same-frame with nothing to throttle it --
      // a zone whose campaign stays not-allowed (e.g. outside its own
      // schedule) would spin at the frame rate forever. Reuse the same
      // delayed-recheck timer already used for the ad-slot schedule case
      // below.
      _scheduleAdSlotRecheck();
      if (mounted) setState(() {});
      return;
    }

    // The ad's hourly cap (ad_slot.schedule.rules plays_per_hour), spread
    // over the hour, as on Android and Windows. A capped-out ad is not a
    // play: nothing is reported, and the zone moves on.
    if (currentMedia.isAd) {
      final blocked = AdPlayCounter.instance.blockReasonFor(
          currentMedia.settings?.slotTimelineId,
          currentMedia.adScheduleRules,
          DateTime.now());
      if (blocked != null) {
        print('$yellow⏭️  AD: ${currentMedia.settings?.slotTimelineId} not played now ($blocked)$reset');
        _stopMedia();
        _skipCurrentItem();
        if (mounted) setState(() {});
        return;
      }
    }

    final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
    final scheduleMedia = mediaItemIsAdSlot(_slotMediaForScheduleCheck())
        ? _slotMediaForScheduleCheck()
        : currentMedia;
    final shouldPlay = shouldPlayMediaForSchedule(
      scheduleMedia,
      checkRestrictions: mqttViewModel.checkRestrictions,
    );

    if (mediaItemIsAdSlot(scheduleMedia)) {
      final scheduleEval = evaluateAdSlotSchedule(scheduleMedia);
      print(
          '$blue📅 AD flight: ${describeAdSlotFlightSchedule(scheduleMedia)}$reset');
      if (shouldPlay) {
        print('$green✅ MEDIA: Ad slot is within flight schedule$reset');
      } else {
        print('$red❌ MEDIA: Ad slot blocked (${scheduleEval.reason})$reset');
      }
    } else if (currentMedia.schedule == null ||
        (currentMedia.schedule?.alwaysPlay ?? false)) {
      print('$green✅ MEDIA: alwaysPlay = true → Media can play$reset');
    } else {
      final restrictions = currentMedia.schedule?.restrictions;
      if (restrictions != null && restrictions.isNotEmpty) {
        print(
            '$yellow🔍 MEDIA: Checking ${restrictions.length} restriction(s)...$reset');
        if (shouldPlay) {
          print('$green✅ MEDIA: Restrictions PASSED → Media can play$reset');
        } else {
          print('$red❌ MEDIA: Restrictions FAILED → Media cannot play$reset');
        }
      } else {
        // No restrictions configured means nothing blocks playback, so allow it
        // (mirrors the "missing schedule = play" fallback above).
        print(
            '$green✅ MEDIA: No restrictions configured → Media can play$reset');
      }
    }

    if (kDebugMode) print(
        '$magenta═══════════════════════════════════════════════════════════$reset');

    if (shouldPlay) {
      _scheduleAllowsPlayback = true;
      _adScheduleFailReported = false;
      _skipsInARow = 0;
      _itemStartedAt = DateTime.now();
      _appStopTimer?.cancel();
      if (currentMedia.isAd) {
        final slot = currentMedia.settings?.slotTimelineId;
        if (slot != null && slot.isNotEmpty) {
          AdPlayCounter.instance.recordStart(slot, DateTime.now());
        }
      }
      final effectiveDuration = _effectiveMediaDurationSeconds(currentMedia);
      print(
          '$green▶️  MEDIA: Loading and playing media (duration: $effectiveDuration seconds)$reset');
      if (!currentMedia.isAd) {
        _startMediaLoop(effectiveDuration.toString(), currentMedia);
      }

      if (_isNestedCampaign(currentMedia)) {
        setState(() {});
        return;
      }
      _loadMedia(currentMedia);
    } else {
      _scheduleAllowsPlayback = false;
      _stopMedia();
      print('$red⏭️  MEDIA: Skipping media (restrictions did not pass)$reset');
      if (mediaItemIsAdSlot(scheduleMedia)) {
        if (!_adScheduleFailReported) {
          _adScheduleFailReported = true;
          _sendAdProofOfPlay(
            scheduleMedia,
            status: 'failed',
            errorMessage: 'restrictions_failed',
          );
        }
        _skipCurrentItem();
      } else {
        _sendAdProofOfPlay(
          currentMedia,
          status: 'failed',
          errorMessage: 'restrictions_failed',
        );
        // On to the next item; waits only when every item is ruled out.
        _skipCurrentItem();
      }
      if (mounted) setState(() {});
    }
  }

  int _parseZoneId() {
    final parts = widget.zoneId.split('.');
    return int.tryParse(parts.last) ?? int.tryParse(widget.zoneId) ?? 0;
  }

  Future<void> _sendAdProofOfPlay(
    MediaItem adMedia, {
    required String status,
    int? completionPercent,
    String? errorMessage,
  }) async {
    if (!adMedia.isAd) return;

    if (status == 'completed') {
      if (_adProofReported) return;
      _adProofReported = true;
    }

    final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
    final settings = adMedia.settings;
    final zoneId = _parseZoneId();

    final request = adMedia.toProofOfPlayRequest(
      playerCode: mqttViewModel.playerCode,
      campaignId: widget.campaignId ?? '',
      zoneId: zoneId,
      status: status,
      completionPercent: completionPercent,
      errorMessage: errorMessage,
    );

    print(
        '[AdPoP] Scheduling proof-of-play (status=$status) → zone=$zoneId, '
        'ad_campaign_id=${settings?.adCampaignId ?? "(missing)"}');
    await mqttViewModel.reportAdProofOfPlay(request);
  }

  void _ensureAdSlotProofOfPlaySession(MediaItem adMedia) {
    if (!adMedia.isAd) return;

    final creativeUrl = adMedia.adCreativeUrl;
    if (creativeUrl.isEmpty) {
      print('[AdPoP] Waiting for creative URL (${adMedia.id})');
      return;
    }

    final slotId = adMedia.id ?? '';
    final sessionKey = '$slotId|$creativeUrl';
    final sameSession = _adPlaybackSessionKey == sessionKey;
    if (sameSession && (_timer?.isActive ?? false)) return;

    if (!sameSession) {
      _adProofReported = false;
    }
    _adPlaybackSessionKey = sessionKey;

    var durationSeconds = adMedia.settings?.duration ?? 0;
    if (durationSeconds <= 0) {
      durationSeconds = 15;
      print('[AdPoP] Ad slot duration missing, defaulting to ${durationSeconds}s');
    }

    print(
        '[AdPoP] Ad slot session started: id=${adMedia.id}, '
        'zone=${widget.zoneId}, duration=${durationSeconds}s '
        '(proof-of-play on completion only)');
    _startMediaLoop(durationSeconds.toString(), adMedia);
  }

  int _effectiveMediaDurationSeconds(MediaItem media) {
    final duration = media.settings?.duration ?? 0;
    return duration > 0 ? duration : 15;
  }

  void _startMediaLoop(String duration, MediaItem sourceMedia) {
    print("Starting media loop for duration: $duration");
    int durationSeconds = int.tryParse(duration) ?? 15;
    if (durationSeconds <= 0) {
      durationSeconds = 15;
    }

    _timer?.cancel();

    _timer = Timer(Duration(seconds: durationSeconds), () {
      print(
          "[LOG] Media duration timer expired after $durationSeconds seconds");
      if (sourceMedia.isAd) {
        _sendAdProofOfPlay(
          sourceMedia,
          status: 'completed',
          completionPercent: 100,
        );
      }
      _onMediaEnd();
    });
  }

  void _loadMedia(MediaItem nextMedia) {
    final mediaType = (nextMedia.mediaType ?? '').toLowerCase();
    final mediaUrl = nextMedia.mediaUrl ?? '';

    print(
        '[LOG] Loading media - Type: $mediaType, URL: ${formatForLog(mediaUrl)}');

    if (mediaType == 'composition') {
      if (_isNestedCampaign(nextMedia)) {
        print(
            '[LOG] Composition with ${nextMedia.zones?.length ?? 0} layer(s) – '
            'rendering nested layout');
        setState(() {});
        return;
      }
      print(
          '[LOG] Composition has no nested zones/layers in campaign data '
          '(${nextMedia.id})');
      setState(() {});
      return;
    }

    if (mediaItemIsAdSlot(nextMedia)) {
      final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
      if (!shouldPlayMediaForSchedule(
        nextMedia,
        checkRestrictions: mqttViewModel.checkRestrictions,
      )) {
        print('[LOG] Ad slot blocked by flight schedule (${nextMedia.id})');
        _scheduleAllowsPlayback = false;
        _stopMedia();
        _skipCurrentItem();
        if (mounted) setState(() {});
        return;
      }
      final creative = nextMedia.playbackMedia;
      final creativeUrl = creative.mediaUrl ?? '';
      print(
          "[LOG] Resolved ad/ad_slot creative for playback: "
          '${nextMedia.mediaType} → ${creative.mediaType} (${creative.id})');
      if (creativeUrl.isEmpty) {
        print("[LOG] Ad slot has no creative URL yet (${nextMedia.id})");
        // _onMediaEnd() here was a same-frame self-triggering loop: for a
        // zone where this ad slot is the only item (or every item
        // currently fails the same check), advancing wraps straight back
        // to this same empty slot, hits this branch again, and calls
        // _onMediaEnd() again -- nothing throttles it. Reuse the recheck
        // timer this file already uses for the analogous
        // "blocked by schedule" case instead of retrying same-frame.
        _skipCurrentItem();
        if (mounted) setState(() {});
        return;
      }
      _ensureAdSlotProofOfPlaySession(nextMedia);
      _loadMedia(creative);
      return;
    }

    if (mediaType == 'web_app_instance') {
      print(
          "[LOG] Current media is web_app_instance, loading remote web app in WebView");
      setState(() {});
      return;
    }

    if (mediaType == 'text/html') {
      print("[LOG] Current media is text/html, loading HTML file in WebView");
      setState(() {});
      return;
    }

    if (mediaType == 'text') {
      print("[LOG] Current media is text, using HTML from settings");
      setState(() {});
      return;
    }

    if (mediaType == 'shape') {
      print(
          '[LOG] Current media is shape, svgLen=${(nextMedia.mediaUrl ?? '').length}');
      setState(() {});
      return;
    }

    if (mediaType == 'sticker' || MediaItem.looksLikeSticker(nextMedia)) {
      print(
          '[LOG] Current media is sticker - remoteSrc: ${formatForLog(nextMedia.settings?.remoteSrc)}, '
          'mediaUrl: ${formatForLog(mediaUrl)}');
      setState(() {});
      return;
    }

    // Handle image types (image/jpeg, image/png, image, etc.)
    if (mediaType.startsWith('image')) {
      print("[LOG] Current media is image type: $mediaType");
      setState(() {});
      return;
    }

    if (mediaType.startsWith('video')) {
      print("[LOG] Current media is video type: $mediaType");
      _initializeNextVideo(nextMedia);
      return;
    }

    if (mediaType == 'content') {
      final kind = nextMedia.settings?.kind ?? '';
      print("[LOG] Current media is content, kind: $kind");

      if (mediaItemIsWebAppIframe(nextMedia)) {
        final iframeUrl = mediaItemWebAppIframeUrl(nextMedia);
        print('[LOG] Content is web-app iframe → $iframeUrl');
        setState(() {});
        return;
      }

      if (kind.toLowerCase().contains('video') || isVideoFile(mediaUrl)) {
        _initializeNextVideo(nextMedia);
        return;
      } else if (kind.toLowerCase().contains('image') ||
          isImageFile(mediaUrl)) {
        print("[LOG] Content is image");
        setState(() {});
        return;
      } else {
        print("[LOG] Content type not recognized, treating as image");
        setState(() {});
        return;
      }
    }

    if (mediaUrl.isEmpty) {
      print("[LOG] Media URL is empty, checking if text type");
      if (mediaType == 'text') {
        setState(() {});
        return;
      }
      final slotMedia = widget.mediaItems[_currentMediaIndex];
      if (slotMedia.isAd) {
        _sendAdProofOfPlay(
          slotMedia,
          status: 'failed',
          errorMessage: 'no_creative_url',
        );
      }
      print("[LOG] Media URL is empty and not text, skipping");
      _onMediaEnd();
      return;
    }

    if (isVideoFile(mediaUrl)) {
      _initializeNextVideo(nextMedia);
    } else if (isWebFile(mediaUrl)) {
      if (_currentMediaIndex > 0 &&
          (widget.mediaItems[_currentMediaIndex - 1].mediaUrl ?? '') ==
              mediaUrl) {
        print("[LOG] Skipping recreation of the same WebView");
        return;
      }

      setState(() {});
    } else if (isSvgContent(mediaUrl)) {
      print("[LOG] Current media is SVG: ${nextMedia.mediaUrl}");

      setState(() {});
    } else {
      print("[LOG] Current media is an image: ${nextMedia.mediaUrl}");

      setState(() {});
    }
  }

  bool isImageFile(String path) {
    final imageExtensions = ['.jpg', '.jpeg', '.png', '.gif', '.bmp', '.webp'];
    return imageExtensions.any((ext) => path.toLowerCase().endsWith(ext));
  }

  void _initializeNextVideo(MediaItem nextMedia) {
    if (Platform.isLinux) {
      // Visible VideoPlayerWidget owns decoding and playback gating.
      // The playlist timer controls duration; avoid a second invisible decoder.
      setState(() {});
      return;
    }
    final mediaUrl = nextMedia.mediaUrl ?? '';
    if (mediaUrl.isEmpty) {
      print("[LOG] Video URL is empty, skipping");
      _onMediaEnd();
      return;
    }
    print("[LOG] Initializing video: $mediaUrl");

    final volume = (nextMedia.settings?.volume ?? 100) / 100.0;
    print(
        "[LOG] Setting video volume to: $volume (${nextMedia.settings?.volume}%)");

    final isNetwork = _isNetworkMediaUrl(mediaUrl);
    final localPath =
        isNetwork ? null : (_normalizeLocalMediaPath(mediaUrl) ?? mediaUrl);

    // #region agent log
    _agentDebugLog(
      'campaign_view.dart:_initializeNextVideo',
      'creating video controller',
      {
        'isNetwork': isNetwork,
        'mediaUrlSample': mediaUrl.length > 100
            ? '${mediaUrl.substring(0, 100)}...'
            : mediaUrl,
        'localPathSample': localPath != null && localPath.length > 100
            ? '${localPath.substring(0, 100)}...'
            : localPath,
      },
      'A',
    );
    // #endregion

    LinuxPlaybackGate.instance.remove(_videoController);
    _videoController?.dispose();
    final VideoPlayerController controller = isNetwork
        ? VideoPlayerController.network(mediaUrl)
        : VideoPlayerController.file(File(localPath!));

    LinuxPlaybackGate.instance.register(controller, triggered: widget.campaignId?.startsWith('trigger:') ?? false);
    _videoController = controller
      ..initialize().then((_) {
        if (_isDisposed || !mounted) return;
        if (_videoController!.value.isInitialized) {
          int targetDuration = nextMedia.settings?.duration ??
              _videoController!.value.duration.inSeconds;
          int videoLength = _videoController!.value.duration.inSeconds;

          _targetDuration = targetDuration;
          _videoStartTime = DateTime.now();

          print("Target play duration: $targetDuration seconds");
          print("Video length: $videoLength seconds");

          // #region agent log
          _agentDebugLog(
            'campaign_view.dart:_initializeNextVideo',
            'video init success',
            {
              'isNetwork': isNetwork,
              'durationSec': videoLength,
            },
            'A',
          );
          // #endregion

          setState(() {
            _videoController!.setVolume(volume.clamp(0.0, 1.0));
            _videoController!.play();

            if (targetDuration > 0 &&
                videoLength > 0 &&
                videoLength < targetDuration) {
              _videoController!.setLooping(true);
              print(
                  "[LOG] Video ($videoLength sec) is shorter than target duration ($targetDuration sec), will loop");
            } else {
              _videoController!.setLooping(false);
            }
          });

          if (targetDuration > 0) {
            _videoController!.addListener(_checkVideoPlaybackDuration);
          } else {
            _videoController!.addListener(() {
              if (_videoController!.value.position >=
                      _videoController!.value.duration &&
                  _videoController!.value.position.inMilliseconds > 0) {
                print("[LOG] Video ended naturally, transitioning");
                _videoController!.removeListener(() {});
                _onMediaEnd();
              }
            });
          }
        }
      }).catchError((error) {
        // #region agent log
        _agentDebugLog(
          'campaign_view.dart:_initializeNextVideo',
          'video init failed',
          {
            'isNetwork': isNetwork,
            'error': error.toString(),
          },
          'A',
        );
        // #endregion
        print("[LOG] Error initializing video: $error");
        print("[LOG] Video URL: ${nextMedia.mediaUrl}");
        if (!_isDisposed && mounted) {
          setState(() {});
        }
      });
  }

  void _checkVideoPlaybackDuration() {
    if (_videoController == null ||
        _videoStartTime == null ||
        _targetDuration == null) {
      return;
    }

    if (_timer?.isActive ?? false) {
      final elapsed = DateTime.now().difference(_videoStartTime!).inSeconds;

      if (elapsed >= _targetDuration! &&
          _videoController!.value.position >=
              _videoController!.value.duration) {
        print("[LOG] Video ended naturally before timer, transitioning early");
        _videoController!.removeListener(_checkVideoPlaybackDuration);
        _timer?.cancel();
        _videoController!.pause();
        _onMediaEnd();
      }
    }
  }

  bool _isDisposed = false;

  /// A composition element bound to a data feed shows the live value;
  /// anything else is built with its saved [fallback].
  Widget _feedBound(MediaItem media, String fallback, Widget Function(String) builder) {
    final binding = FeedBinding.fromJson(media.dataFeed);
    if (binding == null) return builder(fallback);
    return FeedBound(
      binding: binding,
      elementId: media.id ?? '',
      fallback: fallback,
      builder: builder,
    );
  }

  /// Proof of play (Reports) for the item that just finished. Only library
  /// content (item_id) counts, as on Android.
  void _reportPlay() {
    if (!Platform.isLinux) return;
    final started = _popStartedAt;
    _popStartedAt = DateTime.now();
    if (widget.mediaItems.isEmpty) return;
    final id = _resolvedMediaAt(_currentMediaIndex).itemId;
    if (id == null || id.isEmpty) return;
    final campaignId = widget.campaignId;
    // Signage under a kiosk campaign is not seen by anyone: not a play.
    if (KioskCampaignService.instance.showing && !(campaignId?.startsWith('trigger:') ?? false)) return;
    var reason = 'scheduled';
    if (campaignId?.startsWith('trigger:') ?? false) {
      reason = 'interactivity';
    } else if (Provider.of<MqttViewModel>(context, listen: false).isOnDemandNow(campaignId)) {
      reason = 'on_demand';
    }
    unawaited(LinuxPop.instance.record(PopPlay(
      contentId: id,
      playedAt: started,
      seconds: DateTime.now().difference(started).inSeconds,
      reason: reason,
      campaignId: campaignId,
      zoneId: int.tryParse(widget.zoneId),
    )));
  }

  void _onMediaEnd() {
    if (Platform.isLinux && !(widget.campaignId?.startsWith('trigger:') ?? false)) LinuxInteractivity.instance.boundary();
    _reportPlay();
    _timer?.cancel();

    if (_videoController != null) {
      _videoController!.removeListener(_checkVideoPlaybackDuration);
    }

    if (!_isDisposed && mounted) {
      _videoController?.pause();
      LinuxPlaybackGate.instance.remove(_videoController);
    _videoController?.dispose();
      _videoController = null;
      _videoStartTime = null;
      _targetDuration = null;

      final currentIndex = _currentMediaIndex;
      final totalMedia = widget.mediaItems.length;
      print("[LOG] Media ended at index $currentIndex of $totalMedia");

      setState(() {
        _opacity = 0.0;
      });

      Future.delayed(const Duration(milliseconds: 500), () {
        if (!mounted || _isDisposed) return;

        if (widget.mediaItems.isEmpty) {
          print("[LOG] No media items available, cannot transition");
          return;
        }

        setState(() {
          if (_currentMediaIndex < widget.mediaItems.length - 1) {
            _currentMediaIndex++;
          } else {
            _currentMediaIndex = 0;
          }
          print(
              "[LOG] Transitioning to media index $_currentMediaIndex of ${widget.mediaItems.length}");

          if (_currentMediaIndex < widget.mediaItems.length) {
            print(
                "[LOG] Next media ID: ${widget.mediaItems[_currentMediaIndex].id ?? 'N/A'}");
            print(
                "[LOG] Next media URL: ${widget.mediaItems[_currentMediaIndex].mediaUrl ?? 'N/A'}");
          }

          _opacity = 1.0;
          _initializeNextMedia();
        });
      });
    }
  }

  bool isWebFile(String path) {
    final webExtensions = ['.html'];
    return webExtensions.any((ext) => path.endsWith(ext));
  }

  bool isSvgContent(String content) {
    final trimmed = content.trim();
    return trimmed.startsWith('<svg') ||
        (trimmed.contains('<svg') && trimmed.contains('</svg>'));
  }

  String _decodeSvgContent(String content) {
    try {
      print("[LOG] _decodeSvgContent - Input length: ${content.length}");
      print(
          "[LOG] _decodeSvgContent - Input preview: ${content.substring(0, content.length > 200 ? 200 : content.length)}...");

      String cleaned = _normalizeSvgForParser(content);

      print(
          "[LOG] _decodeSvgContent - After unescape, length: ${cleaned.length}");
      print(
          "[LOG] _decodeSvgContent - After unescape preview: ${cleaned.substring(0, cleaned.length > 200 ? 200 : cleaned.length)}...");

      if (cleaned.contains('points="') || cleaned.contains('fill="')) {
        print("[LOG] _decodeSvgContent - Quotes preserved correctly");
      } else {
        print(
            "[LOG] _decodeSvgContent - No quotes found in attributes (may be using single quotes or no quotes)");
      }

      if (cleaned.contains('%')) {
        final decoded = Uri.decodeComponent(cleaned);

        if (decoded != cleaned && isSvgContent(decoded)) {
          print("[LOG] SVG decoded from URL encoding");
          return _expandSvgViewBoxForStroke(decoded);
        }
      }

      print("[LOG] SVG content ready, length: ${cleaned.length}");
      return _expandSvgViewBoxForStroke(cleaned);
    } catch (e) {
      print("[ERROR] SVG decode error: $e");
      return content;
    }
  }

  @override
  void dispose() {
    // #region agent log
    _agentDebugLog(
      'campaign_view.dart:dispose',
      'VideoPlaylistWidget disposing',
      {'cancelledRestrictionTimer': _restrictionCheckTimer != null},
      'B',
    );
    // #endregion
    _isDisposed = true;
    _timer?.cancel();
    _restrictionCheckTimer?.cancel();
    _adSlotRecheckTimer?.cancel();
    _videoController?.removeListener(_checkVideoPlaybackDuration);
    LinuxPlaybackGate.instance.remove(_videoController);
    _videoController?.dispose();
    _videoController = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.mediaItems.isEmpty) {
      return ConfiguredEmptyState(child: Center(child: Text("Zone ${widget.zoneId}: No media items.")));
    }

    if (_currentMediaIndex < 0 ||
        _currentMediaIndex >= widget.mediaItems.length) {
      _currentMediaIndex = 0;
    }

    MediaItem currentMedia = _resolvedMediaAt(_currentMediaIndex);
    final playbackMedia =
        currentMedia.isAd ? currentMedia.playbackMedia : currentMedia;
    final mediaType = (playbackMedia.mediaType ?? '').toLowerCase();

    final isWebViewWidget = mediaType == 'text' ||
        mediaType == 'text/html' ||
        mediaType == 'sticker' ||
        mediaType == 'shape' ||
        mediaType == 'web_app_instance' ||
        (mediaType == 'content' && mediaItemIsWebAppIframe(playbackMedia));

    final mediaWidget = _buildMediaWidget(playbackMedia, sourceMedia: currentMedia);

    if (isWebViewWidget) {
      return AnimatedOpacity(
        opacity: _opacity,
        duration: const Duration(milliseconds: 500),
        child: mediaWidget,
      );
    }

    return AnimatedOpacity(
      opacity: _opacity,
      duration: const Duration(milliseconds: 500),
      child: AnimatedSwitcher(
        key: ValueKey(currentMedia.id),
        duration: const Duration(milliseconds: 500),
        transitionBuilder: (child, animation) {
          print(
              "this is transition${currentMedia.settings?.transition ?? 'none'}");

            // Normalised first: the CMS emits no-transition / fade /
            // slide (campaign) and fade-in / fade-out / slide / none
            // (playlist), sometimes capitalised -- none of which match
            // the case labels below, so every transition fell through to
            // the default and nothing animated, whichever was selected.
            switch (normalizeTransitionName(
                currentMedia.settings?.transition ?? 'none')) {
            case "fadeIn":
              return FadeTransition(opacity: animation, child: child);
            case "slideOverLeftToRight":
              return SlideTransition(
                position: animation.drive(
                  Tween(
                    begin: const Offset(-1, 0),
                    end: Offset.zero,
                  ).chain(CurveTween(curve: Curves.easeInOut)),
                ),
                child: child,
              );
            case "slideOverRightToLeft":
              return SlideTransition(
                position: animation.drive(
                  Tween(
                    begin: const Offset(1, 0),
                    end: Offset.zero,
                  ).chain(CurveTween(curve: Curves.easeInOut)),
                ),
                child: child,
              );
            case "slideOverTopToBottom":
              return SlideTransition(
                position: animation.drive(
                  Tween(
                    begin: const Offset(0, -1), // From top
                    end: Offset.zero,
                  ).chain(CurveTween(curve: Curves.easeInOut)),
                ),
                child: child,
              );
            case "slideOverBottomToTop":
              return SlideTransition(
                position: animation.drive(
                  Tween(
                    begin: const Offset(0, 1), // From bottom
                    end: Offset.zero,
                  ).chain(CurveTween(curve: Curves.easeInOut)),
                ),
                child: child,
              );
            case "slideInOutLeftToRight":
              return Stack(
                children: [
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: const Offset(-1, 0),
                        end: Offset.zero,
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: Offset.zero,
                        end: const Offset(1, 0),
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                ],
              );
            case "slideInOutRightToLeft":
              return Stack(
                children: [
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: const Offset(1, 0),
                        end: Offset.zero,
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: Offset.zero,
                        end: const Offset(-1, 0),
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                ],
              );
            case "slideInOutTopToBottom":
              return Stack(
                children: [
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: const Offset(0, -1),
                        end: Offset.zero,
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: Offset.zero,
                        end: const Offset(0, 1),
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                ],
              );
            case "slideInOutBottomToTop":
              return Stack(
                children: [
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: const Offset(0, 1),
                        end: Offset.zero,
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                  SlideTransition(
                    position: animation.drive(
                      Tween(
                        begin: Offset.zero,
                        end: const Offset(0, -1),
                      ).chain(CurveTween(curve: Curves.easeInOut)),
                    ),
                    child: child,
                  ),
                ],
              );
            default:
              return child;
          }
        },
        child: mediaWidget,
      ),
    );
  }

  bool isVideoFile(String path) {
    final videoExtensions = ['.mp4', '.avi', '.mov', '.mkv'];
    return videoExtensions.any((ext) => path.toLowerCase().endsWith(ext));
  }

  Widget _buildStickerWidget(MediaItem media) {
    final remoteSrc = media.settings?.remoteSrc?.trim() ?? '';
    final stickerHtml = media.settings?.html?.trim() ?? '';
    final mediaUrl = media.mediaUrl ?? '';
    final effectiveStickerUrl = remoteSrc.isNotEmpty ? remoteSrc : mediaUrl;
    if (kDebugMode) print(
        '[LOG] _buildMediaWidget - Sticker zone=${widget.zoneId} '
        'remoteSrc=${formatForLog(remoteSrc)} '
        'mediaUrl=${formatForLog(mediaUrl)} '
        'hasHtml=${stickerHtml.isNotEmpty}');

    final transition = media.settings?.transition ?? 'none';

    if (stickerHtml.isNotEmpty) {
      return SizedBox.expand(
        child: StickerHtmlWidget(
          key: ValueKey('${widget.zoneId}_sticker_html_${media.id}'),
          svgUrl: '',
          htmlContent: stickerHtml,
          onSvgEnd: _onMediaEnd,
          transitionType: transition,
        ),
      );
    }

    if (isSvgContent(effectiveStickerUrl)) {
      return _buildStickerSvgContent(
        _decodeSvgContent(effectiveStickerUrl),
        transition: transition,
        onEnd: _onMediaEnd,
        key: ValueKey('${widget.zoneId}_sticker_inline_${media.id}'),
      );
    }

    final localPath = _normalizeLocalMediaPath(effectiveStickerUrl);
    if (localPath != null) {
      final file = File(localPath);
      final exists = file.existsSync();
      if (exists) {
        if (localPath.toLowerCase().endsWith('.svg')) {
          try {
            final svg = file.readAsStringSync();
            return _buildStickerSvgContent(
              svg,
              transition: transition,
              onEnd: _onMediaEnd,
              key: ValueKey('${widget.zoneId}_sticker_file_${media.id}'),
            );
          } catch (_) {}
        }
        if (isImageFile(localPath)) {
          return ImageWidget(
            key: ValueKey('${widget.zoneId}_sticker_img_${media.id}'),
            filePath: localPath,
            onImageEnd: _onMediaEnd,
            transitionType: transition,
          );
        }
      }
    }

    return SizedBox.expand(
      child: StickerHtmlWidget(
        key: ValueKey('${widget.zoneId}_sticker_remote_${media.id}'),
        svgUrl: effectiveStickerUrl,
        htmlContent: null,
        onSvgEnd: _onMediaEnd,
        transitionType: transition,
      ),
    );
  }

  Widget _buildMediaWidget(MediaItem media, {MediaItem? sourceMedia}) {
    final mediaType = (media.mediaType ?? '').toLowerCase();
    final mediaUrl = media.mediaUrl ?? '';
    final adSource = sourceMedia ?? media;

    if (kDebugMode) print(
        '[LOG] _buildMediaWidget - Media ID: ${adSource.id}, '
        "Type: '$mediaType', URL: ${formatForLog(mediaUrl)}");
    if (isAdMediaType(adSource.mediaType)) {
      if (kDebugMode) print(
          '[LOG] _buildMediaWidget - Ad slot '
          '(ad_campaign_id=${adSource.settings?.adCampaignId ?? "missing"})');
    }
    if (kDebugMode) print(
        '[LOG] _buildMediaWidget - Settings HTML: '
        '${formatForLog(media.settings?.html, maxLen: 60)}');

    if (_isNestedCampaign(media)) {
      final source = sourceMedia ?? media;
      var nestedMedia = resolveCompositionMediaItem(
        source,
        widget.playerCampaigns,
      );
      if ((nestedMedia.zones == null || nestedMedia.zones!.isEmpty)) {
        final linked = findLinkedCompositionCampaign(
          source,
          widget.playerCampaigns,
        );
        if (linked?.zones != null && linked!.zones!.isNotEmpty) {
          nestedMedia = MediaItem(
            id: source.id,
            settings: source.settings,
            schedule: source.schedule,
            mediaType: source.mediaType,
            mediaUrl: source.mediaUrl,
            zones: linked.zones,
          );
        }
      }
      final zoneCount = nestedMedia.zones?.length ?? 0;
      if (kDebugMode) print(
          "[LOG] _buildMediaWidget - Building nested layout "
          '(${nestedMedia.mediaType}, $zoneCount zone(s))');
      if (zoneCount == 0) {
        return Center(
          child: Text(
            'Composition "${source.id ?? ''}" has no layers',
            textAlign: TextAlign.center,
          ),
        );
      }
      return _buildNestedZones(nestedMedia);
    }

    if (mediaType == 'text/html') {
      if (kDebugMode) print("[LOG] _buildMediaWidget - Building WBViewWidget for text/html");
      final cacheKey = _mediaWidgetCacheKey('html', media, mediaUrl);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: ValueKey(cacheKey),
                  media: mediaUrl,
                  onMediaEnd: _onMediaEnd,
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'web_app_instance') {
      final webAppUrl = mediaItemWebAppInstanceUrl(media);
      if (kDebugMode) print(
          "[LOG] _buildMediaWidget - Building WBViewWidget for web_app_instance: "
          '${formatForLog(webAppUrl)}');
      if (webAppUrl.isEmpty) {
        return const Center(child: Text('Web app URL missing'));
      }
      final cacheKey = _mediaWidgetCacheKey('webapp', media, webAppUrl);
      final cacheHit = _webViewWidgetBuilders.containsKey(cacheKey);
      // #region agent log
      _agentDebugLog(
        'campaign_view.dart:_buildMediaWidget',
        cacheHit ? 'webapp cache hit' : 'webapp cache miss',
        {
          'cacheKey': cacheKey,
          'campaignId': widget.campaignId ?? '',
          'mediaIndex': _currentMediaIndex,
          'mediaUrlSample': webAppUrl.length > 80
              ? '${webAppUrl.substring(0, 80)}...'
              : webAppUrl,
        },
        'E',
      );
      // #endregion
      if (!cacheHit) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: ValueKey(cacheKey),
                  media: webAppUrl,
                  onMediaEnd: _onMediaEnd,
                  appPlayback: () => _appPlaybackFor(media),
                  onStopRequested: _onAppStopRequested,
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'text') {
      if (kDebugMode) print("[LOG] _buildMediaWidget - Building TextWidget");
      final cacheKey = _mediaWidgetCacheKey('text', media, mediaUrl);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: _feedBound(media, media.settings?.text ?? '', (text) => TextWidget(
                  key: ValueKey(cacheKey),
                  html: FeedBinding.fromJson(media.dataFeed) != null ? '' : media.settings?.html ?? '',
                  text: text,
                  onTextEnd: _onMediaEnd,
                  transitionType: media.settings?.transition ?? 'none',
                  fontSize: media.settings?.fontSize,
                  fontFamily: media.settings?.fontFamily,
                  fill: media.settings?.fill,
                  strokeWidth: media.settings?.strokeWidth,
                  shadowBlur: media.settings?.shadowBlur,
                )),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'shape') {
      var svgContent = mediaUrl.isNotEmpty ? _decodeSvgContent(mediaUrl) : '';
      if (!isSvgContent(svgContent)) {
        final built = MediaItem.svgFromShapeProperties({
          if (media.settings?.fill != null) 'fill': media.settings!.fill,
          if (media.settings?.strokeWidth != null)
            'strokeWidth': media.settings!.strokeWidth,
          if (media.settings?.kind != null) 'shapeType': media.settings!.kind,
        });
        if (built != null) svgContent = built;
      }
      if (kDebugMode) print(
          '[LOG] _buildMediaWidget - Shape zone=${widget.zoneId} svgLen=${svgContent.length}');
      final cacheKey = '${widget.zoneId}_shape_${media.id ?? ''}';
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: SvgWidget(
                  key: ValueKey(cacheKey),
                  svgContent: svgContent,
                  onSvgEnd: _onMediaEnd,
                  transitionType: media.settings?.transition ?? 'none',
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'sticker') {
      return _buildStickerWidget(media);
    }

    if (mediaType.startsWith('image')) {
      if (kDebugMode) print(
          "[LOG] _buildMediaWidget - Building ImageWidget for image type: $mediaType");
      // A feed-bound image takes its source from the feed (as on Android).
      return _feedBound(media, mediaUrl, (src) => ImageWidget(
        key: ValueKey('${media.id ?? ''}_$src'),
        filePath: src,
        onImageEnd: () {
          _onMediaEnd();
        },
        transitionType: media.settings?.transition ?? 'none',
      ));
    }

    if (mediaType.startsWith('video')) {
      if (kDebugMode) print(
          "[LOG] _buildMediaWidget - Building VideoPlayerWidget for video type: $mediaType");
      return VideoPlayerWidget(
        key: ValueKey('${media.id ?? ''}_${_currentMediaIndex}'),
        filePath: mediaUrl,
        triggered: widget.campaignId?.startsWith('trigger:') ?? false,
        onVideoEnd: () {
          if (!(_timer?.isActive ?? false)) {
            _onMediaEnd();
          }
        },
        transitionType: media.settings?.transition ?? 'none',
        volume: (media.settings?.volume ?? 100) / 100.0,
      );
    }

    if (mediaType == 'content' && mediaItemIsWebAppIframe(media)) {
      final iframeUrl = mediaItemWebAppIframeUrl(media);
      if (kDebugMode) print(
          '[LOG] _buildMediaWidget - Building WBViewWidget for web-app iframe: '
          '$iframeUrl');
      final cacheKey = _mediaWidgetCacheKey('iframe', media, iframeUrl);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: ValueKey(cacheKey),
                  media: iframeUrl,
                  onMediaEnd: _onMediaEnd,
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'content') {
      final kind = (media.settings?.kind ?? '').toLowerCase();
      if (kind.contains('video') || isVideoFile(mediaUrl)) {
        return VideoPlayerWidget(
          key: ValueKey('${media.id ?? ''}_${_currentMediaIndex}'),
          filePath: mediaUrl,
          onVideoEnd: () {
            if (!(_timer?.isActive ?? false)) {
              _onMediaEnd();
            }
          },
          transitionType: media.settings?.transition ?? 'none',
          volume: (media.settings?.volume ?? 100) / 100.0,
        );
      } else {
        // Treat as image
        return ImageWidget(
          key: ValueKey(media.id ?? ''),
          filePath: mediaUrl,
          onImageEnd: _onMediaEnd,
          transitionType: media.settings?.transition ?? 'none',
        );
      }
    }

    if (isVideoFile(mediaUrl)) {
      return VideoPlayerWidget(
        key: ValueKey('${media.id ?? ''}_${_currentMediaIndex}'),
        filePath: mediaUrl,
        triggered: widget.campaignId?.startsWith('trigger:') ?? false,
        onVideoEnd: () {
          if (!(_timer?.isActive ?? false)) {
            _onMediaEnd();
          }
        },
        transitionType: media.settings?.transition ?? 'none',
        volume: (media.settings?.volume ?? 100) / 100.0,
      );
    } else if (isWebFile(mediaUrl)) {
      return WBViewWidget(
        key: ValueKey(media.id ?? ''),
        media: mediaUrl,
        onMediaEnd: _onMediaEnd,
      );
    } else if (isSvgContent(mediaUrl)) {
      return SvgWidget(
        key: ValueKey(media.id ?? ''),
        svgContent: _decodeSvgContent(mediaUrl),
        onSvgEnd: _onMediaEnd,
        transitionType: media.settings?.transition ?? 'none',
      );
    } else {
      return ImageWidget(
        key: ValueKey(media.id ?? ''),
        filePath: mediaUrl,
        onImageEnd: _onMediaEnd,
        transitionType: media.settings?.transition ?? 'none',
      );
    }
  }
}

class VideoPlayerWidget extends StatefulWidget {
  final String filePath;
  final VoidCallback onVideoEnd;
  final String transitionType;
  final double volume;
  final bool triggered;

  const VideoPlayerWidget({
    super.key,
    required this.filePath,
    required this.onVideoEnd,
    required this.transitionType,
    this.volume = 1.0,
    this.triggered = false,
  });

  @override
  _VideoPlayerWidgetState createState() => _VideoPlayerWidgetState();
}

class _VideoPlayerWidgetState extends State<VideoPlayerWidget>
    with SingleTickerProviderStateMixin {
  VideoPlayerController? _controller;
  bool _isLoading = true;
  bool _isVideoEnded = false;
  int _initAttempts = 0;
  int _generation = 0;
  static const int _maxInitAttempts = 5;

  @override
  void initState() {
    super.initState();
    _initializeVideo();
  }

  bool get _isNetworkUrl =>
      widget.filePath.startsWith('http://') ||
      widget.filePath.startsWith('https://');

  void _initializeVideo() async {
    final generation = ++_generation;
    print("[LOG] VideoPlayerWidget: Initializing video: ${widget.filePath}");

    if (!_isNetworkUrl) {
      final file = File(widget.filePath);
      final exists = await file.exists();
      if (!mounted || generation != _generation) return;
      if (!exists) {
        _initAttempts++;
        print(
            "[LOG] VideoPlayerWidget: File does not exist (attempt $_initAttempts/$_maxInitAttempts): ${widget.filePath}");
        if (_initAttempts <= _maxInitAttempts) {
          await Future.delayed(const Duration(seconds: 1));
          if (!mounted || generation != _generation) return;
          _initializeVideo();
          return;
        } else {
          print(
              "[LOG] VideoPlayerWidget: Giving up after $_maxInitAttempts attempts – video will show as not initialized.");
          setState(() {
            _isLoading = false;
          });
          return;
        }
      }
    }

    print(
        "[LOG] VideoPlayerWidget: ${_isNetworkUrl ? "Network URL" : "File exists"}, creating controller...");

    // Dispose any previous controller before re-initializing
    if (_controller != null) {
      try {
        LinuxPlaybackGate.instance.remove(_controller);
        _controller!.dispose();
      } catch (_) {}
      _controller = null;
    }

    final VideoPlayerController controller = _isNetworkUrl
        ? VideoPlayerController.network(widget.filePath)
        : VideoPlayerController.file(File(widget.filePath));
    LinuxPlaybackGate.instance.register(controller, triggered: widget.triggered);
    _controller = controller
      ..initialize().then(
        (_) {
          if (!mounted || !identical(_controller, controller)) return;

          print("[LOG] VideoPlayerWidget: Video initialized successfully");
          print(
              "[LOG] VideoPlayerWidget: Duration: ${_controller!.value.duration}");
          print("[LOG] VideoPlayerWidget: Size: ${_controller!.value.size}");
          print(
              "[LOG] VideoPlayerWidget: IsInitialized: ${_controller!.value.isInitialized}");

          if (!_controller!.value.isInitialized ||
              _controller!.value.hasError) {
            _initAttempts++;
            print(
                "[LOG] VideoPlayerWidget: ERROR after initialize() (attempt $_initAttempts/$_maxInitAttempts) "
                "- hasError=${_controller!.value.hasError}, desc=${_controller!.value.errorDescription}");
            if (_initAttempts <= _maxInitAttempts) {
              Future.delayed(const Duration(seconds: 1), () {
                if (!mounted || !identical(_controller, controller)) return;
                _initializeVideo();
              });
              return;
            } else {
              setState(() {
                _isLoading = false;
              });
              return;
            }
          }

          setState(
            () {
              _isLoading = false;
              _controller!.setVolume(widget.volume.clamp(0.0, 1.0));
              // Keep videos playing continuously (repeat forever).
              _controller!.setLooping(true);
              _controller!.play();
              print("[LOG] VideoPlayerWidget: Video play() called");
            },
          );

          Future.delayed(const Duration(milliseconds: 500), () {
            if (mounted && identical(_controller, controller)) {
              print(
                  "[LOG] VideoPlayerWidget: After 500ms - IsPlaying: ${_controller!.value.isPlaying}, "
                  "HasError: ${_controller!.value.hasError}, "
                  "Position: ${_controller!.value.position}");
              if (_controller!.value.hasError) {
                print(
                    "[LOG] VideoPlayerWidget: ERROR after play() - ${_controller!.value.errorDescription}");
              }
              if (!_controller!.value.isPlaying &&
                  _controller!.value.isInitialized) {
                print(
                    "[LOG] VideoPlayerWidget: WARNING - Video not playing after play() call, trying again...");
                _controller!.play();
              }
            }
          });

          _controller!.addListener(
            () {
              if (!mounted || !identical(_controller, controller)) return;

              if (!_controller!.value.isLooping &&
                  _controller!.value.position >= _controller!.value.duration &&
                  !_isVideoEnded) {
                _isVideoEnded = true;
                widget.onVideoEnd();
              }

              // No per-position prints: repeated listener ticks used to dump
              // the same second many times and compete with video rendering.
            },
          );
        },
      ).catchError(
        (error, stackTrace) async {
          if (!mounted || !identical(_controller, controller)) return;
          _initAttempts++;
          print(
              "[LOG] VideoPlayerWidget: ERROR initializing video (attempt $_initAttempts/$_maxInitAttempts): $error");
          print("[LOG] VideoPlayerWidget: Stack trace: $stackTrace");
          print("[LOG] VideoPlayerWidget: File path: ${widget.filePath}");

          if (_initAttempts <= _maxInitAttempts) {
            await Future.delayed(const Duration(seconds: 1));
            if (!mounted || !identical(_controller, controller)) return;
            _initializeVideo();
          } else {
            setState(
              () {
                _isLoading = false;
              },
            );
          }
        },
      );
  }

  void _checkVideoEnd() {
    if (_controller != null &&
        _controller!.value.isInitialized &&
        !_controller!.value.isPlaying &&
        _controller!.value.position >= _controller!.value.duration &&
        !_isVideoEnded) {
      setState(() {
        _isVideoEnded = true;
      });
      widget.onVideoEnd();
    }
  }

  @override
  void didUpdateWidget(covariant VideoPlayerWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      if (_controller != null) {
        _controller!.removeListener(_checkVideoEnd);
        LinuxPlaybackGate.instance.remove(_controller);
        _controller!.dispose();
        _controller = null;
      }
      _initializeVideo();
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget videoWidget;

    if (_isLoading) {
      print("[LOG] VideoPlayerWidget: Building - Still loading...");
      videoWidget = const Center(child: CircularProgressIndicator());
    } else if (_controller == null || !_controller!.value.isInitialized) {
      print("[LOG] VideoPlayerWidget: Building - Controller not initialized!");
      videoWidget = Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error, size: 48, color: Colors.red),
            const SizedBox(height: 16),
            const Text("Video not initialized", style: TextStyle(fontSize: 16)),
            Text("File: ${widget.filePath}",
                style: const TextStyle(fontSize: 12)),
            if (_controller != null && _controller!.value.hasError)
              Text("Error: ${_controller!.value.errorDescription}",
                  style: const TextStyle(fontSize: 12, color: Colors.red)),
          ],
        ),
      );
    } else {
      print("[LOG] VideoPlayerWidget: Building - Displaying video player");
      print(
          "[LOG] VideoPlayerWidget: IsPlaying: ${_controller!.value.isPlaying}");
      print(
          "[LOG] VideoPlayerWidget: HasError: ${_controller!.value.hasError}");
      if (_controller!.value.hasError) {
        print(
            "[LOG] VideoPlayerWidget: ERROR - ${_controller!.value.errorDescription}");
      }

      videoWidget = SizedBox.expand(
        child: VideoPlayer(_controller!),
      );
    }

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 500),
      child: videoWidget,
    );
  }

  @override
  void dispose() {
    _generation++;
    if (_controller != null) {
      _controller!.removeListener(_checkVideoEnd);
      LinuxPlaybackGate.instance.remove(_controller);
        _controller!.dispose();
    }
    super.dispose();
  }
}

/// Campaign imagery, drawn to fill its zone exactly.
///
/// BoxFit.fill, not .cover. Cover keeps the image's proportions and crops
/// whatever overflows, which cut the edges off nested-campaign content: a
/// zone whose shape differed from the image silently lost the top and
/// bottom, or the sides. Filling trades that for distortion when the shapes
/// differ -- the deliberate choice, since losing part of a published design
/// outright is worse than showing all of it stretched.
class ImageWidget extends StatelessWidget {
  final String filePath;
  final VoidCallback onImageEnd;

  final String transitionType;

  const ImageWidget({
    super.key,
    required this.filePath,
    required this.onImageEnd,
    required this.transitionType,
  });

  bool get _isNetworkUrl =>
      filePath.startsWith('http://') || filePath.startsWith('https://');

  bool get _isDataUri => filePath.startsWith('data:image');

  /// Sniffs the file header before handing it to the native image decoder.
  /// A truncated/corrupted download (esp. WebP) can crash the whole process
  /// with a native segfault instead of a catchable Dart exception, so this
  /// must run before Image.file ever touches the bytes.
  bool _looksLikeValidImageFile(File file) {
    try {
      final length = file.lengthSync();
      if (length < 12) return false;
      final raf = file.openSync();
      final header = raf.readSync(16);
      raf.closeSync();
      if (header.length < 12) return false;

      // WEBP: 'RIFF' + little-endian chunk size + 'WEBP'. The chunk size must
      // equal file length - 8; a mismatch means the download was truncated.
      if (header[0] == 0x52 &&
          header[1] == 0x49 &&
          header[2] == 0x46 &&
          header[3] == 0x46 &&
          header[8] == 0x57 &&
          header[9] == 0x45 &&
          header[10] == 0x42 &&
          header[11] == 0x50) {
        final riffSize =
            header[4] | (header[5] << 8) | (header[6] << 16) | (header[7] << 24);
        if (riffSize + 8 != length) {
          print('[ERROR] ImageWidget - WEBP RIFF size mismatch '
              '(declared=${riffSize + 8}, actual=$length) for ${file.path}');
          return false;
        }
        return true;
      }

      // PNG signature
      if (header[0] == 0x89 &&
          header[1] == 0x50 &&
          header[2] == 0x4E &&
          header[3] == 0x47 &&
          header[4] == 0x0D &&
          header[5] == 0x0A &&
          header[6] == 0x1A &&
          header[7] == 0x0A) {
        return true;
      }

      // JPEG signature
      if (header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF) {
        return true;
      }

      // GIF signature
      if (header[0] == 0x47 &&
          header[1] == 0x49 &&
          header[2] == 0x46 &&
          header[3] == 0x38) {
        return true;
      }

      // BMP signature
      if (header[0] == 0x42 && header[1] == 0x4D) {
        return true;
      }

      // Unrecognized extension/signature — let Flutter's own errorBuilder
      // handle it rather than risk false positives on formats we don't check.
      return true;
    } catch (e) {
      print('[ERROR] ImageWidget - failed to validate file header: $e');
      return false;
    }
  }

  Uint8List? _decodeBase64Image(String source) {
    try {
      var payload = source.trim();
      if (payload.startsWith('data:image')) {
        final comma = payload.indexOf(',');
        if (comma < 0) return null;
        payload = payload.substring(comma + 1);
      }
      return base64Decode(payload.replaceAll(RegExp(r'\s+'), ''));
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final normalized = MediaItem.normalizeImageMediaUrl(
      filePath,
      kind: filePath.contains('jpeg') ? 'image/jpeg' : 'image/png',
    );
    final bytes = (_isDataUri || MediaItem.isRawBase64ImagePayload(normalized))
        ? _decodeBase64Image(normalized ?? filePath)
        : null;

    final Widget imageChild;
    if (bytes != null) {
      imageChild = Image.memory(
        bytes,
        fit: BoxFit.fill,
        errorBuilder: (_, __, ___) => const Center(
          child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
        ),
      );
    } else if (_isNetworkUrl) {
      imageChild = Image.network(
        filePath,
        fit: BoxFit.fill,
        height: MediaQuery.sizeOf(context).height,
        width: MediaQuery.sizeOf(context).width,
        errorBuilder: (_, __, ___) => const Center(
          child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
        ),
      );
    } else {
      final file = File(filePath);
      final exists = file.existsSync();
      final length = exists ? file.lengthSync() : -1;
      print(
          '[LOG] ImageWidget - local file exists=$exists length=$length path=$filePath');
      final isValid = exists && _looksLikeValidImageFile(file);
      if (exists && !isValid) {
        print('[ERROR] ImageWidget - file failed integrity check, skipping '
            'decode to avoid native crash: $filePath');
        WidgetsBinding.instance.addPostFrameCallback((_) => onImageEnd());
        imageChild = const Center(
          child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
        );
      } else {
        imageChild = Image.file(
          file,
          fit: BoxFit.fill,
          height: MediaQuery.sizeOf(context).height,
          width: MediaQuery.sizeOf(context).width,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (frame == null) {
              print('[LOG] ImageWidget - no frame decoded yet for $filePath');
            }
            return child;
          },
          errorBuilder: (_, error, ___) {
            print('[ERROR] ImageWidget - failed to load $filePath: $error');
            return const Center(
              child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
            );
          },
        );
      }
    }

    Widget imageWidget = SizedBox.expand(child: imageChild);

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 500),
      child: imageWidget,
    );
  }
}

class SvgWidget extends StatefulWidget {
  final String svgContent;
  final VoidCallback onSvgEnd;
  final String transitionType;

  const SvgWidget({
    super.key,
    required this.svgContent,
    required this.onSvgEnd,
    required this.transitionType,
  });

  @override
  _SvgWidgetState createState() => _SvgWidgetState();
}

class _SvgWidgetState extends State<SvgWidget> {
  @override
  Widget build(BuildContext context) {
    print(
        "[LOG] SvgWidget: Rendering SVG content: ${widget.svgContent.substring(0, widget.svgContent.length > 100 ? 100 : widget.svgContent.length)}...");

    try {
      return SizedBox.expand(
        child: SvgPicture.string(
          widget.svgContent,
          fit: BoxFit.contain,
          placeholderBuilder: (BuildContext context) => const Center(
            child: CircularProgressIndicator(),
          ),
        ),
      );
    } catch (e) {
      print("[ERROR] SvgWidget: Error rendering SVG: $e");
      return const Center(
        child: Text('Error loading SVG'),
      );
    }
  }
}

class TextWidget extends StatefulWidget {
  final String html;
  final String text;
  final VoidCallback onTextEnd;
  final String transitionType;
  final int? fontSize;
  final String? fontFamily;
  final String? fill;
  final int? strokeWidth;
  final int? shadowBlur;

  const TextWidget({
    super.key,
    required this.html,
    required this.text,
    required this.onTextEnd,
    required this.transitionType,
    this.fontSize,
    this.fontFamily,
    this.fill,
    this.strokeWidth,
    this.shadowBlur,
  });

  @override
  _TextWidgetState createState() => _TextWidgetState();
}

class _TextWidgetState extends State<TextWidget> {
  String _normalizeHtmlCss(String html) {
    return html
        .replaceAll('fontSize:', 'font-size:')
        .replaceAll('fontFamily:', 'font-family:')
        .replaceAll('textAlign:', 'text-align:')
        .replaceAll('textShadow:', 'text-shadow:');
  }

  String _getBodyInner() {
    if (widget.html.isNotEmpty) {
      return _normalizeHtmlCss(widget.html);
    }
    final fontSize = widget.fontSize ?? 16;
    final fontFamily = widget.fontFamily ?? 'Arial, sans-serif';
    final color = widget.fill ?? 'black';
    final strokeWidth = widget.strokeWidth ?? 0;
    final shadowBlur = widget.shadowBlur ?? 0;
    final styles = <String>[
      'font-size: ${fontSize}px',
      'font-family: $fontFamily',
      'color: $color',
      if (strokeWidth > 0) '-webkit-text-stroke-width: ${strokeWidth}px',
      if (strokeWidth > 0) 'text-stroke-width: ${strokeWidth}px',
      if (shadowBlur > 0) 'text-shadow: 0 0 ${shadowBlur}px rgba(0,0,0,0.5)',
      'width: 100%',
      'height: 100%',
      'display: flex',
      'align-items: center',
      'justify-content: center',
      'text-align: center',
    ];
    return '<p style="${styles.join('; ')}">${widget.text.isNotEmpty ? widget.text : ''}</p>';
  }

  @override
  Widget build(BuildContext context) {
    final data = _getBodyInner();
    return SizedBox.expand(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w =
              constraints.maxWidth.isFinite ? constraints.maxWidth : 400.0;
          final h =
              constraints.maxHeight.isFinite ? constraints.maxHeight : 100.0;
          return SizedBox(
            width: w,
            height: h,
            child: Html(
              data:
                  '<div style="width:100%;height:100%;display:flex;align-items:center;justify-content:center;text-align:center;">$data</div>',
              style: {
                'div': Style(
                  margin: Margins.zero,
                  padding: HtmlPaddings.zero,
                ),
                'p': Style(
                  margin: Margins.zero,
                  padding: HtmlPaddings.zero,
                ),
              },
            ),
          );
        },
      ),
    );
  }
}

final _stickerHtmlStyles = {
  'div': Style(
    margin: Margins.zero,
    padding: HtmlPaddings.zero,
  ),
  'img': Style(
    margin: Margins.zero,
    padding: HtmlPaddings.zero,
  ),
};

/// Renders sticker SVG via [Html] (settings.html or fetched SVG as data-URI img).
class StickerHtmlWidget extends StatefulWidget {
  final String svgUrl;
  final String? htmlContent;
  final VoidCallback onSvgEnd;
  final String transitionType;

  const StickerHtmlWidget({
    super.key,
    required this.svgUrl,
    this.htmlContent,
    required this.onSvgEnd,
    required this.transitionType,
  });

  @override
  State<StickerHtmlWidget> createState() => _StickerHtmlWidgetState();
}

class _StickerHtmlWidgetState extends State<StickerHtmlWidget> {
  Future<String>? _loadFuture;

  @override
  void initState() {
    super.initState();
    _loadFuture = _createLoadFuture();
  }

  @override
  void didUpdateWidget(covariant StickerHtmlWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.svgUrl != widget.svgUrl ||
        oldWidget.htmlContent != widget.htmlContent) {
      _loadFuture = _createLoadFuture();
    }
  }

  ({String? url, String? path}) _resolveSource() {
    if (widget.svgUrl.startsWith('http://') ||
        widget.svgUrl.startsWith('https://')) {
      return (url: widget.svgUrl, path: null);
    }
    if ((widget.svgUrl.startsWith('/_next') ||
            widget.svgUrl.startsWith('/static')) &&
        !widget.svgUrl.startsWith('http')) {
      return (url: 'https://signagexai.com${widget.svgUrl}', path: null);
    }
    String path = widget.svgUrl;
    if (widget.svgUrl.startsWith('file://')) {
      path = Uri.parse(widget.svgUrl).path;
    }
    return (url: null, path: path);
  }

  Future<String>? _createLoadFuture() {
    final html = widget.htmlContent?.trim();
    if (html != null && html.isNotEmpty) return null;
    final src = _resolveSource();
    if (src.url != null) {
      print('[LOG] StickerHtmlWidget: Loading SVG from URL: ${src.url}');
      return http.read(Uri.parse(src.url!));
    }
    if (src.path != null && src.path!.isNotEmpty) {
      print('[LOG] StickerHtmlWidget: Loading SVG from file: ${src.path}');
      return File(src.path!).readAsString();
    }
    return Future.value('');
  }

  String _wrapHtml(String inner) {
    return '<div style="width:100%;height:100%;display:flex;align-items:center;justify-content:center;overflow:hidden;">$inner</div>';
  }

  String _svgToHtmlImg(String svg) {
    final encoded = Uri.encodeComponent(svg);
    return _wrapHtml(
      '<img src="data:image/svg+xml;charset=utf-8,$encoded" '
      'style="max-width:100%;max-height:100%;object-fit:contain;" alt="" />',
    );
  }

  @override
  Widget build(BuildContext context) {
    final presetHtml = widget.htmlContent?.trim();
    if (presetHtml != null && presetHtml.isNotEmpty) {
      return SizedBox.expand(
        child: Html(
          data: _wrapHtml(presetHtml),
          style: _stickerHtmlStyles,
        ),
      );
    }

    return SizedBox.expand(
      child: FutureBuilder<String>(
        key: ValueKey(widget.svgUrl),
        future: _loadFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || !snapshot.hasData) {
            print(
                '[ERROR] StickerHtmlWidget: Failed to load ${widget.svgUrl}: '
                '${snapshot.error}');
            return const Center(
              child: Icon(Icons.broken_image_outlined, color: Colors.grey),
            );
          }
          final raw = snapshot.data!.trim();
          if (raw.isEmpty) {
            return const Center(
              child: Icon(Icons.broken_image_outlined, color: Colors.grey),
            );
          }
          if (raw.contains('<html') || raw.contains('<body')) {
            return Html(data: raw, style: _stickerHtmlStyles);
          }
          if (raw.contains('<svg')) {
            return _buildStickerSvgContent(
              _normalizeSvgForParser(raw),
              transition: widget.transitionType,
              onEnd: widget.onSvgEnd,
              key: ValueKey('sticker_html_${widget.svgUrl}'),
            );
          }
          return Html(data: _svgToHtmlImg(raw), style: _stickerHtmlStyles);
        },
      ),
    );
  }
}

class SvgFileWidget extends StatefulWidget {
  final String svgUrl;
  final VoidCallback onSvgEnd;
  final String transitionType;

  const SvgFileWidget({
    super.key,
    required this.svgUrl,
    required this.onSvgEnd,
    required this.transitionType,
  });

  @override
  _SvgFileWidgetState createState() => _SvgFileWidgetState();
}

class _SvgFileWidgetState extends State<SvgFileWidget> {
  Future<String>? _loadFuture;

  @override
  void initState() {
    super.initState();
    _loadFuture = _createLoadFuture();
  }

  @override
  void didUpdateWidget(covariant SvgFileWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.svgUrl != widget.svgUrl) {
      _loadFuture = _createLoadFuture();
    }
  }

  ({String? url, String? path}) _resolveSource() {
    if (widget.svgUrl.startsWith('http://') ||
        widget.svgUrl.startsWith('https://')) {
      return (url: widget.svgUrl, path: null);
    }
    if ((widget.svgUrl.startsWith('/_next') ||
            widget.svgUrl.startsWith('/static')) &&
        !widget.svgUrl.startsWith('http')) {
      return (url: 'https://signagexai.com${widget.svgUrl}', path: null);
    }
    String path = widget.svgUrl;
    if (widget.svgUrl.startsWith('file://')) {
      path = Uri.parse(widget.svgUrl).path;
    }
    return (url: null, path: path);
  }

  Future<String> _createLoadFuture() {
    final src = _resolveSource();
    if (src.url != null) {
      print("[LOG] SvgFileWidget: Loading from URL: ${src.url}");
      return http.read(Uri.parse(src.url!));
    }
    print("[LOG] SvgFileWidget: Loading from file path: ${src.path}");
    return File(src.path!).readAsString();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: Center(
        child: FutureBuilder<String>(
          key: ValueKey(widget.svgUrl),
          future: _loadFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError || !snapshot.hasData) {
              print(
                  "[ERROR] SvgFileWidget: Failed to load ${widget.svgUrl}: ${snapshot.error}");
              return const Center(
                  child: Icon(Icons.broken_image_outlined, color: Colors.grey));
            }

            final raw = snapshot.data!;
            final noDataImages = _stripDataUrlImagesFromSvg(raw);
            final noUnsupported = _stripUnsupportedSvgBlocks(noDataImages);
            final normalized = _normalizeSvgForParser(noUnsupported);
            try {
              final pic = SvgPicture.string(
                normalized,
                fit: BoxFit.contain,
                placeholderBuilder: (context) => const SizedBox(
                  width: 24,
                  height: 24,
                  child:
                      Center(child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              );
              return pic;
            } catch (e) {
              print("[ERROR] SvgFileWidget: Invalid SVG data: $e");
              return const Center(
                  child: Icon(Icons.broken_image_outlined, color: Colors.grey));
            }
          },
        ),
      ),
    );
  }
}

class WBViewWidget extends StatefulWidget {
  final String media;
  final VoidCallback onMediaEnd;

  /// A web app item: what it plays as, for its app SDK (Linux).
  final AppPlayback Function()? appPlayback;

  /// The web app asked to end its item (`stopThisItem`).
  final void Function(int delayMs, bool stopParent)? onStopRequested;

  const WBViewWidget({
    Key? key,
    required this.media,
    required this.onMediaEnd,
    this.appPlayback,
    this.onStopRequested,
  }) : super(key: key);

  @override
  State<WBViewWidget> createState() => _WBViewWidgetState();
}

class _WBViewWidgetState extends State<WBViewWidget> {
  InAppWebViewController? _webViewController;
  double progress = 0;

  @override
  void dispose() {
    _webViewController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (Platform.isMacOS) {
      return const SizedBox.shrink();
    }

    final String targetUrl;
    if (widget.media.startsWith('http://') ||
        widget.media.startsWith('https://')) {
      targetUrl = widget.media;
    } else {
      targetUrl = 'file://${widget.media}';
    }

    if (Platform.isLinux) {
      return LinuxWebView(
        url: targetUrl,
        appPlayback: widget.appPlayback,
        onStopRequested: widget.onStopRequested,
      );
    }

    // #region agent log
    _agentDebugLog(
      'campaign_view.dart:WBViewWidget.build',
      'resolved web view target',
      {
        'inputSample': widget.media.length > 120
            ? '${widget.media.substring(0, 120)}...'
            : widget.media,
        'targetSample': targetUrl.length > 120
            ? '${targetUrl.substring(0, 120)}...'
            : targetUrl,
      },
      'D',
    );
    // #endregion

    return SizedBox.expand(
      child: Column(
        key: ValueKey(widget.media),
        children: [
          if (progress < 1.0) LinearProgressIndicator(value: progress),
          Expanded(
            child: InAppWebView(
              key: ValueKey('wbview_${widget.media}'),
              initialUrlRequest:
                  URLRequest(url: WebUri.uri(Uri.parse(targetUrl))),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
              ),
              onWebViewCreated: (InAppWebViewController controller) {
                _webViewController = controller;
              },
              onProgressChanged: (controller, newProgress) {
                if (!mounted) return;
                setState(() {
                  progress = newProgress / 100.0;
                });
              },
              onLoadStop: (controller, url) {
                if (!mounted) return;
                setState(() {
                  progress = 1.0;
                });
              },
              onReceivedError: (controller, request, error) {
                print(
                    "[LOG] WBViewWidget load error: ${error.description}");
              },
              onReceivedHttpError: (controller, request, errorResponse) {
                print(
                    "[LOG] WBViewWidget HTTP error: ${errorResponse.statusCode}");
              },
            ),
          ),
        ],
      ),
    );
  }
}
