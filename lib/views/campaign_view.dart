import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show pi, min;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:video_player/video_player.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'package:digital_signage/services/kiosk_campaign.dart' show KioskCampaignService;
import 'package:digital_signage/services/kiosk_video_pause.dart';
import 'package:digital_signage/services/content_pop.dart';
import 'package:digital_signage/services/play_rules.dart';
import 'package:digital_signage/services/app_sdk.dart';
import 'package:digital_signage/services/data_feed_binding.dart';
import 'package:digital_signage/widgets/feed_bound.dart';
import 'dart:collection' show UnmodifiableListView;
import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/models/compaign_model.dart';
import 'package:digital_signage/utils/constants.dart';
import 'package:digital_signage/utils/debug_log.dart' as debug;
import 'package:digital_signage/utils/log_format.dart';
import 'package:digital_signage/utils/zone_canvas.dart';
import 'package:digital_signage/utils/ad_frequency.dart';
import 'package:digital_signage/utils/web_page_retry.dart';
import 'package:digital_signage/utils/web_stall_policy.dart';
import 'package:digital_signage/utils/globle_variable.dart' show disableConfiguredTransitions;
import 'package:digital_signage/utils/playback_defaults.dart';
import 'package:flutter_phoenix/flutter_phoenix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../view_models/mqtt_view_model.dart';
import '../views/downloading_screen.dart';
import '../views/no_content_view.dart';
import '../widgets/center_image_widget.dart';
import '../widgets/text_widget.dart';
import '../widgets/composition_animation.dart';

bool _isNetworkMediaUrl(String url) =>
    url.startsWith('http://') || url.startsWith('https://');

Future<void> _debugLog(String message) => debug.debugLog('CampaignView', message);

// Global (not per-zone-instance) registry of GlobalKeys for web app/HTML
// WebViews, keyed by a stable identity derived from campaign+zone+media
// IDs -- shared by both _CampaignViewState's cross-campaign prefetch layer
// and _buildMediaWidget's normal per-zone render path, so whichever one
// builds a given web app's WBViewWidget first, the other reuses the exact
// same element (and its already-loaded native WebView) via Flutter's
// GlobalKey element-relocation, instead of tearing it down and rebuilding
// fresh. A plain ValueKey doesn't survive a widget moving between two
// structurally different places in the tree (an offstage prefetch layer
// vs. the normal visible zone slot) -- only a GlobalKey does.
final Map<String, GlobalKey> _globalWebAppKeys = {};

GlobalKey _webAppKeyForStableId(String stableId) =>
    _globalWebAppKeys.putIfAbsent(stableId, () => GlobalKey());

String _webAppStableId(String? campaignId, String zoneId, MediaItem media) {
  final mediaId = media.id ?? media.mediaUrl ?? '';
  return '${campaignId ?? ''}|$zoneId|$mediaId';
}

bool _isWebAppMediaItem(MediaItem media) {
  final playback = media.isAd ? media.playbackMedia : media;
  final type = (playback.mediaType ?? '').toLowerCase();
  return type == 'text/html' ||
      type == 'web_app_instance' ||
      (type == 'content' && mediaItemIsWebAppIframe(playback));
}

// Stable IDs (see _webAppStableId) of web app/HTML items whose WebView has
// actually finished loading at least once -- set from WBViewWidget's own
// onLoadStop, by whichever instance (the offstage prefetch one or the real
// visible one) reaches it first. _CampaignViewState checks this before
// switching to a web-app-only campaign, so a page that's still mid-load
// doesn't get shown blank/white -- see _campaignWebAppsReady.
final Set<String> _readyWebAppStableIds = {};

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

/// Maps a transition name from the CMS onto the animations this file
/// implements.
///
/// The switch below was written against names the CMS does not produce. It
/// expects fadeIn / slideOverLeftToRight / slideInOutBottomToTop and the
/// like, while the CMS emits, depending on which picker was used:
///
///   campaign  : no-transition | fade | slide
///   playlist  : fade-in | fade-out | slide | none
///   ad camp.  : fade-in | fade-out | slide | none
///
/// and payloads have been seen carrying "Fade" capitalised. None of those
/// matched any case, so every one of them fell through to `default: return
/// child` and no transition ever played, whichever option was chosen.
///
/// Comparison ignores case, spaces, hyphens and underscores, so "Fade",
/// "fade-in" and "FADE_IN" all resolve. An unrecognised name returns 'none'
/// rather than something arbitrary -- a transition nobody asked for is more
/// jarring than none at all, and new CMS options should be added here
/// deliberately.
String normalizeTransitionName(String? raw) {
  // Player Configuration -> "Disable transitions".
  if (disableConfiguredTransitions.value) return 'none';
  final key = (raw ?? '')
      .trim()
      .toLowerCase()
      .replaceAll('-', '')
      .replaceAll('_', '')
      .replaceAll(' ', '');

  switch (key) {
    case '':
    case 'none':
    case 'notransition':
      return 'none';

    // Fade. fade-out is rendered as a fade too: this is an AnimatedSwitcher
    // cross-fade, so the outgoing item is already fading out as the incoming
    // one fades in -- there is no separate direction to honour.
    case 'fade':
    case 'fadein':
    case 'fadeout':
      return 'fadeIn';

    // A plain "slide" has no direction, so it gets the conventional one:
    // new content entering from the right, as reading order suggests.
    case 'slide':
    case 'slidein':
      return 'slideOverRightToLeft';

    // Explicit directions, already implemented below.
    case 'slideoverlefttoright':
      return 'slideOverLeftToRight';
    case 'slideoverrighttoleft':
      return 'slideOverRightToLeft';
    case 'slideovertoptobottom':
      return 'slideOverTopToBottom';
    case 'slideoverbottomtotop':
      return 'slideOverBottomToTop';
    case 'slideinoutlefttoright':
      return 'slideInOutLeftToRight';
    case 'slideinoutrighttoleft':
      return 'slideInOutRightToLeft';
    case 'slideinouttoptobottom':
      return 'slideInOutTopToBottom';
    case 'slideinoutbottomtotop':
      return 'slideInOutBottomToTop';

    default:
      return 'none';
  }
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
    child: HtmlWidget(
      '<div style="width:100%;height:100%;display:flex;align-items:center;'
      'justify-content:center;overflow:hidden;">'
      '<img src="data:image/svg+xml;charset=utf-8,$encoded" '
      'style="max-width:100%;max-height:100%;object-fit:contain;" alt="" />'
      '</div>',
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

  // "Keep playing previous content while a solo web app loads, or show a
  // downloading screen if there's nothing to fall back to" -- tracks the
  // last campaign that was actually safe to show (not gated), so a
  // still-loading web-app-only campaign can keep rendering it instead of
  // switching to a blank/white WebView. _restrictionCheckTimer's existing
  // periodic setState (every 8s) doubles as the recheck trigger once the
  // gated campaign's web app(s) finish loading (onPageReady's own setState
  // in _buildGlobalWebAppPrefetchLayer also triggers an immediate recheck).
  Widget? _lastGoodContent;
  String? _lastGoodCampaignId;
  // Every web-app stableId actually embedded inside _lastGoodContent (its
  // own zones' items plus its sibling prefetch layer's items) -- see the
  // GlobalKey collision fix on _buildGlobalWebAppPrefetchLayer's
  // excludeStableIds for why campaign-ID-level exclusion alone isn't enough.
  Set<String> _lastGoodContentStableIds = {};

  Set<String> _collectWebAppStableIds(List<Campaign> campaigns) {
    final ids = <String>{};
    for (final c in campaigns) {
      for (final zone in c.zones ?? const <CampaignZone>[]) {
        final zoneId = (zone.id ?? 0).toString();
        for (final media in zone.mediaItems ?? const <MediaItem>[]) {
          if (!_isWebAppMediaItem(media)) continue;
          final playback = media.isAd ? media.playbackMedia : media;
          ids.add(_webAppStableId(c.campaignId, zoneId, playback));
        }
      }
    }
    return ids;
  }

  // W23: the web-app-readiness gate below previously had no bounded
  // timeout -- confirmed in practice: a real device stayed on the
  // downloading/last-good-content fallback for minutes with a scheduled
  // web-app campaign that DID load (its URL returns real content) but
  // whose onPageReady/onLoadStop signal apparently never fired (or took
  // far longer than any reasonable wait), with nothing to ever recover.
  // Tracks how long the CURRENT campaign has been sitting in the gated
  // "not ready yet" state; past _kWebAppReadyTimeout it stops waiting and
  // renders normally instead of blocking forever on a signal that may
  // never come.
  String? _gatedCampaignId;
  DateTime? _gatedSince;
  static const Duration _kWebAppReadyTimeout = Duration(seconds: 8);

  bool _campaignIsWebAppOnly(Campaign campaign) {
    final zones = campaign.zones;
    if (zones == null || zones.isEmpty) return false;
    var hasAnyItem = false;
    for (final zone in zones) {
      for (final media in zone.mediaItems ?? const <MediaItem>[]) {
        hasAnyItem = true;
        if (!_isWebAppMediaItem(media)) return false;
      }
    }
    return hasAnyItem;
  }

  bool _campaignWebAppsReady(Campaign campaign) {
    for (final zone in campaign.zones ?? const <CampaignZone>[]) {
      final zoneId = (zone.id ?? 0).toString();
      for (final media in zone.mediaItems ?? const <MediaItem>[]) {
        final playback = media.isAd ? media.playbackMedia : media;
        final stableId = _webAppStableId(campaign.campaignId, zoneId, playback);
        if (!_readyWebAppStableIds.contains(stableId)) return false;
      }
    }
    return true;
  }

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
      // Confirms whether this timer is actually ticking at all -- a live
      // "screen never updates again" report showed zero _buildScreen
      // activity for 6+ minutes straight while every other timer in the
      // app (heartbeat, screenshots) kept firing normally, which points at
      // either this timer never firing, or firing but not on a mounted
      // widget.
      _debugLog('_restrictionCheckTimer tick: mounted=$mounted');
      if (mounted) {
        setState(() {});
      } else {
        timer.cancel();
      }
    });
  }

  @override
  void dispose() {
    _debugLog('_CampaignViewState disposed');
    _restrictionCheckTimer?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  // Interactivity content is drawn by InteractivityContentView, stacked over
  // every screen state by MqttProvider -- not here, so a trigger also shows
  // when the player is on its no-content screen.
  @override
  Widget build(BuildContext context) => _buildScreen(context);

  Widget _buildScreen(BuildContext context) {
    final mqttViewModel = Provider.of<MqttViewModel>(context);
    final campaignModel = mqttViewModel.campaignModel;

    final campaigns = campaignModel?.data?.playerCampaigns;
    // Logging blind spot found while chasing a live "stuck on no content"
    // report: this early return had zero logging, so if _buildScreen even
    // gets called again after a campaign was already showing (or never gets
    // called again at all, e.g. _restrictionCheckTimer not actually
    // re-triggering a rebuild), there was no way to tell which of those two
    // very different problems was happening.
    _debugLog(
        '_buildScreen called: campaignModel=${campaignModel != null} '
        'campaignsCount=${campaigns?.length ?? 0} state=${mqttViewModel.state}');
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

    print(
        '$cyan═══════════════════════════════════════════════════════════$reset');
    print('$cyan🎬 CAMPAIGN RESTRICTION CHECK$reset');
    print(
        '$cyan═══════════════════════════════════════════════════════════$reset');
    print('$blue📋 Campaign: ${campaign.campaignName ?? "N/A"}$reset');
    print(
        '$blue🧩 Composition layout: ${campaign.isCompositionLayout}, '
        'zones: ${campaign.zones?.length ?? 0}$reset');

    bool campaignCanPlay = false;

    // This whole block's decision (and checkRestrictions' own internal
    // pass/fail reasoning) previously only ever went through print(), which
    // a release-mode Windows exe has no console for at all (confirmed: a
    // real device debug log from a session where a restriction was added
    // showed zero lines from any of this, anywhere) -- making "did the
    // configured restriction ever actually get evaluated, and why"
    // completely unanswerable after the fact. _debugLog goes to the
    // persisted signagex_debug.log file instead.
    _debugLog(
        'campaignId=${campaign.campaignId} alwaysPlay=${campaignSchedule?.alwaysPlay} '
        'restrictionsCount=${campaignSchedule?.restrictions?.length ?? 0}');
    if (campaignSchedule?.alwaysPlay ?? false) {
      campaignCanPlay = true;
      print('$green✅ CAMPAIGN: alwaysPlay = true → Campaign can play$reset');
      // alwaysPlay short-circuits past restrictions entirely, by design --
      // any configured restriction on a campaign that also has alwaysPlay
      // still set has no effect at all. If that combination isn't supposed
      // to be possible, it needs fixing on the CMS/backend side; the player
      // can't tell "alwaysPlay defaulted true and was never turned off when
      // a restriction was added" apart from "alwaysPlay is genuinely meant
      // to override restrictions" -- both look identical in this payload.
      _debugLog(
          'campaignId=${campaign.campaignId} alwaysPlay=true -- restrictions '
          '(if any: ${campaignSchedule?.restrictions?.length ?? 0}) are NOT evaluated');
    } else {
      final restrictions = campaignSchedule?.restrictions;
      if (restrictions != null && restrictions.isNotEmpty) {
        print(
            '$yellow🔍 CAMPAIGN: Checking ${restrictions.length} restriction(s)...$reset');
        campaignCanPlay = mqttViewModel.checkRestrictions(restrictions);
        _debugLog(
            'campaignId=${campaign.campaignId} checkRestrictions -> $campaignCanPlay '
            '(${restrictions.map((r) => "${r.type}/${r.operator}/${r.values}").join(", ")})');
        if (campaignCanPlay) {
          print(
              '$green✅ CAMPAIGN: Restrictions PASSED → Campaign can play$reset');
        } else {
          print(
              '$red❌ CAMPAIGN: Restrictions FAILED → Campaign cannot play$reset');
        }
      } else {
        print('$yellow⚠️  CAMPAIGN: No restrictions configured$reset');
        // Nothing restricts it, so it plays (Android/Linux). Only an old-style
        // schedule (period) without rules still waits for the rotation check.
        campaignCanPlay = campaignSchedule?.period == null;
        _debugLog(
            'campaignId=${campaign.campaignId} alwaysPlay=false and no restrictions '
            '-- campaignCanPlay=$campaignCanPlay');
      }
    }

    print(
        '$cyan═══════════════════════════════════════════════════════════$reset');

    if (campaignCanPlay) {
      // A solo web-app campaign that hasn't finished loading yet (its
      // background prefetch is still in flight, or hasn't had time to run
      // -- e.g. right after a fresh pairing) would otherwise show blank/
      // white the instant rotation reaches it. Keep whatever was last
      // safely shown instead, or fall back to the existing DownloadingView
      // if this is the very first thing the player has ever shown.
      if (_campaignIsWebAppOnly(campaign) && !_campaignWebAppsReady(campaign)) {
        if (_gatedCampaignId != campaign.campaignId) {
          _gatedCampaignId = campaign.campaignId;
          _gatedSince = DateTime.now();
        }
        final waited = DateTime.now().difference(_gatedSince!);
        if (waited < _kWebAppReadyTimeout) {
          // Must still build the prefetch layer here -- this gated campaign
          // isn't being rendered by _buildZones below, so it's the only thing
          // that will ever start its web app(s) loading; without this the
          // player would be permanently stuck on this fallback, since no
          // build path would exist to ever make _campaignWebAppsReady true.
          // _lastGoodCampaignId (if showing) IS excluded -- it's actively
          // rendering itself as the fallback below, so it must not also be
          // duplicated here under the same GlobalKey(s). excludeStableIds
          // covers what campaign-ID exclusion alone can't: _lastGoodContent
          // (the actual fallback about to be shown alongside this layer) can
          // itself embed OTHER campaigns' web app widgets too, via its own
          // sibling prefetch call from whenever it was built -- see
          // _lastGoodContentStableIds' doc comment.
          final gatedPrefetch = _buildGlobalWebAppPrefetchLayer(
            campaigns,
            excludeCampaignIds: {
              if (_lastGoodCampaignId != null) _lastGoodCampaignId!,
            },
            excludeStableIds: _lastGoodContentStableIds,
          );
          final fallback = _lastGoodContent ?? const DownloadingView();
          _debugLog(
              'campaign ${campaign.campaignId} is web-app-only and not ready yet '
              '(waited ${waited.inSeconds}s), '
              '${_lastGoodContent != null ? "keeping $_lastGoodCampaignId on screen" : "showing downloading screen"}');
          return gatedPrefetch == null
              ? fallback
              : Stack(children: [fallback, gatedPrefetch]);
        }
        // W23: past the bounded wait -- stop blocking on a readiness signal
        // that may never come and render the web app anyway. It may still
        // be genuinely mid-load (a real, if slower-than-ideal, blank/loading
        // moment) rather than permanently stuck, but that's a normal,
        // recoverable state -- unlike waiting forever with zero recourse.
        _debugLog(
            'campaign ${campaign.campaignId} exceeded ${_kWebAppReadyTimeout.inSeconds}s '
            'waiting for web-app readiness -- rendering anyway instead of blocking forever');
      }
      // Falling through to render normally -- either this campaign was
      // never gated, its web app(s) actually became ready, or the timeout
      // above just fired. Clear the gate tracking so a LATER re-gating of
      // this same campaign ID (e.g. it's swapped out and back in) starts a
      // fresh timeout window instead of reusing a stale start time.
      if (_gatedCampaignId == campaign.campaignId) {
        _gatedCampaignId = null;
        _gatedSince = null;
      }

      final zonesContent = _buildZones(campaign, campaigns, campaignCanPlay);
      final prefetch = _buildGlobalWebAppPrefetchLayer(campaigns,
          excludeCampaignIds: {if (campaign.campaignId != null) campaign.campaignId!});
      final content =
          prefetch == null ? zonesContent : Stack(children: [zonesContent, prefetch]);
      _lastGoodContent = content;
      _lastGoodCampaignId = campaign.campaignId;
      _lastGoodContentStableIds = _collectWebAppStableIds(campaigns);
      return content;
    } else {
      return Scaffold(
        backgroundColor: Colors.white,
        body: Stack(
          children: [
            Image.asset(
              "assets/images/background.png",
              fit: BoxFit.cover,
              height: double.infinity,
              width: double.infinity,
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

  // Solo web app zones (no other item in their own rotation) get none of
  // the same-zone prefetch in _VideoPlaylistWidgetState -- there's nothing
  // else in their zone to load them behind. Confirmed via real timing logs
  // (WebViewPrewarmer / WBViewWidget in signagex_debug.log) that the
  // remaining delay for those is NOT WebView2 control creation (fixed
  // separately by main.dart's app-launch prewarm -- confirmed down to
  // ~77ms once warm) but the target page's own network+render time
  // (12.9s observed for one real web app). Nothing player-side can make
  // that faster, but it CAN happen in the background during whatever OTHER
  // campaign is currently on screen instead of when this zone's own turn
  // arrives. Walks every top-level zone of every campaign (not just the
  // current one) and keeps every web app/HTML item mounted offstage for
  // the player's whole session, so by the time rotation reaches it, it's
  // already loaded. Does not currently recurse into nested-composition
  // sub-zones -- only top-level campaign zones.
  // excludeCampaignIds should name every campaign whose zones are already
  // being rendered directly elsewhere in this same frame -- by _buildZones
  // (the campaign currently on screen) and/or by a stored _lastGoodContent
  // widget tree still actively showing as a gated fallback. Either one
  // already builds these same items directly, so skip them here to avoid a
  // second simultaneous mount under the same GlobalKey (Flutter does not
  // allow two widgets to share one GlobalKey at the same time). The one
  // campaign that must NOT be excluded is a currently-gated campaign
  // (nothing else is rendering it while it's gated) -- otherwise, if it's
  // the only one with unready web apps, nothing would ever start loading
  // them and the player would be stuck on the fallback forever.
  // W23 follow-up / GlobalKey collision fix: excludeCampaignIds alone isn't
  // enough once _lastGoodContent gets reused as a fallback. _lastGoodContent
  // is a cached widget SUBTREE from an earlier successful build -- it
  // embeds a GlobalKeyed WBViewWidget for every OTHER campaign's web app
  // too (via this exact function, called with only THAT build's own current
  // campaign excluded). Confirmed live: CampaignView's whole State got
  // disposed less than 200ms after a build that created several
  // GlobalKey-bearing widgets in one frame -- the signature of Flutter's
  // "Multiple widgets used the same GlobalKey" build error. If a LATER,
  // different campaign is gated and falls back to showing that same cached
  // _lastGoodContent, this function's own fresh call (excluding only the
  // new current campaign) can recreate a widget for a campaign that's
  // ALREADY embedded inside the cached fallback being shown alongside it in
  // the same Stack -- two live widgets, one GlobalKey, same frame.
  // excludeStableIds names every stableId already present in whatever
  // fallback this call's result will be stacked with (see
  // _lastGoodContentStableIds), at the precise stableId granularity the
  // GlobalKey is actually keyed on -- excludeCampaignIds alone can't express
  // "this specific item, from this specific campaign+zone" collisions.
  Widget? _buildGlobalWebAppPrefetchLayer(
    List<Campaign> campaigns, {
    Set<String> excludeCampaignIds = const {},
    Set<String> excludeStableIds = const {},
  }) {
    final children = <Widget>[];
    for (final c in campaigns) {
      final isCurrent = excludeCampaignIds.contains(c.campaignId);
      for (final zone in c.zones ?? const <CampaignZone>[]) {
        final zoneId = (zone.id ?? 0).toString();
        for (final media in zone.mediaItems ?? const <MediaItem>[]) {
          if (!_isWebAppMediaItem(media)) continue;
          // The current campaign's own zone already renders this item
          // directly (or via VideoPlaylistWidget's same-zone prefetch) --
          // skip it here to avoid a second simultaneous mount under the
          // same GlobalKey.
          if (isCurrent) continue;
          // _buildMediaWidget's own `media` parameter is already resolved
          // to the ad creative (playbackMedia) for ad items, not the raw
          // ad-slot wrapper -- match that here too, or the stable ID (and
          // hence the GlobalKey) computed here wouldn't match what the
          // real render path looks up once this item's turn arrives.
          final playback = media.isAd ? media.playbackMedia : media;
          final stableId = _webAppStableId(c.campaignId, zoneId, playback);
          // See the doc comment above -- this is the actual collision guard.
          if (excludeStableIds.contains(stableId)) continue;
          final mediaUrl = playback.mediaType?.toLowerCase() == 'content' &&
                  mediaItemIsWebAppIframe(playback)
              ? mediaItemWebAppIframeUrl(playback)
              : (playback.mediaUrl ?? '');
          if (mediaUrl.isEmpty) continue;
          final zoneWidth = zone.width?.toDouble() ?? 1920;
          final zoneHeight = zone.height?.toDouble() ?? 1080;
          children.add(
            Offstage(
              key: ValueKey('global_webapp_prefetch_$stableId'),
              offstage: true,
              child: SizedBox(
                width: zoneWidth,
                height: zoneHeight,
                child: WBViewWidget(
                  key: _webAppKeyForStableId(stableId),
                  media: mediaUrl,
                  onMediaEnd: () {},
                  onPageReady: () {
                    if (_readyWebAppStableIds.add(stableId) && mounted) {
                      setState(() {});
                    }
                  },
                ),
              ),
            ),
          );
        }
      }
    }
    if (children.isEmpty) return null;
    return IgnorePointer(child: Stack(children: children));
  }

  // Laid out in the space this widget is actually given. Under a 90/270
  // degree CMS rotation that is the rotated box, which MediaQuery (the
  // unrotated window) does not report: the zones were sized for the window
  // and ran off a rotated screen. LayoutBuilder also lays them out again
  // whenever that space changes, such as a rotation while playing.
  Widget _buildZones(
    PlayerCampaign campaign,
    List<Campaign> playerCampaigns,
    bool campaignCanPlay,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) => _buildZonesIn(
        campaign,
        playerCampaigns,
        campaignCanPlay,
        layoutArea(constraints, context),
      ),
    );
  }

  Widget _buildZonesIn(
    PlayerCampaign campaign,
    List<Campaign> playerCampaigns,
    bool campaignCanPlay,
    Size area,
  ) {
    final deviceWidth = area.width;
    final deviceHeight = area.height;

    // The layout's own canvas (portrait layouts included), else the older
    // resolution -- see ZoneCanvas. With neither, the screen size as before.
    final zoneCanvas = (campaign.canvas == null && campaign.resolution == null)
        ? null
        : ZoneCanvas.resolve(
            canvas: campaign.canvas,
            fallback: campaign.resolution,
            zones: campaign.zones,
          );
    final campaignWidth = zoneCanvas?.width?.toDouble() ?? deviceWidth;
    final campaignHeight = zoneCanvas?.height?.toDouble() ?? deviceHeight;

    // The layout is stretched to fill the screen, each axis on its own, as
    // the Android and Linux players do: the content's owner matches the
    // layout to the screen, and a mismatch must never leave bars. (A single
    // uniform scale used to centre the layout with white bars around it.)
    // Font sizes use the smaller axis so text never overflows its box.
    final scaleX = deviceWidth / campaignWidth;
    final scaleY = deviceHeight / campaignHeight;
    final fontScale = min(scaleX, scaleY);
    const offsetX = 0.0;
    const offsetY = 0.0;

    print("Campaign resolution: ${campaignWidth}x${campaignHeight}");
    print("Device resolution: ${deviceWidth}x${deviceHeight}");
    print("Scale factors: X=$scaleX, Y=$scaleY");
    // scaleX/scaleY landing at (near) 1.0 with a wide/scattered layout is the
    // signature of campaign.resolution being null (i.e. falling back to
    // deviceWidth/deviceHeight below) -- meaning raw small-canvas zone
    // coordinates are being placed directly as screen pixels with no
    // scale-up at all. This is the one piece of evidence needed to confirm
    // or rule that out for a real composition instead of guessing further.
    _debugLog(
        'buildZones campaignId=${campaign.campaignId} resolution=${campaign.resolution?.width}x${campaign.resolution?.height} '
        'device=${deviceWidth}x$deviceHeight scale=${scaleX}x$scaleY zones=${campaign.zones?.length ?? 0}');
    if (campaign.zones != null) {
      for (final z in campaign.zones!) {
        _debugLog(
            'zone id=${z.id} raw=(${z.x},${z.y},${z.width},${z.height}) '
            'scaled=(${(z.x ?? 0) * scaleX},${(z.y ?? 0) * scaleY},${(z.width ?? 0) * scaleX},${(z.height ?? 0) * scaleY})');
      }
    }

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
            final scaledX = (zone.x ?? 0) * scaleX + offsetX;
            final scaledY = (zone.y ?? 0) * scaleY + offsetY;
            final scaledWidth = (zone.width ?? 0) * scaleX;
            final scaledHeight = (zone.height ?? 0) * scaleY;

            final zoneWidget = VideoPlaylistWidget(
              key: ValueKey('${campaign.campaignId}_${zone.id ?? 0}'),
              zoneId: (zone.id ?? 0).toString(),
              mediaItems: zone.mediaItems ?? [],
              campaignId: campaign.campaignId,
              playerCampaigns: playerCampaigns,
              campaignCanPlay: campaignCanPlay,
              campaignSchedule: campaign.campaignSchedule,
              coordinateBaseWidth: campaignWidth,
              coordinateBaseHeight: campaignHeight,
              fontScale: fontScale,
            );

            return Positioned(
              left: scaledX,
              top: scaledY,
              width: scaledWidth,
              height: scaledHeight,
              child: CompositionAnimation(
                spec: _zoneAnimation(zone),
                child: (zone.rotation == null || zone.rotation == 0)
                    ? zoneWidget
                    : Transform.rotate(
                        angle: zone.rotation! * pi / 180,
                        alignment: Alignment.topLeft,
                        child: zoneWidget,
                      ),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}

/// The space content is laid out in: the constraints this widget was given
/// (already the rotated box under a CMS rotation), or the window with the
/// rotation applied when a side is unbounded.
Size layoutArea(BoxConstraints constraints, BuildContext context) {
  final window = playbackAreaSize(MediaQuery.of(context).size);
  return Size(
    constraints.hasBoundedWidth ? constraints.maxWidth : window.width,
    constraints.hasBoundedHeight ? constraints.maxHeight : window.height,
  );
}

/// Whether two zone item lists hold the same items.
///
/// Compared by content, not by list identity: nested zones are given a
/// freshly built list on every rebuild of their parent, so the identity check
/// restarted every nested campaign's zones from their first item whenever the
/// screen rebuilt (every few seconds, on any status update). A real change
/// (a republish with other items or settings) still differs and restarts.
bool sameMediaItems(List<MediaItem> a, List<MediaItem> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (identical(a[i], b[i])) continue;
    if (jsonEncode(a[i].toJson()) != jsonEncode(b[i].toJson())) return false;
  }
  return true;
}

/// A library item or web app being counted for content proof of play.
class _ContentPlay {
  _ContentPlay({
    required this.media,
    required this.target,
    required this.startedAt,
    required this.expectedSeconds,
    required this.isVideo,
    required this.single,
    required this.itemSeconds,
    required this.reason,
    bool? started,
  }) : started = started ?? !isVideo;
  final MediaItem media;
  final PopTarget target;
  final DateTime startedAt;

  /// One play's full length (null = a 300 s always-on slice).
  final int? expectedSeconds;
  final bool isVideo;

  /// Alone in its zone (stays up; counted per turn, showing or slice).
  final bool single;
  final int? itemSeconds;
  final String reason;

  /// A video has shown frames (images and web apps: from the start). A
  /// video that never started and reported an error is a failed play, not
  /// a completed one, whatever ended it.
  bool started;

  /// The last error the video reported (`video_error: ...`).
  String? videoError;

  _ContentPlay restarted() => _ContentPlay(
        media: media,
        target: target,
        startedAt: DateTime.now(),
        expectedSeconds: expectedSeconds,
        isVideo: isVideo,
        single: single,
        itemSeconds: itemSeconds,
        reason: reason,
        started: started,
      );
}

/// Short failure detail for error_message (`<code>: <detail>`). Paths and
/// URLs are cut to their file name: the CMS never sees this PC's folders.
String _failDetail(Object? error) {
  var text = (error ?? '').toString().split('\n').first.trim();
  text = text.replaceAllMapped(
      RegExp(r"""(?:[A-Za-z]:[\\/]|file:/+|https?://|/)[^\s"']*"""),
      (m) => _fileBaseName(m.group(0)!));
  return text.length > 120 ? text.substring(0, 120) : text;
}

String _fileBaseName(String path) {
  final clean = path.split('?').first.split('#').first;
  final parts = clean.split(RegExp(r'[\\/]'));
  return parts.isEmpty ? clean : parts.last;
}

/// The CMS animation on a composition object. Each object is one zone with
/// one media item, so the zone's first item carries it.
Map<String, dynamic>? _zoneAnimation(CampaignZone zone) {
  final items = zone.mediaItems;
  if (items == null || items.isEmpty) return null;
  return items.first.settings?.animation;
}

/// Interactivity content (a trigger's playlist, composition, campaign or web
/// app, already converted to a [Campaign] by InteractivityController),
/// full-screen on top of normal playback.
///
/// Lays the zones out exactly as CampaignView._buildZones does -- one
/// uniform fit scale, centred -- and hands each to the same
/// VideoPlaylistWidget, so everything a published campaign can show works
/// here too. [serial] is in the keys so a re-fire restarts the content.
class InteractivityContentView extends StatelessWidget {
  final Campaign campaign;
  final int serial;

  const InteractivityContentView({
    super.key,
    required this.campaign,
    required this.serial,
  });

  @override
  Widget build(BuildContext context) {
    // The rotated box under a CMS rotation, like CampaignView._buildZones.
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildIn(context, layoutArea(constraints, context)),
    );
  }

  Widget _buildIn(BuildContext context, Size screenSize) {
    final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);
    final zoneCanvas = (campaign.canvas == null && campaign.resolution == null)
        ? null
        : ZoneCanvas.resolve(
            canvas: campaign.canvas,
            fallback: campaign.resolution,
            zones: campaign.zones,
          );
    final campaignWidth = zoneCanvas?.width?.toDouble() ?? screenSize.width;
    final campaignHeight = zoneCanvas?.height?.toDouble() ?? screenSize.height;
    // Stretched to fill the screen, as CampaignView._buildZones does.
    final scaleX = screenSize.width / campaignWidth;
    final scaleY = screenSize.height / campaignHeight;
    final fontScale = min(scaleX, scaleY);
    final playerCampaigns = <Campaign>[
      ...?mqttViewModel.campaignModel?.data?.playerCampaigns,
      campaign,
    ];

    return ColoredBox(
      color: Colors.black,
      child: Stack(
        children: (campaign.zones ?? const <CampaignZone>[]).map((zone) {
          final zoneWidget = VideoPlaylistWidget(
            key: ValueKey('${campaign.campaignId}_${serial}_${zone.id ?? 0}'),
            zoneId: 'interactivity_${zone.id ?? 0}',
            mediaItems: zone.mediaItems ?? [],
            campaignId: campaign.campaignId,
            playerCampaigns: playerCampaigns,
            campaignCanPlay: true,
            campaignSchedule: campaign.campaignSchedule,
            coordinateBaseWidth: campaignWidth,
            coordinateBaseHeight: campaignHeight,
            fontScale: fontScale,
          );
          return Positioned(
            left: (zone.x ?? 0) * scaleX,
            top: (zone.y ?? 0) * scaleY,
            width: (zone.width ?? 0) * scaleX,
            height: (zone.height ?? 0) * scaleY,
            child: (zone.rotation == null || zone.rotation == 0)
                ? zoneWidget
                : Transform.rotate(
                    angle: zone.rotation! * pi / 180,
                    alignment: Alignment.topLeft,
                    child: zoneWidget,
                  ),
          );
        }).toList(),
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
  // Canvas-design-to-device ratio (deviceHeight/campaignHeight) -- text
  // font size is an absolute design-canvas pixel value like zone x/y/width/
  // height, so it needs the same scaling or it overflows/clips whenever the
  // device resolution differs from the composition's design canvas.
  final double fontScale;

  /// A layout's zones inside one item of a zone with several items: that
  /// item's time on screen is their turn (proof of play), not the loop's.
  final int? parentSlotSeconds;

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
    this.fontScale = 1.0,
    this.parentSlotSeconds,
  });

  @override
  _VideoPlaylistWidgetState createState() => _VideoPlaylistWidgetState();
}

class _VideoPlaylistWidgetState extends State<VideoPlaylistWidget> {
  int _currentMediaIndex = 0;
  Timer? _timer;

  /// The item at this index was skipped (its rules, the campaign's rules, an
  /// ad's window or cap): the zone shows nothing for it, never the item.
  int? _skippedIndex;

  /// Items skipped one after another; once every item was, the zone waits
  /// before looking again instead of spinning.
  int _skipsInARow = 0;

  // Content proof of play (contract v3): the item on screen now, and the
  // timer that closes an always-on or repeating single item's plays (such a
  // zone never moves on).
  _ContentPlay? _contentPlay;
  Timer? _contentPopTimer;

  /// A video alone in its zone ended and is restarting: the restart goes on
  /// counting the same showing (its CMS time, or a 300 s slice), as Android
  /// does, instead of one play per loop of the file.
  bool _continuePlay = false;

  /// The zone's video shows frames (a play started while it already runs,
  /// after a trigger or kiosk uncovers it, starts as shown).
  bool _videoShowing = false;

  /// The video widget the flag above is about (its key): the same video
  /// starting again keeps its widget, which does not report "started" again.
  String? _videoShowingKey;

  /// The turn this zone's plays are measured against: the loop's current
  /// turn, the trigger's, or its parent item's slot.
  PlayTurn? _turn;
  PlayTurn? _slotTurn;

  /// Covered (a kiosk or trigger content over the loop, a minimised
  /// window): nothing is counted; the item on screen when it was covered is
  /// counted again from when it is seen again.
  bool _covered = false;
  MediaItem? _coveredMedia;
  int _coveredSeconds = 0;

  /// The item that already failed in this showing: reported once.
  MediaItem? _failedShowing;

  // For web apps' playbackInfo: when the current item started, its length.
  DateTime _itemStartedAt = DateTime.now();
  int? _itemSeconds;

  AppPlayback _appPlayback() {
    Campaign? campaign;
    for (final c in widget.playerCampaigns) {
      if (c.campaignId == widget.campaignId) {
        campaign = c;
        break;
      }
    }
    return AppPlayback(
      campaignId: widget.campaignId,
      campaignName: campaign?.campaignName,
      campaignTags: campaign?.campaignTags ?? const [],
      durationSeconds: _itemSeconds,
      reasonType: widget.zoneId.startsWith('interactivity_') ? 'unknown' : 'time',
      startedAt: _itemStartedAt,
    );
  }

  /// A composition element bound to a data feed shows the live value,
  /// cycling through the feed's rows as the CMS editor does (ported from the
  /// Linux player, which follows Android); anything else is built with its
  /// saved [fallback]. The backend already sends the current value, so this
  /// only adds the cycling and the 60 s refresh.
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

  /// `signage.stopThisItem`: end this item [delayMs] from now (unless it has
  /// already moved on); with [stopParent] the whole campaign moves on.
  void _stopWebAppItem(int delayMs, bool stopParent) {
    final index = _currentMediaIndex;
    final startedAt = _itemStartedAt;
    Timer(Duration(milliseconds: delayMs), () {
      if (!mounted || _isDisposed) return;
      if (_currentMediaIndex != index || _itemStartedAt != startedAt) return;
      if (stopParent) {
        _mqttViewModel?.stopCurrentCampaign();
      } else {
        _onMediaEnd();
      }
    });
  }
  Timer? _restrictionCheckTimer;
  double _opacity = 1.0;
  VideoPlayerController? _videoController;
  DateTime? _videoStartTime;
  int? _targetDuration;
  MqttViewModel? _mqttViewModel;

  // One native libmpv Player/VideoController shared by every video this zone
  // plays, instead of a fresh one per media item. Creating a new one is
  // expensive -- NativeVideoController.create() auto-detects hwdec and
  // queries the available decoders on every call, plus a
  // WidgetsBinding.addPostFrameCallback gate -- and campaign_view.dart used
  // to build a brand new VideoPlayerWidget (hence a brand new Player) keyed
  // per media.id, so *every* switch to a different video item paid that
  // full native-init cost again. That's the actual source of the 7-8s
  // black-screen delay reported in QA (confirmed: Player.open()/play()
  // themselves complete in well under a second once the native controller
  // already exists, per signagex_debug.log timestamps). Lazily created on
  // first use so zones with no video never pay for a libmpv instance.
  Player? _sharedVideoPlayer;
  VideoController? _sharedVideoPlayerController;

  Player get sharedVideoPlayer => _sharedVideoPlayer ??= Player();

  VideoController get sharedVideoPlayerController =>
      _sharedVideoPlayerController ??= VideoController(sharedVideoPlayer);

  final Map<String, Widget Function()> _webViewWidgetBuilders = {};
  bool _adProofReported = false;
  String? _adPlaybackSessionKey;

  // The ad slot on screen now (proof of play): when it started (sent as
  // played_at), its length, for a partial play when it is cut short.
  DateTime? _adStartedAt;
  int _adSeconds = 0;
  MediaItem? _adShowing;

  @override
  void initState() {
    super.initState();
    KioskCampaignService.instance.addListener(_onKioskChanged);
    PlayTurns.instance.addListener(_onPlayTurnsChanged);
    WindowVisibility.instance.addListener(_onCoverageChanged);
    if (widget.parentSlotSeconds != null) {
      _slotTurn = PlayTurn(
        campaignId: widget.campaignId,
        seconds: widget.parentSlotSeconds,
        reason: PlayTurns.instance.main?.reason,
      );
    }
    _turn = _currentTurn();
    _covered = _isCovered();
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
        // Nothing restricts it: it plays (same rule as _buildScreen).
        canPlay = widget.campaignSchedule?.period == null;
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
    // Hidden by its schedule: the play on screen ends here.
    _cutContentPlay();
    _cutAdPlay();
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

  /// The older video_player path pauses under a kiosk campaign too, and
  /// resumes when the kiosk ends (only if it was paused for the kiosk).
  bool _pausedForKiosk = false;
  void _onKioskChanged() {
    _onCoverageChanged();
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized) return;
    if (KioskCampaignService.instance.showing) {
      if (controller.value.isPlaying) {
        _pausedForKiosk = true;
        controller.pause();
      }
    } else if (_pausedForKiosk) {
      _pausedForKiosk = false;
      controller.play();
    }
  }

  void _resetState() {
    _currentMediaIndex = 0;
    _skippedIndex = null;
    _skipsInARow = 0;
    _timer?.cancel();
    _adPlaybackSessionKey = null;
    _adProofReported = false;
    _webViewWidgetBuilders.clear();
    _videoController?.removeListener(_checkVideoPlaybackDuration);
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

  String _mediaWidgetCacheKey(String kind, MediaItem media, String mediaUrl,
      {int? indexOverride}) {
    // Include a settings fingerprint so republishing the SAME media id with
    // different fontSize/fill/text/shape properties (e.g. iterating on a
    // composition in the CMS) invalidates the cached widget instead of
    // silently reusing the stale one.
    final settings = media.settings;
    final settingsFingerprint = settings == null
        ? ''
        : [
            settings.text,
            settings.html,
            settings.fontSize,
            settings.fontFamily,
            settings.fill,
            settings.strokeWidth,
            settings.shadowBlur,
            settings.kind,
          ].join('|').hashCode;
    return '${widget.campaignId ?? ''}_${widget.zoneId}_${kind}_'
        '${media.id ?? ''}_${indexOverride ?? _currentMediaIndex}_${mediaUrl.hashCode}_$settingsFingerprint';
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
        // zone edge as before -- see ZoneCanvas.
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

        // Stretched to fill the zone, each axis on its own, as at the top
        // level and on Android and Linux: a nested layout of another shape
        // fills its zone instead of sitting between bars.
        final scaleX = constraints.maxWidth / nestedCoordinateBaseWidth;
        final scaleY = constraints.maxHeight / nestedCoordinateBaseHeight;
        final fontScale = min(scaleX, scaleY);
        const nestedOffsetX = 0.0;
        const nestedOffsetY = 0.0;

        print("═══════════════════════════════════════════════════════════");
        print("Nested zones in zone ${widget.zoneId}:");
        print(
            "  Parent zone size: ${constraints.maxWidth}x${constraints.maxHeight}");
        print(
            "  Nested coordinate base: ${nestedCoordinateBaseWidth}x$nestedCoordinateBaseHeight");
        print("  Scale factors: X=$scaleX, Y=$scaleY");
        print("  Number of nested zones: ${zones.length}");

        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: zones.map((z) {
              final left = (z.x ?? 0) * scaleX + nestedOffsetX;
              final top = (z.y ?? 0) * scaleY + nestedOffsetY;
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

              final zoneWidget = VideoPlaylistWidget(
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
                fontScale: fontScale,
                // In a zone with several items the layout is up for its
                // item's time, which is then its elements' turn.
                parentSlotSeconds: widget.mediaItems.length > 1
                    ? _itemSeconds
                    : widget.parentSlotSeconds,
              );

              return Positioned(
                left: left,
                top: top,
                width: width,
                height: height,
                // Konva rotates a node around its own x/y (top-left) origin,
                // in degrees -- this was never applied anywhere before, so
                // every rotated composition element (shape, text, image,
                // anything) rendered completely unrotated on the player
                // regardless of what the CMS editor showed.
                child: CompositionAnimation(
                  spec: _zoneAnimation(z),
                  child: (z.rotation == null || z.rotation == 0)
                      ? zoneWidget
                      : Transform.rotate(
                          angle: z.rotation! * pi / 180,
                          alignment: Alignment.topLeft,
                          child: zoneWidget,
                        ),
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
    // Every showing is its own play, the same ad again in the next loop too
    // (a zone holding one ad slot used to report only its first play).
    if (adSessionKey.isEmpty || adSessionKey != _adPlaybackSessionKey || currentMedia.isAd) {
      _adProofReported = false;
      if (currentMedia.isAd) _adPlaybackSessionKey = null;
    }

    if (currentMedia.isAd) {
      print(
          '$cyan📢 AD: ${currentMedia.adCreativeName} (${currentMedia.adCreativeMediaType})$reset');
    }

    print(
        '$magenta═══════════════════════════════════════════════════════════$reset');
    print('$magenta🎥 MEDIA RESTRICTION CHECK$reset');
    print(
        '$magenta═══════════════════════════════════════════════════════════$reset');
    print('$blue📍 Zone: ${widget.zoneId}$reset');
    print('$blue🎬 Media ID: ${currentMedia.id ?? "N/A"}$reset');
    print(
        '$blue📁 Media URL: ${formatForLog(currentMedia.mediaUrl ?? "N/A")}$reset');
    print(
        '$cyan📊 Campaign can play: ${widget.campaignCanPlay ? "YES ✅" : "NO ❌"}$reset');

    if (!widget.campaignCanPlay) {
      print(
          '$red❌ MEDIA: Campaign restrictions FAILED → Media cannot play$reset');
      print('$red⏭️  MEDIA: Skipping media (campaign not allowed)$reset');
      print(
          '$magenta═══════════════════════════════════════════════════════════$reset');
      _sendAdProofOfPlay(
        currentMedia,
        status: 'failed',
        errorMessage: 'campaign_not_allowed',
      );
      _skipMediaAfterDelay();
      return;
    }

    bool shouldPlay = false;
    final mqttViewModel = Provider.of<MqttViewModel>(context, listen: false);

    // Ad flight window (start_date/end_date/start_time/end_time) is a
    // separate gate from the schedule/restrictions checked below -- the
    // backend sends these in UTC, converted to local inside
    // adFlightWindowActive. Only applies to ad items; a no-op otherwise.
    if (currentMedia.isAd && !currentMedia.adFlightWindowActive) {
      print(
          '$red⏭️  MEDIA: Ad outside its flight window (UTC start/end date/time) → Skipping$reset');
      _sendAdProofOfPlay(
        currentMedia,
        status: 'failed',
        errorMessage: 'outside_flight_window',
      );
      _skipMediaAfterDelay();
      return;
    }

    // The ad's hourly cap (ad_slot.schedule.rules plays_per_hour), spread
    // over the hour, as on Android. A capped-out ad is not a play: nothing is
    // reported, and the lane moves on.
    if (currentMedia.isAd) {
      final blocked = AdPlayCounter.instance.blockReasonFor(
          currentMedia.settings?.slotTimelineId,
          currentMedia.adScheduleRules,
          DateTime.now());
      if (blocked != null) {
        _debugLog('zone=${widget.zoneId} ad ${currentMedia.settings?.slotTimelineId} '
            'not played now: $blocked');
        _skipMediaAfterDelay();
        return;
      }
    }

    // Missing schedule = play (SignageX layers often omit schedule on stickers/compositions).
    if (currentMedia.schedule == null ||
        (currentMedia.schedule?.alwaysPlay ?? false)) {
      shouldPlay = true;
      print('$green✅ MEDIA: alwaysPlay = true → Media can play$reset');
      // Same alwaysPlay-short-circuit as the campaign-level check in
      // _buildScreen -- any restriction configured on THIS media item, if
      // schedule/alwaysPlay is null/true, is never evaluated at all.
      _debugLog(
          'zone=${widget.zoneId} id=${currentMedia.id} schedule=${currentMedia.schedule == null ? "null" : "alwaysPlay=true"} '
          '-- restrictions (if any: ${currentMedia.schedule?.restrictions?.length ?? 0}) are NOT evaluated');
    } else {
      final restrictions = currentMedia.schedule?.restrictions;
      if (restrictions != null && restrictions.isNotEmpty) {
        print(
            '$yellow🔍 MEDIA: Checking ${restrictions.length} restriction(s)...$reset');
        shouldPlay = mqttViewModel.checkRestrictions(restrictions);
        _debugLog(
            'zone=${widget.zoneId} id=${currentMedia.id} checkRestrictions -> $shouldPlay '
            '(${restrictions.map((r) => "${r.type}/${r.operator}/${r.values}").join(", ")})');
        if (shouldPlay) {
          print('$green✅ MEDIA: Restrictions PASSED → Media can play$reset');
        } else {
          print('$red❌ MEDIA: Restrictions FAILED → Media cannot play$reset');
        }
      } else if (currentMedia.schedule?.period == null) {
        // Nothing restricts this item: it plays, as on Android and Linux. It
        // used to be skipped as "no schedule configured".
        shouldPlay = true;
        _debugLog('zone=${widget.zoneId} id=${currentMedia.id} '
            'alwaysPlay=false, no rules -> plays');
      } else {
        print(
            '$yellow⚠️  MEDIA: No restrictions configured and alwaysPlay = false$reset');
        print('$red⏭️  MEDIA: Skipping media (no schedule configured)$reset');
        print(
            '$magenta═══════════════════════════════════════════════════════════$reset');
        _sendAdProofOfPlay(
          currentMedia,
          status: 'failed',
          errorMessage: 'no_schedule_configured',
        );
        _skipMediaAfterDelay();
        return;
      }
    }

    print(
        '$magenta═══════════════════════════════════════════════════════════$reset');

    if (shouldPlay) {
      _skippedIndex = null;
      _skipsInARow = 0;
      final effectiveDuration = _effectiveMediaDurationSeconds(currentMedia);
      _itemStartedAt = DateTime.now();
      _itemSeconds = effectiveDuration;
      _beginContentPlay(currentMedia, effectiveDuration);
      if (currentMedia.isAd) {
        final slot = currentMedia.settings?.slotTimelineId;
        if (slot != null && slot.isNotEmpty) {
          AdPlayCounter.instance.recordStart(slot, DateTime.now());
        }
      }
      print(
          '$green▶️  MEDIA: Loading and playing media (duration: $effectiveDuration seconds)$reset');
      _debugLog(
          'zone=${widget.zoneId} playing mediaType=${currentMedia.mediaType} '
          'id=${currentMedia.id} url=${currentMedia.mediaUrl ?? "N/A"} duration=$effectiveDuration');
      // Matches the proven Android reference (ZoneFragment.playNextMedia):
      // a single-item zone displays once and never re-triggers itself; a
      // multi-item zone always uses the flat CMS duration for every media
      // type, including video -- relying on the video's own completion
      // event instead left the zone permanently frozen whenever that event
      // failed to fire (e.g. a stalled/erroring network stream).
      if (!currentMedia.isAd && widget.mediaItems.length > 1) {
        _startMediaLoop(effectiveDuration.toString(), currentMedia);
      } else if (currentMedia.isAd && _isNestedCampaign(currentMedia)) {
        // Ad creatives normally get their duration timer from
        // _ensureAdSlotProofOfPlaySession inside _loadMedia's ad branch, but
        // a nested-composition ad creative returns below before ever
        // reaching _loadMedia -- without this, nothing ever schedules a
        // timer and the zone freezes on it forever.
        _startMediaLoop(effectiveDuration.toString(), currentMedia);
      }

      if (_isNestedCampaign(currentMedia)) {
        setState(() {});
        return;
      }
      _loadMedia(currentMedia);
    } else {
      print('$red⏭️  MEDIA: Skipping media (restrictions did not pass)$reset');
      _debugLog(
          'zone=${widget.zoneId} SKIPPING mediaType=${currentMedia.mediaType} '
          'id=${currentMedia.id} url=${currentMedia.mediaUrl ?? "N/A"} reason=restrictions_failed');
      _sendAdProofOfPlay(
        currentMedia,
        status: 'failed',
        errorMessage: 'restrictions_failed',
      );
      _skipMediaAfterDelay();
    }
  }

  int _parseZoneId() {
    final parts = widget.zoneId.split('.');
    return int.tryParse(parts.last) ?? int.tryParse(widget.zoneId) ?? 0;
  }

  bool get _isTrigger => widget.zoneId.startsWith('interactivity_');

  /// Trigger plays are filed under the interactivity (as Android).
  String? get _popCampaignId => _isTrigger
      ? TriggerPlays.interactivityIdFrom(widget.campaignId)
      : widget.campaignId;

  String get _playReason {
    if (_isTrigger) return PlayTurns.instance.trigger?.reason ?? 'interactivity';
    return _turn?.reason ?? 'scheduled';
  }

  PlayTurn? _currentTurn() {
    if (_isTrigger) return PlayTurns.instance.trigger;
    if (_slotTurn != null) return _slotTurn;
    final main = PlayTurns.instance.main;
    return main != null && main.campaignId == widget.campaignId ? main : null;
  }

  /// Nothing of this zone is seen: the window is minimised, or (the loop
  /// only) a kiosk or trigger content covers it. Trigger content is drawn
  /// over a kiosk, so it is never covered by one.
  bool _isCovered() {
    if (WindowVisibility.instance.minimised) return true;
    if (_isTrigger) return false;
    if (KioskCampaignService.instance.showing) return true;
    return PlayTurns.instance.triggerShowing;
  }

  void _onCoverageChanged() {
    if (_isDisposed) return;
    final covered = _isCovered();
    if (covered == _covered) return;
    _covered = covered;
    if (covered) {
      final play = _contentPlay;
      if (play != null) {
        _coveredMedia = play.media;
        _coveredSeconds = play.itemSeconds ?? 0;
      }
      _cutContentPlay();
      _cutAdPlay();
    } else {
      final media = _coveredMedia;
      _coveredMedia = null;
      if (media != null && !identical(_failedShowing, media)) {
        final target = PopTarget.of(media, widget.campaignId);
        if (target != null) _startContentPlay(media, target, _coveredSeconds);
      }
    }
  }

  /// The loop moved on. A zone that stays up (the same campaign again) closes
  /// a single item's play at its turn's end and counts the next one under the
  /// new turn; trigger content and covering are re-checked.
  void _onPlayTurnsChanged() {
    if (_isDisposed) return;
    if (!_isTrigger && _slotTurn == null) {
      final main = PlayTurns.instance.main;
      if (main != null && main.campaignId == widget.campaignId && !identical(main, _turn)) {
        final old = _turn;
        _turn = main;
        final play = _contentPlay;
        if (play != null && play.single && !(old?.seconds == null && main.seconds == null)) {
          _cutContentPlay(ending: old?.seconds != null ? 'turn_over' : 'cut');
          _startContentPlay(play.media, play.target, play.itemSeconds ?? 0);
        }
      }
    }
    _onCoverageChanged();
  }

  /// Starts counting [media] for content proof of play: a library item
  /// (`item_id`) or a web app / Photo Wall, also on a layout canvas.
  void _beginContentPlay(MediaItem media, int seconds) {
    if (_continuePlay) {
      _continuePlay = false;
      final play = _contentPlay;
      final target = PopTarget.of(media, widget.campaignId);
      if (play != null && target != null && play.target.contentId == target.contentId) return;
    }
    _cutContentPlay();
    _failedShowing = null;
    _coveredMedia = null;
    final widgetKey = '${media.id ?? ''}_$_currentMediaIndex';
    if (widgetKey != _videoShowingKey) {
      _videoShowing = false;
      _videoShowingKey = widgetKey;
    }
    if (_isNestedCampaign(media)) return;
    final target = PopTarget.of(media, widget.campaignId);
    if (target == null) return;
    if (_covered) {
      // Not seen now: counted from when it is uncovered.
      _coveredMedia = media;
      _coveredSeconds = seconds;
      return;
    }
    _startContentPlay(media, target, seconds);
  }

  void _startContentPlay(MediaItem media, PopTarget target, int seconds) {
    _contentPopTimer?.cancel();
    _contentPopTimer = null;
    _turn = _currentTurn();
    final single = widget.mediaItems.length <= 1;
    final isVideo = PlayRules.isVideoItem(media);
    final itemSeconds = seconds > 0 ? seconds : null;
    int? expected;
    int? slice;
    if (single) {
      final timing = PlayRules.singleItemTiming(itemSeconds, _turn?.seconds);
      expected = timing.expectedSeconds;
      // Videos too: a lone video restarts by itself, and those restarts
      // continue the same showing (see _onMediaEnd).
      slice = timing.sliceSeconds;
    } else {
      expected = itemSeconds ?? kDefaultItemSeconds;
    }
    _contentPlay = _ContentPlay(
      media: media,
      target: target,
      startedAt: DateTime.now(),
      expectedSeconds: expected,
      isVideo: isVideo,
      single: single,
      itemSeconds: itemSeconds,
      reason: _playReason,
      started: !isVideo || _videoShowing,
    );
    if (slice != null) {
      _contentPopTimer = Timer.periodic(Duration(seconds: slice), (_) {
        final play = _contentPlay;
        if (play == null || _isDisposed) return;
        _finishContentPlay(ending: 'natural');
        _contentPlay = play.restarted();
      });
    }
  }

  /// Ends the current play and stops its slice timer.
  void _cutContentPlay({String ending = 'cut'}) {
    _continuePlay = false;
    _contentPopTimer?.cancel();
    _contentPopTimer = null;
    _finishContentPlay(ending: ending);
  }

  /// Ends the current play by the contract's rules: `natural` (its own time
  /// ran out) is completed; `turn_over` within 3 s of its turn's end is
  /// completed; otherwise partial with its percent, and nothing under 1 s
  /// (2 s for a video).
  void _finishContentPlay({String ending = 'cut'}) {
    final play = _contentPlay;
    _contentPlay = null;
    if (play == null) return;
    final error = play.videoError;
    if (!play.started && error != null) {
      // It never showed a frame: failed, once per showing.
      if (identical(_failedShowing, play.media)) return;
      _failedShowing = play.media;
      _recordPlay(play.media, play.target, play.startedAt, play.reason,
          status: 'failed', seconds: 0, error: error);
      return;
    }
    final elapsedMs = DateTime.now().difference(play.startedAt).inMilliseconds;
    // Skips and items with nothing to show end at once: never a play.
    final how = ending == 'natural' && elapsedMs < PlayRules.minShownMs ? 'cut' : ending;
    final outcome = PlayRules.decide(
      ending: how,
      elapsedMs: elapsedMs,
      expectedSeconds: play.expectedSeconds,
      isVideo: play.isVideo,
    );
    if (outcome == null) return;
    _recordPlay(play.media, play.target, play.startedAt, play.reason,
        status: outcome.status,
        seconds: elapsedMs / 1000.0,
        percent: outcome.percent);
  }

  void _recordPlay(MediaItem media, PopTarget target, DateTime startedAt, String reason,
      {required String status, required double seconds, int? percent, String? error}) {
    debug.debugLog(
        'pop',
        '$status ${target.contentId}${target.entityType == null ? '' : ' web_app'} '
            '${seconds.round()}s${percent == null ? '' : ' $percent%'} $reason'
            '${error == null ? '' : ' $error'} zone=${widget.zoneId}');
    unawaited(ContentProofOfPlay.instance.record(
      itemId: target.contentId,
      entityType: target.entityType,
      status: status,
      seconds: seconds,
      completionPercent: percent,
      errorMessage: error,
      reason: reason,
      zoneId: _parseZoneId(),
      campaignId: _popCampaignId,
      sourcePlaylistId: media.sourcePlaylistId,
      playedAt: startedAt,
    ));
  }

  /// An item that should have played but could not (`<code>: <detail>`),
  /// once per showing; the play on screen for it is dropped.
  void _failContentPlay(MediaItem media, String reason) {
    if (identical(_failedShowing, media)) return;
    final target = PopTarget.of(media, widget.campaignId);
    final play = _contentPlay;
    if (play != null &&
        (identical(play.media, media) ||
            (target != null && play.target.contentId == target.contentId))) {
      _contentPlay = null;
      _contentPopTimer?.cancel();
      _contentPopTimer = null;
    }
    if (target == null || _covered) return;
    _failedShowing = media;
    _recordPlay(media, target, play?.startedAt ?? DateTime.now(), play?.reason ?? _playReason,
        status: 'failed', seconds: 0, error: reason);
  }

  /// The video on screen shows frames.
  void _onVideoStarted() {
    _videoShowing = true;
    final play = _contentPlay;
    if (play == null || !play.isVideo) return;
    play.started = true;
    play.videoError = null;
  }

  /// The video on screen reported an error (it may still recover on a
  /// retry). Kept so a video that never starts is reported as failed.
  void _onVideoError(String reason) {
    final play = _contentPlay;
    if (play == null || !play.isVideo || play.started) return;
    play.videoError = reason;
  }

  /// A media widget could not show its item: a failed content play, and a
  /// failed ad play when it is an ad's creative.
  void _onLoadFailed(MediaItem source, String reason) {
    _failContentPlay(source, reason);
    _sendAdProofOfPlay(
      source,
      status: 'failed',
      errorMessage: 'creative_load_error',
    );
  }

  Future<void> _sendAdProofOfPlay(
    MediaItem adMedia, {
    required String status,
    int? completionPercent,
    String? errorMessage,
    int? shownSeconds,
  }) async {
    if (!adMedia.isAd) return;

    // W17: both terminal outcomes ('completed' and 'failed') must be
    // reported exactly once per ad playback attempt -- previously only
    // 'completed' was guarded, so a slot whose creative failed to load
    // (see onLoadFailed below) could report 'failed' and then still have
    // _startMediaLoop's wall-clock timer fire 'completed' on top of it, or
    // report 'failed' multiple times if more than one error signal fired.
    // _adPlaybackSessionKey changing already resets this flag for a new ad
    // session (see the check above _playNextMedia's restriction checks), so
    // guarding unconditionally here doesn't suppress a genuinely new slot's
    // own report.
    if (_adProofReported) return;
    _adProofReported = true;

    // Cached: this also runs while the zone is being disposed.
    final mqttViewModel =
        _mqttViewModel ?? Provider.of<MqttViewModel>(context, listen: false);
    final settings = adMedia.settings;
    final zoneId = _parseZoneId();
    // played_at is when the ad started (contract v3).
    final playedAt =
        identical(adMedia, _adShowing) || status != 'failed' ? _adStartedAt : null;
    // Reported: this showing is over (a later cut must not report it again
    // once the zone has moved on and reset the flag above).
    if (identical(adMedia, _adShowing)) _adShowing = null;

    final request = adMedia.toProofOfPlayRequest(
      playerCode: mqttViewModel.playerCode,
      campaignId: widget.campaignId ?? '',
      zoneId: zoneId,
      status: status,
      completionPercent: completionPercent,
      errorMessage: errorMessage,
      playedAt: playedAt,
      shownSeconds: shownSeconds,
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
    _adStartedAt = DateTime.now();
    _adSeconds = durationSeconds;
    _adShowing = adMedia;
    // Not seen (a kiosk or trigger content over the loop, a minimised
    // window): not a play.
    if (_covered) _adProofReported = true;
    _startMediaLoop(durationSeconds.toString(), adMedia);
  }

  /// The ad on screen is taken off before its slot ended (covered, a
  /// republish, the loop moved on): partial with its percent, nothing under
  /// 1 s (2 s for a video).
  void _cutAdPlay() {
    final media = _adShowing;
    final started = _adStartedAt;
    _adShowing = null;
    if (media == null || started == null || _adProofReported) return;
    final elapsedMs = DateTime.now().difference(started).inMilliseconds;
    final outcome = PlayRules.decide(
      ending: 'cut',
      elapsedMs: elapsedMs,
      expectedSeconds: _adSeconds > 0 ? _adSeconds : null,
      isVideo: PlayRules.isVideoItem(media.playbackMedia),
    );
    if (outcome == null) {
      _adProofReported = true;
      return;
    }
    unawaited(_sendAdProofOfPlay(
      media,
      status: outcome.status,
      completionPercent: outcome.percent ?? 100,
      shownSeconds: outcome.status == 'partial' ? (elapsedMs ~/ 1000 < 1 ? 1 : elapsedMs ~/ 1000) : null,
    ));
  }

  int _effectiveMediaDurationSeconds(MediaItem media) {
    final duration = media.settings?.duration ?? 0;
    return duration > 0 ? duration : kDefaultItemSeconds;
  }

  // A video's real length (27s, say) rarely matches the CMS-configured
  // "duration" field (e.g. 20s, meant for images/ads). Racing a wall-clock
  // _startMediaLoop timer against the video meant the zone advanced to the
  // next item while the current video was still legitimately playing --
  // and since that next VideoPlayerWidget starts immediately, two
  // video_player_win decode/texture sessions ran concurrently for the
  // difference, which is what was blanking/corrupting the video on Windows.
  // Videos must drive their own advance via onVideoEnd (see
  // VideoPlayerWidget.setLooping(false)), not this timer.
  bool _isVideoMedia(MediaItem media) {
    final mediaType = (media.mediaType ?? '').toLowerCase();
    if (mediaType.startsWith('video')) return true;
    final mediaUrl = media.mediaUrl ?? '';
    if (mediaType == 'content') {
      final kind = (media.settings?.kind ?? '').toLowerCase();
      return kind.contains('video') || isVideoFile(mediaUrl);
    }
    return isVideoFile(mediaUrl);
  }

  void _startMediaLoop(String duration, MediaItem sourceMedia) {
    print("Starting media loop for duration: $duration");
    int durationSeconds = int.tryParse(duration) ?? kDefaultItemSeconds;
    if (durationSeconds <= 0) {
      durationSeconds = kDefaultItemSeconds;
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

    if (nextMedia.isAd) {
      final creative = nextMedia.playbackMedia;
      final creativeUrl = creative.mediaUrl ?? '';
      print(
          "[LOG] Resolved ad/ad_slot creative for playback: "
          '${nextMedia.mediaType} → ${creative.mediaType} (${creative.id})');
      if (creativeUrl.isEmpty) {
        print("[LOG] Ad slot has no creative URL yet (${nextMedia.id})");
        _debugLog(
            'zone=${widget.zoneId} ad slot ${nextMedia.id} has no creative yet, '
            'retrying in 3s instead of looping immediately');
        _skipMediaAfterDelay();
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
      // Let VideoPlayerWidget own its controller; a second concurrent
      // VideoPlayerController for the same URL blanks the video on Windows.
      setState(() {});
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
        setState(() {});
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

    _debugLog(
        'zone=${widget.zoneId} _initializeNextVideo isNetwork=$isNetwork '
        'url=$mediaUrl localPath=${localPath ?? "N/A"} '
        'fileExists=${localPath != null ? File(localPath).existsSync() : "N/A"}');

    _videoController?.dispose();
    final VideoPlayerController controller = isNetwork
        ? VideoPlayerController.network(mediaUrl)
        : VideoPlayerController.file(File(localPath!));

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
          _debugLog(
              'zone=${widget.zoneId} video INIT SUCCESS isNetwork=$isNetwork '
              'targetDuration=$targetDuration videoLength=$videoLength url=$mediaUrl');

          setState(() {
            _videoController!.setVolume(volume.clamp(0.0, 1.0));
            // Under a kiosk campaign it starts paused, and plays once the
            // kiosk ends.
            if (KioskCampaignService.instance.showing) {
              _pausedForKiosk = true;
            } else {
              _videoController!.play();
            }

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
        _debugLog(
            'zone=${widget.zoneId} video INIT FAILED isNetwork=$isNetwork '
            'url=$mediaUrl error=$error');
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

  // Skips to the next item after a short delay instead of immediately, for
  // any "this item currently can't play" condition (campaign not allowed,
  // ad outside its flight window, restrictions failed, no ad creative yet,
  // etc.). Calling _onMediaEnd() immediately for a condition that doesn't
  // change moment to moment creates a same-frame self-triggering loop
  // whenever a zone's only item (or every item) hits the same skip
  // condition every time it cycles back around -- confirmed via
  // signagex_debug.log: one zone stuck re-triggering ~60 times/second for
  // 50+ minutes straight on an ad slot with no creative assigned yet,
  // starving the rest of the app (including other zones' WebViews/videos)
  // of event-loop time.
  /// Moves past the current item without showing it.
  ///
  /// The zone used to wait 3 seconds with the skipped item on screen, so an
  /// item its rules (device tags, dates, times...) ruled out still showed for
  /// 3 seconds every round, and every skip held up the items after it. Now
  /// the next item starts at once, as on Android; only when every item was
  /// skipped in a row does the zone wait [delay] (blank) before looking again.
  void _skipMediaAfterDelay({Duration delay = const Duration(seconds: 3)}) {
    _timer?.cancel();
    _cutContentPlay();
    _skippedIndex = _currentMediaIndex;
    _skipsInARow++;
    final wait = _skipsInARow >= widget.mediaItems.length ? delay : Duration.zero;
    _timer = Timer(wait, () {
      if (!mounted) return;
      _onMediaEnd();
    });
  }

  void _onMediaEnd() {
    _timer?.cancel();
    final play = _contentPlay;
    if (play != null && play.single && play.isVideo && play.started && widget.mediaItems.length <= 1) {
      // A lone video reached its end and starts again: the same showing
      // goes on (closed by its slice timer or its turn's end).
      _continuePlay = true;
    } else {
      // Its own time ran out (or the video ended): a completed play.
      _cutContentPlay(ending: 'natural');
    }

    if (_videoController != null) {
      _videoController!.removeListener(_checkVideoPlaybackDuration);
    }

    if (!_isDisposed && mounted) {
      _videoController?.pause();
      _videoController?.dispose();
      _videoController = null;
      _videoStartTime = null;
      _targetDuration = null;

      final currentIndex = _currentMediaIndex;
      final totalMedia = widget.mediaItems.length;
      print("[LOG] Media ended at index $currentIndex of $totalMedia");

      if (widget.mediaItems.isEmpty) {
        print("[LOG] No media items available, cannot transition");
        return;
      }

      // Swap directly to the next item instead of fading the whole zone to
      // fully transparent first -- that forced blank frame exposed the
      // white Scaffold background behind it on every single transition.
      // AnimatedSwitcher's own transitionBuilder (fadeIn/slide/etc, keyed
      // per item below) already handles the visual crossfade.
      setState(() {
        _opacity = 1.0;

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

        _initializeNextMedia();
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
          return decoded;
        }
      }

      print("[LOG] SVG content ready, length: ${cleaned.length}");
      return cleaned;
    } catch (e) {
      print("[ERROR] SVG decode error: $e");
      return content;
    }
  }

  @override
  void dispose() {
    _debugLog(
        'zone=${widget.zoneId} VideoPlaylistWidget DISPOSING '
        'campaignId=${widget.campaignId ?? "N/A"} mediaIndex=$_currentMediaIndex '
        'hadVideoController=${_videoController != null}');
    _isDisposed = true;
    // Taken down: at its turn's end (the loop moved on, the trigger ended)
    // or cut short (a republish, a schedule end...).
    _cutContentPlay(ending: PlayRules.endingAtTeardown(DateTime.now(), _turn?.endsAt));
    _cutAdPlay();
    KioskCampaignService.instance.removeListener(_onKioskChanged);
    PlayTurns.instance.removeListener(_onPlayTurnsChanged);
    WindowVisibility.instance.removeListener(_onCoverageChanged);
    _timer?.cancel();
    _restrictionCheckTimer?.cancel();
    _videoController?.removeListener(_checkVideoPlaybackDuration);
    _videoController?.dispose();
    _videoController = null;
    _sharedVideoPlayer?.dispose();
    _sharedVideoPlayer = null;
    _sharedVideoPlayerController = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.mediaItems.isEmpty) {
      return Center(child: Text("Zone ${widget.zoneId}: No media items."));
    }

    if (_currentMediaIndex < 0 ||
        _currentMediaIndex >= widget.mediaItems.length) {
      _currentMediaIndex = 0;
    }

    // Skipped (rules, window, cap): it must not appear, not even for a moment.
    if (_skippedIndex == _currentMediaIndex) {
      return const ColoredBox(color: Color(0xFF000000), child: SizedBox.expand());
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
      return _wrapWithWebAppPrefetch(AnimatedOpacity(
        opacity: _opacity,
        duration: const Duration(milliseconds: 500),
        child: mediaWidget,
      ));
    }

    return _wrapWithWebAppPrefetch(AnimatedOpacity(
      opacity: _opacity,
      duration: const Duration(milliseconds: 500),
      child: AnimatedSwitcher(
        key: ValueKey(currentMedia.id),
        duration: const Duration(milliseconds: 500),
        transitionBuilder: (child, animation) {
          // Normalised first -- the CMS's names ("fade", "slide",
          // "no-transition", "fade-in", and "Fade" capitalised) match none of
          // the cases below, so without this every transition fell through to
          // the default and nothing animated.
          final transitionName =
              normalizeTransitionName(currentMedia.settings?.transition);
          print("this is transition "
              "${currentMedia.settings?.transition} -> $transitionName");

          switch (transitionName) {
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
    ));
  }

  bool _isWebAppMediaType(MediaItem media) {
    final playback = media.isAd ? media.playbackMedia : media;
    final type = (playback.mediaType ?? '').toLowerCase();
    return type == 'text/html' ||
        type == 'web_app_instance' ||
        (type == 'content' && mediaItemIsWebAppIframe(playback));
  }

  // Web app / html content needs a live WebView -- native control creation
  // plus a real network page load (HTML/CSS/JS) -- unlike video/images,
  // which can be predownloaded to disk. That "cold start" cost is what QA
  // reported as a white-screen delay whenever one of these becomes the
  // current item in a multi-item zone. Keep every OTHER web-eligible item
  // in this zone's rotation mounted-but-invisible for the zone's whole
  // lifetime instead of only starting its WebView the moment its own turn
  // arrives, so by the time rotation reaches it, it's already loaded.
  // _buildMediaWidget's web-app branches key their WBViewWidget via the
  // shared global _webAppKeyForStableId (top of file), which is what lets
  // Flutter move the already-loaded WebView element into the visible slot
  // instead of tearing it down and rebuilding a fresh one once its turn
  // actually arrives -- a plain ValueKey doesn't survive moving between two
  // structurally different places in the tree (offstage layer vs. the
  // normal AnimatedSwitcher slot), only a GlobalKey does. The same shared
  // registry is also used by _CampaignViewState's cross-campaign prefetch
  // layer for solo web app zones, which this same-zone layer can't help
  // (see _buildGlobalWebAppPrefetchLayer).
  Widget? _buildWebAppPrefetchLayer() {
    if (widget.mediaItems.length <= 1) return null;
    final children = <Widget>[];
    for (var i = 0; i < widget.mediaItems.length; i++) {
      if (i == _currentMediaIndex) continue;
      final media = _resolvedMediaAt(i);
      if (!_isWebAppMediaType(media)) continue;
      final playback = media.isAd ? media.playbackMedia : media;
      children.add(
        Offstage(
          key: ValueKey('webapp_prefetch_$i'),
          offstage: true,
          child: _buildMediaWidget(
            playback,
            sourceMedia: media,
            indexOverride: i,
          ),
        ),
      );
    }
    if (children.isEmpty) return null;
    return IgnorePointer(child: Stack(children: children));
  }

  Widget _wrapWithWebAppPrefetch(Widget content) {
    final prefetch = _buildWebAppPrefetchLayer();
    if (prefetch == null) return content;
    return Stack(children: [content, prefetch]);
  }

  bool isVideoFile(String path) {
    final videoExtensions = ['.mp4', '.avi', '.mov', '.mkv'];
    return videoExtensions.any((ext) => path.toLowerCase().endsWith(ext));
  }

  Widget _buildStickerWidget(MediaItem media) {
    final remoteSrc = media.settings?.remoteSrc?.trim() ?? '';
    final stickerHtml = media.settings?.html?.trim() ?? '';
    final mediaUrl = media.mediaUrl ?? '';
    var effectiveStickerUrl = remoteSrc.isNotEmpty ? remoteSrc : mediaUrl;
    print(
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

    // Nothing local was found for it -- effectiveStickerUrl can still be a
    // bare server-relative path here (e.g. "/_next/static/media/Ball.
    // 2a1d3c7c.svg", the CMS frontend's own bundled icon asset), which
    // StickerHtmlWidget can't fetch directly (no scheme/host to resolve
    // against). Resolve it the same way WBViewWidget already does for web
    // apps. Only reached once the local-file check above has already had
    // its chance, so this can't misfire on a genuine local path that
    // happens to start with "/" (e.g. on macOS/Linux).
    // Uri.encodeFull because these asset paths can contain literal spaces
    // (e.g. "/_next/static/media/Leaf 4.6bb812d5.svg"), which is invalid in
    // an actual HTTP request -- see ensureLocalMediaUrl in
    // mqtt_view_model.dart for the matching fix on the download side.
    final remoteUrl = Uri.encodeFull((effectiveStickerUrl.startsWith('/') &&
            !effectiveStickerUrl.startsWith('//'))
        ? '$apiOrigin$effectiveStickerUrl'
        : effectiveStickerUrl);

    return SizedBox.expand(
      child: StickerHtmlWidget(
        key: ValueKey('${widget.zoneId}_sticker_remote_${media.id}'),
        svgUrl: remoteUrl,
        htmlContent: null,
        onSvgEnd: _onMediaEnd,
        transitionType: transition,
      ),
    );
  }

  Widget _buildMediaWidget(MediaItem media,
      {MediaItem? sourceMedia, int? indexOverride}) {
    final mediaType = (media.mediaType ?? '').toLowerCase();
    final mediaUrl = media.mediaUrl ?? '';
    final adSource = sourceMedia ?? media;
    final itemIndex = indexOverride ?? _currentMediaIndex;

    print(
        '[LOG] _buildMediaWidget - Media ID: ${adSource.id}, '
        "Type: '$mediaType', URL: ${formatForLog(mediaUrl)}");
    if (isAdMediaType(adSource.mediaType)) {
      print(
          '[LOG] _buildMediaWidget - Ad slot '
          '(ad_campaign_id=${adSource.settings?.adCampaignId ?? "missing"})');
    }
    print(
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
          nestedMedia = source.copyWith(zones: linked.zones);
        }
      }
      final zoneCount = nestedMedia.zones?.length ?? 0;
      print(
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
      print("[LOG] _buildMediaWidget - Building WBViewWidget for text/html");
      final stableId = _webAppStableId(widget.campaignId, widget.zoneId, media);
      final cacheKey =
          _mediaWidgetCacheKey('html', media, mediaUrl, indexOverride: itemIndex);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: _webAppKeyForStableId(stableId),
                  media: mediaUrl,
                  onMediaEnd: _onMediaEnd,
                  playback: _appPlayback,
                  onStopThisItem: _stopWebAppItem,
                  onPageReady: () => _readyWebAppStableIds.add(stableId),
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'web_app_instance') {
      print(
          "[LOG] _buildMediaWidget - Building WBViewWidget for web_app_instance");
      final stableId = _webAppStableId(widget.campaignId, widget.zoneId, media);
      final cacheKey = _mediaWidgetCacheKey('webapp', media, mediaUrl,
          indexOverride: itemIndex);
      final cacheHit = _webViewWidgetBuilders.containsKey(cacheKey);
      // #region agent log
      _agentDebugLog(
        'campaign_view.dart:_buildMediaWidget',
        cacheHit ? 'webapp cache hit' : 'webapp cache miss',
        {
          'cacheKey': cacheKey,
          'campaignId': widget.campaignId ?? '',
          'mediaIndex': itemIndex,
          'mediaUrlSample': mediaUrl.length > 80
              ? '${mediaUrl.substring(0, 80)}...'
              : mediaUrl,
        },
        'E',
      );
      // #endregion
      if (!cacheHit) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: _webAppKeyForStableId(stableId),
                  media: mediaUrl,
                  onMediaEnd: _onMediaEnd,
                  playback: _appPlayback,
                  onStopThisItem: _stopWebAppItem,
                  onPageReady: () => _readyWebAppStableIds.add(stableId),
                ),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'text') {
      print("[LOG] _buildMediaWidget - Building TextWidget");
      final cacheKey = _mediaWidgetCacheKey('text', media, mediaUrl);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        // fontSize/strokeWidth/shadowBlur are design-canvas pixel values --
        // scale them with the zone box or they overflow/clip on any device
        // resolution that differs from the composition's design canvas.
        final scaledFontSize = media.settings?.fontSize != null
            ? media.settings!.fontSize! * widget.fontScale
            : null;
        final scaledStrokeWidth = media.settings?.strokeWidth != null
            ? media.settings!.strokeWidth! * widget.fontScale
            : null;
        final scaledShadowBlur = media.settings?.shadowBlur != null
            ? media.settings!.shadowBlur! * widget.fontScale
            : null;
        _debugLog(
            'zone=${widget.zoneId} text id=${media.id ?? ""} '
            'rawFontSize=${media.settings?.fontSize} fontScale=${widget.fontScale} '
            'scaledFontSize=$scaledFontSize text=${media.settings?.text}');
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: _feedBound(media, media.settings?.text ?? '', (text) => TextWidget(
                  key: ValueKey(cacheKey),
                  // A bound element shows the feed value as plain text.
                  html: FeedBinding.fromJson(media.dataFeed) != null
                      ? ''
                      : media.settings?.html ?? '',
                  text: text,
                  onTextEnd: _onMediaEnd,
                  transitionType: media.settings?.transition ?? 'none',
                  fontSize: scaledFontSize,
                  fontFamily: media.settings?.fontFamily,
                  fill: media.settings?.fill,
                  strokeWidth: scaledStrokeWidth,
                  shadowBlur: scaledShadowBlur,
                )),
              ),
            );
      }
      return _webViewWidgetBuilders[cacheKey]!();
    }

    if (mediaType == 'shape') {
      var svgContent = mediaUrl.isNotEmpty ? _decodeSvgContent(mediaUrl) : '';
      if (!isSvgContent(svgContent)) {
        // The CMS renders the shape server-side to a real SVG file; once
        // downloaded (see _collectCampaignMediaItemsForDownload in
        // mqtt_view_model.dart) settings.remoteSrc holds the local cached
        // path -- use that real, exact SVG before falling back to
        // reconstructing an approximation from fill/stroke/shapeType.
        final localShapePath =
            _normalizeLocalMediaPath(media.settings?.remoteSrc ?? '');
        if (localShapePath != null) {
          final file = File(localShapePath);
          if (file.existsSync()) {
            try {
              final fileSvg = file.readAsStringSync();
              if (isSvgContent(fileSvg)) svgContent = fileSvg;
            } catch (_) {}
          }
        }
      }
      if (!isSvgContent(svgContent)) {
        final built = MediaItem.svgFromShapeProperties({
          if (media.settings?.fill != null) 'fill': media.settings!.fill,
          if (media.settings?.strokeWidth != null)
            'strokeWidth': media.settings!.strokeWidth,
          if (media.settings?.kind != null) 'shapeType': media.settings!.kind,
        });
        if (built != null) svgContent = built;
      }
      print(
          '[LOG] _buildMediaWidget - Shape zone=${widget.zoneId} svgLen=${svgContent.length}');
      final cacheKey = _mediaWidgetCacheKey('shape', media, svgContent);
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
      print(
          "[LOG] _buildMediaWidget - Building ImageWidget for image type: $mediaType");
      // A feed-bound image takes its source from the feed (as on Android).
      return _feedBound(media, mediaUrl, (src) => ImageWidget(
        key: ValueKey('${media.id ?? ''}_$src'),
        filePath: src,
        onImageEnd: () {
          _onMediaEnd();
        },
        transitionType: media.settings?.transition ?? 'none',
        // W17: adSource is the pre-resolution ad-slot media when this
        // creative belongs to one; _sendAdProofOfPlay no-ops on its own for
        // non-ad media, so this is safe to pass unconditionally.
        onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
      ));
    }

    if (mediaType.startsWith('video')) {
      print(
          "[LOG] _buildMediaWidget - Building VideoPlayerWidget for video type: $mediaType");
      return VideoPlayerWidget(
        key: ValueKey('${media.id ?? ''}_${_currentMediaIndex}'),
        player: sharedVideoPlayer,
        controller: sharedVideoPlayerController,
        filePath: mediaUrl,
        onVideoEnd: () {
          if (!(_timer?.isActive ?? false)) {
            _onMediaEnd();
          }
        },
        transitionType: media.settings?.transition ?? 'none',
        volume: (media.settings?.volume ?? 100) / 100.0,
        onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
        onStarted: _onVideoStarted,
        onStreamError: _onVideoError,
      );
    }

    if (mediaType == 'content' && mediaItemIsWebAppIframe(media)) {
      final iframeUrl = mediaItemWebAppIframeUrl(media);
      final stableId = _webAppStableId(widget.campaignId, widget.zoneId, media);
      print(
          '[LOG] _buildMediaWidget - Building WBViewWidget for web-app iframe: '
          '$iframeUrl');
      final cacheKey = _mediaWidgetCacheKey('iframe', media, iframeUrl,
          indexOverride: itemIndex);
      if (!_webViewWidgetBuilders.containsKey(cacheKey)) {
        _webViewWidgetBuilders[cacheKey] = () => RepaintBoundary(
              key: ValueKey(cacheKey),
              child: SizedBox.expand(
                child: WBViewWidget(
                  key: _webAppKeyForStableId(stableId),
                  media: iframeUrl,
                  onMediaEnd: _onMediaEnd,
                  playback: _appPlayback,
                  onStopThisItem: _stopWebAppItem,
                  onPageReady: () => _readyWebAppStableIds.add(stableId),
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
          player: sharedVideoPlayer,
          controller: sharedVideoPlayerController,
          filePath: mediaUrl,
          onVideoEnd: () {
            if (!(_timer?.isActive ?? false)) {
              _onMediaEnd();
            }
          },
          transitionType: media.settings?.transition ?? 'none',
          volume: (media.settings?.volume ?? 100) / 100.0,
          onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
          onStarted: _onVideoStarted,
          onStreamError: _onVideoError,
        );
      } else {
        // Treat as image
        return ImageWidget(
          key: ValueKey(media.id ?? ''),
          filePath: mediaUrl,
          onImageEnd: _onMediaEnd,
          transitionType: media.settings?.transition ?? 'none',
          onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
        );
      }
    }

    if (isVideoFile(mediaUrl)) {
      return VideoPlayerWidget(
        key: ValueKey('${media.id ?? ''}_${_currentMediaIndex}'),
        player: sharedVideoPlayer,
        controller: sharedVideoPlayerController,
        filePath: mediaUrl,
        onVideoEnd: () {
          if (!(_timer?.isActive ?? false)) {
            _onMediaEnd();
          }
        },
        transitionType: media.settings?.transition ?? 'none',
        volume: (media.settings?.volume ?? 100) / 100.0,
        onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
        onStarted: _onVideoStarted,
        onStreamError: _onVideoError,
      );
    } else if (isWebFile(mediaUrl)) {
      return WBViewWidget(
        key: ValueKey(media.id ?? ''),
        media: mediaUrl,
        onMediaEnd: _onMediaEnd,
        playback: _appPlayback,
        onStopThisItem: _stopWebAppItem,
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
        onLoadFailed: (reason) => _onLoadFailed(adSource, reason),
      );
    }
  }
}

class VideoPlayerWidget extends StatefulWidget {
  final String filePath;
  final VoidCallback onVideoEnd;
  final String transitionType;
  final double volume;
  // Owned by the parent VideoPlaylistWidget and shared across every video
  // this zone plays -- see _VideoPlaylistWidgetState.sharedVideoPlayer for
  // why. This widget only ever calls player.open() on it, never disposes it.
  final Player player;
  final VideoController controller;
  // W17: fired at most once, only when this video gave up entirely (either
  // every open() attempt failed, or a mid-playback stream error survived
  // every retry) without ever completing -- distinct from onVideoEnd, which
  // previously fired in both the give-up-after-stream-error path AND actual
  // successful completion, making the two indistinguishable to the caller.
  // Optional: only ad slots (campaign_view.dart's _buildMediaWidget) care
  // about this distinction for proof-of-play; every other caller can ignore
  // it exactly as before.
  /// The item could not be shown: `<code>: <detail>` (proof of play).
  final void Function(String reason)? onLoadFailed;

  /// Frames are showing (once per widget).
  final VoidCallback? onStarted;

  /// Every playback error, retried or not: `video_error: <detail>`.
  final void Function(String reason)? onStreamError;

  const VideoPlayerWidget({
    super.key,
    required this.filePath,
    required this.onVideoEnd,
    required this.transitionType,
    required this.player,
    required this.controller,
    this.volume = 1.0,
    this.onLoadFailed,
    this.onStarted,
    this.onStreamError,
  });

  @override
  _VideoPlayerWidgetState createState() => _VideoPlayerWidgetState();
}

class _VideoPlayerWidgetState extends State<VideoPlayerWidget> {
  // video_player_win's native Windows texture never actually painted on the
  // test hardware -- the controller reported isInitialized/isPlaying true
  // and hasError false the whole time (confirmed in signagex_debug.log)
  // while the actual rendered frame (captured via RenderRepaintBoundary,
  // the same path Remote View screenshots use) was solid white. Tried both
  // its generic video_player-compatible API and its own native
  // WinVideoPlayer API -- identical symptom either way, pointing at a
  // native texture/driver-level failure in that plugin rather than
  // anything fixable by changing how it's called. media_kit (libmpv-backed)
  // replaces it here.
  //
  // _player/_videoController are widget.player/widget.controller -- owned
  // and disposed by the parent VideoPlaylistWidget, shared across every
  // video item in the zone. This widget only calls open()/play()/seek() on
  // them; see sharedVideoPlayer's doc comment for why creating a fresh
  // native player per media item was the actual source of the multi-second
  // black-screen delay reported in QA.
  Player get _player => widget.player;
  VideoController get _videoController => widget.controller;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _positionSub;

  /// open() returned for this widget's file (position events from then on
  /// are this file's).
  bool _opened = false;
  bool _startedReported = false;
  bool _hasError = false;
  String? _errorDescription;
  bool _isVideoEnded = false;
  int _initAttempts = 0;
  static const int _maxInitAttempts = 5;
  late final KioskVideoPause _kioskPause = KioskVideoPause(() => _player);

  @override
  void initState() {
    super.initState();
    _kioskPause; // starts listening
    _completedSub = _player.stream.completed.listen((completed) {
      if (completed && !_isVideoEnded) {
        _isVideoEnded = true;
        _debugLog("VideoPlayerWidget: playback completed");
        widget.onVideoEnd();
      }
    });
    _positionSub = _player.stream.position.listen((position) {
      if (!mounted || !_opened || _hasError || _startedReported) return;
      if (position > const Duration(milliseconds: 300)) {
        _startedReported = true;
        widget.onStarted?.call();
      }
    });
    _errorSub = _player.stream.error.listen((error) {
      _debugLog("VideoPlayerWidget: ERROR - $error");
      if (!mounted) return;
      widget.onStreamError?.call('video_error: ${_failDetail(error)}');
      setState(() {
        _hasError = true;
        _errorDescription = error;
      });
      // media_kit reports failures that happen mid-playback (e.g. a dropped
      // "tcp: ffurl_read" network read while streaming a video that wasn't
      // cached locally) through this stream, not as an exception from
      // open() -- unlike _initializeVideo's own try/catch, this had no
      // retry at all, so a single transient network hiccup permanently
      // failed the video for this rotation instead of just retrying the
      // same way an open() failure already does.
      if (_initAttempts < _maxInitAttempts) {
        _initAttempts++;
        _debugLog(
            "VideoPlayerWidget: retrying after stream error (attempt $_initAttempts/$_maxInitAttempts)");
        Future.delayed(const Duration(seconds: 1), () {
          if (mounted && _hasError) {
            _initializeVideo();
          }
        });
      } else {
        // Don't leave the zone frozen on a broken video forever -- move on
        // so the rest of the rotation still plays.
        Future.delayed(const Duration(seconds: 5), () {
          if (mounted && _hasError && !_isVideoEnded) {
            _isVideoEnded = true;
            widget.onLoadFailed
                ?.call('video_error: ${_failDetail(_errorDescription ?? 'stream error')}');
            widget.onVideoEnd();
          }
        });
      }
    });
    _initializeVideo();
  }

  bool get _isNetworkUrl =>
      widget.filePath.startsWith('http://') ||
      widget.filePath.startsWith('https://');

  Future<void> _initializeVideo() async {
    _debugLog("VideoPlayerWidget: Initializing video: ${widget.filePath}");

    String resolvedPath;
    if (_isNetworkUrl) {
      // mpv streaming an MP4 directly from the network is slow and prone to
      // hanging/failing on a flaky connection (e.g. the "tcp: ffurl_read
      // returned ..." error QA reported, and a plain video open taking 60+
      // seconds seen in signagex_debug.log) -- download and cache it
      // locally first, the same way the main campaign-wide download pass
      // does, so playback opens from disk instead. ensureLocalMediaUrl
      // already no-ops (a fast local file-exists check) once cached, so
      // only the first play of a given video ever pays this cost -- this
      // also self-heals a video the upstream download pass missed for any
      // reason, instead of it streaming from the network forever.
      _debugLog(
          "VideoPlayerWidget: Network URL, downloading to cache first: ${widget.filePath}");
      final mqttViewModel =
          Provider.of<MqttViewModel>(context, listen: false);
      final cached = await mqttViewModel.ensureLocalMediaUrl(widget.filePath);
      if (!mounted) return;
      final cachedIsNetwork =
          cached.startsWith('http://') || cached.startsWith('https://');
      resolvedPath =
          cachedIsNetwork ? cached : (_normalizeLocalMediaPath(cached) ?? cached);
      _debugLog(cachedIsNetwork
          ? "VideoPlayerWidget: caching failed, falling back to network stream: $resolvedPath"
          : "VideoPlayerWidget: cached locally, path=$resolvedPath");
    } else {
      final localPath =
          _normalizeLocalMediaPath(widget.filePath) ?? widget.filePath;
      final file = File(localPath);
      if (!await file.exists()) {
        _initAttempts++;
        _debugLog(
            "VideoPlayerWidget: File does not exist (attempt $_initAttempts/$_maxInitAttempts): $localPath");
        if (_initAttempts <= _maxInitAttempts) {
          await Future.delayed(const Duration(seconds: 1));
          if (!mounted) return;
          await _initializeVideo();
          return;
        } else {
          _debugLog(
              "VideoPlayerWidget: Giving up after $_maxInitAttempts attempts – video will show as not initialized.");
          if (mounted) {
            setState(() {
              _hasError = true;
              _errorDescription = 'file not found: $localPath';
            });
          }
          // W17: same reasoning as the open()-failure give-up path above --
          // this creative never played, and nothing previously told the
          // caller at all.
          widget.onLoadFailed?.call('file_missing: ${_fileBaseName(localPath)}');
          return;
        }
      }
      resolvedPath = localPath;
    }

    _debugLog("VideoPlayerWidget: opening path=$resolvedPath");

    _opened = false;
    try {
      _isVideoEnded = false;
      // PlaylistMode.none: play once and let the completed stream fire, so
      // the parent playlist learns the video actually finished instead of
      // racing a separate CMS-duration timer that rarely matches the
      // video's real length (see _isVideoMedia in the parent).
      await _player.setPlaylistMode(PlaylistMode.none);
      await applyConfiguredDecoder(_player);
      await _player.open(Media(resolvedPath), play: false);
      _opened = true;
      await _player.setVolume(widget.volume.clamp(0.0, 1.0) * 100);
      await _player.play();
      await _kioskPause.afterPlay();
      _debugLog("VideoPlayerWidget: Video play() called");
      if (mounted) {
        setState(() {
          _hasError = false;
        });
      }
    } catch (error, stackTrace) {
      _initAttempts++;
      _debugLog(
          "VideoPlayerWidget: ERROR initializing video (attempt $_initAttempts/$_maxInitAttempts): $error\n$stackTrace");
      if (_initAttempts <= _maxInitAttempts) {
        await Future.delayed(const Duration(seconds: 1));
        if (!mounted) return;
        await _initializeVideo();
      } else if (mounted) {
        setState(() {
          _hasError = true;
          _errorDescription = error.toString();
        });
        // W17: every open() attempt failed -- this creative never played at
        // all. Previously nothing told the caller: onVideoEnd was never
        // called from this path either, so an ad slot stuck here silently
        // reported nothing (worse than the original false-'completed' bug --
        // no proof-of-play record at all, not even a failed one).
        widget.onLoadFailed?.call('video_error: ${_failDetail(error)}');
      }
    }
  }

  @override
  void didUpdateWidget(covariant VideoPlayerWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      _initAttempts = 0;
      _initializeVideo();
    } else if (_isVideoEnded) {
      // A single-item zone replays the same media item (same key, same
      // filePath) once it ends -- PlaylistMode.none means playback just
      // stops at the end instead of looping natively.
      _isVideoEnded = false;
      _player.seek(Duration.zero);
      _player.play().then((_) => _kioskPause.afterPlay());
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_hasError) {
      _debugLog(
          "VideoPlayerWidget: Building - Controller not initialized! error=$_errorDescription");
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error, size: 48, color: Colors.red),
            const SizedBox(height: 16),
            const Text("Video not initialized", style: TextStyle(fontSize: 16)),
            Text("File: ${widget.filePath}",
                style: const TextStyle(fontSize: 12)),
            if (_errorDescription != null)
              Text("Error: $_errorDescription",
                  style: const TextStyle(fontSize: 12, color: Colors.red)),
            // On Linux, media_kit plays through the system libmpv; unlike
            // Windows it is NOT bundled with the app, so a machine without
            // it fails every video with a generic initialisation error that
            // names nothing actionable. Saying which package is missing
            // turns "video not initialized" into something the person at
            // the screen can actually fix.
            if (Platform.isLinux) ...[
              const SizedBox(height: 12),
              const Text(
                "On Linux this usually means libmpv is not installed.",
                style: TextStyle(fontSize: 12),
              ),
              const Text(
                "Install it with:  sudo apt install libmpv2 mpv",
                style: TextStyle(fontSize: 12, color: Colors.blueGrey),
              ),
              const Text(
                "(older distributions: sudo apt install libmpv1 mpv)",
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
          ],
        ),
      );
    }

    // fit: BoxFit.fill to match ImageWidget. media_kit's Video defaults to
    // BoxFit.contain, which letterboxes a video whose shape differs from its
    // zone -- leaving bars inside an area the campaign was authored to fill,
    // and making video behave differently from the images beside it in the
    // same composition.
    return Video(
      controller: _videoController,
      controls: NoVideoControls,
      fit: BoxFit.fill,
    );
  }

  @override
  void dispose() {
    // Cancel only this widget instance's subscriptions -- the player/
    // controller themselves are owned by the parent VideoPlaylistWidget and
    // outlive this widget (it gets recreated per media item via its key).
    _completedSub?.cancel();
    _errorSub?.cancel();
    _positionSub?.cancel();
    _kioskPause.dispose();
    super.dispose();
  }
}

/// Campaign imagery, drawn to fill its zone exactly.
///
/// BoxFit.fill, not .cover. Cover keeps the image's proportions and crops
/// whatever overflows, which is what cut the edges off nested-campaign
/// content: a zone whose shape differs from the image's silently lost the
/// top and bottom, or the sides.
///
/// Filling trades that for distortion when the two shapes differ, which is
/// the deliberate choice here -- a published design is expected to occupy
/// its whole zone, and losing part of it outright is worse than showing all
/// of it slightly stretched. .contain would avoid both but letterboxes,
/// leaving bars inside a zone that was authored to be full.
class ImageWidget extends StatelessWidget {
  final String filePath;
  final VoidCallback onImageEnd;

  final String transitionType;
  // W17: fired when the image fails to decode/load at all, distinct from
  // onImageEnd (which only ever meant "the display duration elapsed").
  // Optional -- only ad slots (campaign_view.dart's _buildMediaWidget) care;
  // _sendAdProofOfPlay itself is guarded against being called more than
  // once per ad session, so this can be called unconditionally from
  // errorBuilder even if that builder runs more than once.
  /// The item could not be shown: `<code>: <detail>` (proof of play).
  final void Function(String reason)? onLoadFailed;

  const ImageWidget({
    super.key,
    required this.filePath,
    required this.onImageEnd,
    required this.transitionType,
    this.onLoadFailed,
  });

  bool get _isNetworkUrl =>
      filePath.startsWith('http://') || filePath.startsWith('https://');

  bool get _isDataUri => filePath.startsWith('data:image');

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
        errorBuilder: (_, error, ___) {
          onLoadFailed?.call('image_load_failed: embedded image');
          return const Center(
            child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
          );
        },
      );
    } else if (_isNetworkUrl) {
      imageChild = Image.network(
        filePath,
        fit: BoxFit.fill,
        height: MediaQuery.sizeOf(context).height,
        width: MediaQuery.sizeOf(context).width,
        errorBuilder: (_, error, ___) {
          onLoadFailed?.call('image_load_failed: ${_fileBaseName(filePath)}');
          return const Center(
            child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
          );
        },
      );
    } else {
      imageChild = Image.file(
        File(filePath),
        fit: BoxFit.fill,
        height: MediaQuery.sizeOf(context).height,
        width: MediaQuery.sizeOf(context).width,
        errorBuilder: (_, error, ___) {
          onLoadFailed?.call('image_load_failed: ${_fileBaseName(filePath)}');
          return const Center(
            child: Icon(Icons.broken_image, size: 48, color: Colors.grey),
          );
        },
      );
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
      // BoxFit.fill, not .contain -- the zone box (widget.svgContent's
      // parent SizedBox.expand) already comes from the composition editor's
      // own width/height for this object, so the shape should exactly fill
      // it. .contain preserves the SVG's own internal aspect ratio, which
      // can letterbox the shape smaller than its declared zone whenever the
      // backend's generated SVG doesn't have precisely the same proportions
      // -- that's what "not exact size" looked like.
      return SizedBox.expand(
        child: SvgPicture.string(
          widget.svgContent,
          fit: BoxFit.fill,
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

/// Renders sticker SVG via [HtmlWidget] (settings.html or fetched SVG as data-URI img).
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
      return (url: '$apiOrigin${widget.svgUrl}', path: null);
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
        child: HtmlWidget(_wrapHtml(presetHtml)),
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
            return HtmlWidget(raw);
          }
          if (raw.contains('<svg')) {
            return _buildStickerSvgContent(
              _normalizeSvgForParser(raw),
              transition: widget.transitionType,
              onEnd: widget.onSvgEnd,
              key: ValueKey('sticker_html_${widget.svgUrl}'),
            );
          }
          return HtmlWidget(_svgToHtmlImg(raw));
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
      return (url: '$apiOrigin${widget.svgUrl}', path: null);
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
  // Fired once the page actually finishes loading (onLoadStop) -- lets
  // callers (the prefetch layers, and _CampaignViewState's readiness gate)
  // know this specific web app is now safe to show without a blank/white
  // flash. Optional since most call sites (e.g. the same-zone prefetch,
  // which doesn't gate anything itself) don't need it.
  final VoidCallback? onPageReady;

  /// What a web app page is playing as, for its `signage.playbackInfo()`
  /// (APP_SDK_CONTRACT.md). Changes when the same app plays again.
  final AppPlayback Function()? playback;

  /// The page asked to end its item (`signage.stopThisItem`).
  final void Function(int delayMs, bool stopParent)? onStopThisItem;

  const WBViewWidget({
    Key? key,
    required this.media,
    required this.onMediaEnd,
    this.onPageReady,
    this.playback,
    this.onStopThisItem,
  }) : super(key: key);

  @override
  State<WBViewWidget> createState() => _WBViewWidgetState();
}

/// Counts the page's animation frames; answers "<frames>|<visibility>".
const _webFrameProbe = "(function(){var w=window;if(!w.__sgxFrames){w.__sgxFrames=1;"
    "var t=function(){w.__sgxFrames++;w.requestAnimationFrame(t);};"
    "w.requestAnimationFrame(t);}return w.__sgxFrames+'|'+document.visibilityState;})()";
const _webStallRestartKey = 'windows_web_stall_restart_at';
const _webStallRebootKey = 'windows_web_stall_reboot_at';

class _WBViewWidgetState extends State<WBViewWidget> {
  InAppWebViewController? _webViewController;
  double progress = 0;

  // Recovery, ported from the Linux player (Android does the same):
  // - a page that fails to load is retried (5 s, then backing off to 60 s);
  // - a loaded page that freezes (stops answering, or stops drawing while
  //   visible) is reloaded, then the player restarts, then at most one
  //   reboot every 6 hours (WebStallPolicy). The lines it logs are the ones
  //   the CMS screen-health alerts read ("content froze").
  // Both used to be missing: a failed or frozen web app stayed blank or
  // stuck until the next publish.
  final WebPageRetry _retry = WebPageRetry();
  final WebStallPolicy _stall = WebStallPolicy();
  Timer? _retryTimer;
  Timer? _stallTimer;
  bool _failed = false;
  bool _probing = false;
  bool _escalating = false;
  bool _probeWorks = false;
  String? _targetUrl;

  // The web app SDK host for this page (web app pages only).
  AppSdkHost? _sdkHost;
  ({double width, double height})? _zoneSize;
  bool _visible = true;
  DateTime? _lastPlayStart;

  bool get _isWebAppPage => webAppInstanceIdOf(_resolveTarget()) != null;

  AppPlayback _currentPlayback() =>
      widget.playback?.call() ?? AppPlayback(startedAt: _createdAt);

  void _attachSdk(InAppWebViewController controller) {
    final instanceId = webAppInstanceIdOf(_resolveTarget());
    if (instanceId == null || _sdkHost != null) return;
    final host = AppSdkHost(
      instanceId: instanceId,
      evaluate: (js) {
        if (!mounted) return;
        unawaited(controller.evaluateJavascript(source: js).catchError((_) => null));
      },
      playback: _currentPlayback,
      size: () => _zoneSize,
      visible: () => _visible,
      stopThisItem: (delayMs, stopParent) =>
          widget.onStopThisItem?.call(delayMs, stopParent),
    );
    controller.addJavaScriptHandler(
      handlerName: 'SignageXHost',
      callback: (args) {
        AppSdkController.instance.onPageMessage(host, args.isNotEmpty ? args.first : null);
        return null;
      },
    );
    _sdkHost = host;
    _lastPlayStart = _currentPlayback().startedAt;
    AppSdkController.instance.register(host);
  }

  @override
  void didUpdateWidget(covariant WBViewWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The same app plays again without a reload (back to back, or moved
    // from the off-screen preload into its zone): a new playbackInfo.
    final startedAt = widget.playback?.call().startedAt;
    if (_sdkHost != null && startedAt != null && startedAt != _lastPlayStart) {
      final first = _lastPlayStart == _createdAt || oldWidget.playback == null;
      _lastPlayStart = startedAt;
      if (first) {
        _sdkHost!.sendState({'playbackInfo': AppSdkController.instance.playbackInfo(_sdkHost!)});
      } else {
        _sdkHost!.restart();
      }
    }
  }

  String _resolveTarget() {
    if (widget.media.startsWith('http://') || widget.media.startsWith('https://')) {
      return widget.media;
    } else if (widget.media.startsWith('/')) {
      return '$apiOrigin${widget.media}';
    }
    return 'file://${widget.media}';
  }
  // Timing instrumentation -- neither this widget's own native-control
  // creation time nor the target page's actual load time were logged
  // anywhere before, so a slow/white-screen web app zone gave no way to
  // tell whether the remaining delay was WebView2 control creation (should
  // be fixed by main.dart's app-launch prewarm) or just that specific
  // page's own network+render time (which the player has no control over).
  // Compare against WebViewPrewarmer's own timestamps in the same log.
  final DateTime _createdAt = DateTime.now();

  @override
  void initState() {
    super.initState();
    _debugLog(
        'WBViewWidget created for ${widget.media} at $_createdAt');
    _stall.reset(DateTime.now());
    _retryTimer = Timer.periodic(const Duration(seconds: 5), (_) => _retryFailedPage());
    _stallTimer = Timer.periodic(const Duration(seconds: 10), (_) => _checkFrozen());
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _stallTimer?.cancel();
    final host = _sdkHost;
    if (host != null) AppSdkController.instance.unregister(host);
    _webViewController?.dispose();
    super.dispose();
  }

  void _report(String message, String type) {
    try {
      Provider.of<MqttViewModel>(context, listen: false).reportPlayerLog(message, type);
    } catch (_) {}
  }

  Future<void> _retryFailedPage() async {
    final controller = _webViewController;
    final url = _targetUrl;
    if (!mounted || controller == null || url == null || !_failed) return;
    final now = DateTime.now();
    if (!_retry.shouldRetry(now)) return;
    _retry.attempted(now);
    _debugLog('WBViewWidget retrying a page that failed to load: $url');
    try {
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri.uri(Uri.parse(url))));
    } catch (e) {
      _debugLog('WBViewWidget retry unavailable: $e');
    }
  }

  Future<void> _checkFrozen() async {
    final controller = _webViewController;
    // A page that failed to load is the retry's job, not a freeze. A web app
    // hidden under a kiosk is allowed to stand still.
    if (!mounted || controller == null || _failed || _probing || _escalating) return;
    if (KioskCampaignService.instance.showing) {
      _stall.reset(DateTime.now());
      return;
    }
    _probing = true;
    try {
      String? frames;
      var visible = true;
      try {
        final answer = await controller
            .evaluateJavascript(source: _webFrameProbe)
            .timeout(const Duration(seconds: 5));
        final text = answer?.toString() ?? '';
        if (text.contains('|')) {
          final parts = text.split('|');
          frames = parts.first;
          visible = parts.last != 'hidden';
        }
      } catch (_) {
        // No answer in time: the page is hung.
      }
      if (!mounted) return;
      if (frames != null) _probeWorks = true;
      // A page the probe never reached (still loading, or a viewer that does
      // not run scripts) must never look frozen.
      if (!_probeWorks) return;
      final wasRecovering = _stall.recovering;
      final prefs = await SharedPreferences.getInstance();
      DateTime? readTime(String key) {
        final v = prefs.getInt(key);
        return v == null ? null : DateTime.fromMillisecondsSinceEpoch(v);
      }

      final action = _stall.sample(
        now: DateTime.now(),
        frames: frames,
        visible: visible,
        lastRestart: readTime(_webStallRestartKey),
        lastReboot: readTime(_webStallRebootKey),
      );
      if (wasRecovering && !_stall.recovering) {
        _report('Screen content is moving again after an automatic reload', 'info');
      }
      await _actOnStall(action, prefs);
    } finally {
      _probing = false;
    }
  }

  Future<void> _actOnStall(WebStallAction action, SharedPreferences prefs) async {
    switch (action) {
      case WebStallAction.none:
        return;
      case WebStallAction.reload:
        _report('Screen content froze; reloading the page automatically', 'warning');
        final url = _targetUrl;
        if (url == null) return;
        try {
          await _webViewController?.loadUrl(
              urlRequest: URLRequest(url: WebUri.uri(Uri.parse(url))));
        } catch (e) {
          _debugLog('WBViewWidget reload unavailable: $e');
        }
        return;
      case WebStallAction.restartPlayer:
      case WebStallAction.reboot:
        _escalating = true;
        final reboot = action == WebStallAction.reboot;
        await prefs.setInt(reboot ? _webStallRebootKey : _webStallRestartKey,
            DateTime.now().millisecondsSinceEpoch);
        _report(
            reboot
                ? 'Screen content froze again after a restart; rebooting the screen'
                : 'Screen content froze again after a reload; restarting the player',
            'error');
        if (!mounted) return;
        if (reboot) {
          await Provider.of<MqttViewModel>(context, listen: false).rebootForFrozenContent();
          return;
        }
        // A fresh widget tree: every WebView2 is recreated.
        Phoenix.rebirth(context);
    }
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
    } else if (widget.media.startsWith('/')) {
      targetUrl = '$apiOrigin${widget.media}';
    } else {
      targetUrl = 'file://${widget.media}';
    }
    _targetUrl = targetUrl;

    // Off screen while preloading (an Offstage ancestor), on screen in a
    // zone: the SDK's `visible`, so apps start their timers when they appear.
    final offstage =
        context.findAncestorWidgetOfExactType<Offstage>()?.offstage ?? false;
    if (_visible == offstage) {
      _visible = !offstage;
      final host = _sdkHost;
      if (host != null) {
        WidgetsBinding.instance.addPostFrameCallback(
            (_) => host.sendState({'visible': _visible}));
      }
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
            child: LayoutBuilder(builder: (context, constraints) {
              // The zone size the SDK reports (and `sizechanged` on change).
              if (constraints.hasBoundedWidth && constraints.hasBoundedHeight) {
                final size = (width: constraints.maxWidth, height: constraints.maxHeight);
                if (_zoneSize != size) {
                  final changed = _zoneSize != null;
                  _zoneSize = size;
                  final host = _sdkHost;
                  if (changed && host != null) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => host.sendState({
                          'size': {'width': size.width.round(), 'height': size.height.round()}
                        }));
                  }
                }
              }
              return InAppWebView(
              key: ValueKey('wbview_${widget.media}'),
              initialUrlRequest:
                  URLRequest(url: WebUri.uri(Uri.parse(targetUrl))),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
              ),
              // Web app pages get the SignageXHost bridge for the SDK.
              initialUserScripts: _isWebAppPage
                  ? UnmodifiableListView([
                      UserScript(
                        source: appSdkHostShim,
                        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                      ),
                    ])
                  : null,
              onWebViewCreated: (InAppWebViewController controller) {
                _webViewController = controller;
                _attachSdk(controller);
                _debugLog(
                    'WBViewWidget native control created after ${DateTime.now().difference(_createdAt).inMilliseconds}ms (${widget.media})');
              },
              onLoadStart: (controller, url) {
                _debugLog(
                    'WBViewWidget navigation started after ${DateTime.now().difference(_createdAt).inMilliseconds}ms: $url');
              },
              onProgressChanged: (controller, newProgress) {
                if (!mounted) return;
                setState(() {
                  progress = newProgress / 100.0;
                });
              },
              onLoadStop: (controller, url) {
                widget.onPageReady?.call();
                if (!mounted) return;
                if (_failed) _report('Web page recovered', 'info');
                _failed = false;
                _retry.recovered();
                if (!_stall.recovering) _stall.reset(DateTime.now());
                _debugLog(
                    'WBViewWidget page finished loading after ${DateTime.now().difference(_createdAt).inMilliseconds}ms: $url');
                setState(() {
                  progress = 1.0;
                });
              },
              onReceivedError: (controller, request, error) {
                _debugLog(
                    'WBViewWidget load error after ${DateTime.now().difference(_createdAt).inMilliseconds}ms: ${error.description} (${request.url})');
                // Only the page itself failing (not one of its images or
                // scripts) is retried.
                if (request.isForMainFrame != false && !_failed) {
                  _failed = true;
                  _report('Web page connection failed; automatic retry active', 'warning');
                }
              },
              onReceivedHttpError: (controller, request, errorResponse) {
                _debugLog(
                    'WBViewWidget HTTP error after ${DateTime.now().difference(_createdAt).inMilliseconds}ms: ${errorResponse.statusCode} (${request.url})');
              },
            );
            }),
          ),
        ],
      ),
    );
  }
}
