import 'dart:convert';

import 'player_attributes.dart';

/// Read-only CapMetro transport, never credentials. Only trusted SignageX
/// instance pages receive it; arbitrary web content must not receive attributes.
class CapmetroAttributeBridge {
  static const origin = String.fromEnvironment(
    'SIGNAGEX_CAPMETRO_API_ORIGIN',
    defaultValue: 'https://api.signagex.ai',
  );

  static bool trusted(String url) {
    final u = Uri.tryParse(url), base = Uri.tryParse(origin);
    return u != null &&
        base != null &&
        u.scheme == 'https' &&
        u.origin == base.origin &&
        u.userInfo.isEmpty &&
        RegExp(r'^/v1/web-app-instance-offline/[0-9a-fA-F-]{36}/?$')
            .hasMatch(u.path);
  }

  static String snapshot() => jsonEncode({
    for (final entry in PlayerAttributes.instance.values.entries)
      if (entry.key.startsWith('capmetro_lumapps_'))
        entry.key: entry.value.value,
  });

  /// The runtime URL is checked again inside the page so redirected pages never
  /// get the data. Calling repeatedly also recovers from widget/page reloads.
  static String visibleScript(String url) {
    if (!trusted(url)) return '';
    return '''(function(){if(document.readyState!=='complete'||location.href!==${jsonEncode(url)})return;
var data=${snapshot()},raw=JSON.stringify(data);
if(window.__capmetroLastAttrs===raw)return;window.__capmetroLastAttrs=raw;
window.dispatchEvent(new CustomEvent('capmetro-native-attributes',{detail:data}));})();''';
  }

  static String pluginScript(String url) {
    if (!trusted(url)) return '';
    final target = Uri.parse(url).origin;
    return '''(function(){var f=document.querySelector('iframe');
if(!f||f.getAttribute('src')!==${jsonEncode(url)})return;
f.contentWindow.postMessage({source:'signagex-capmetro-host',attrs:${snapshot()}},${jsonEncode(target)});})();''';
  }
}
