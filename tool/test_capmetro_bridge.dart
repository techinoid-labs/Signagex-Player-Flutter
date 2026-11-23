import 'dart:convert';

import '../lib/services/capmetro_attribute_bridge.dart';
import '../lib/services/player_attributes.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

void main() {
  const url =
      'https://api.signagex.ai/v1/web-app-instance-offline/11111111-1111-1111-1111-111111111111?v=1';
  check(CapmetroAttributeBridge.trusted(url), 'trusted instance');
  for (final bad in [
    'https://evil.example/v1/web-app-instance-offline/11111111-1111-1111-1111-111111111111',
    'http://api.signagex.ai/v1/web-app-instance-offline/11111111-1111-1111-1111-111111111111',
    'https://api.signagex.ai/login',
    'https://x@api.signagex.ai/v1/web-app-instance-offline/11111111-1111-1111-1111-111111111111',
  ]) {
    check(!CapmetroAttributeBridge.trusted(bad), 'reject $bad');
    check(
      CapmetroAttributeBridge.visibleScript(bad).isEmpty,
      'no data for bad URL',
    );
  }
  final now = DateTime.now();
  PlayerAttributes.instance.values['other_private_value'] = AttrValue(
    'hidden',
    now,
    'manual',
  );
  PlayerAttributes.instance.values['capmetro_lumapps_manifest'] = AttrValue(
    'test',
    now,
    'source',
  );
  final data = jsonDecode(CapmetroAttributeBridge.snapshot()) as Map;
  check(
    data.length == 1 && data['capmetro_lumapps_manifest'] == 'test',
    'prefix only',
  );
  check(
    CapmetroAttributeBridge.visibleScript(url)
        .contains("document.readyState!=='complete'"),
    'wait for page listeners',
  );
  check(
    CapmetroAttributeBridge.visibleScript(url).contains('location.href!=='),
    'reject redirects',
  );
  check(
    CapmetroAttributeBridge.pluginScript(url)
        .contains('"https://api.signagex.ai"'),
    'target origin constrained',
  );
  print(
    'PASS: trusted-origin/path gating, redirect guard, readiness and CapMetro-only attributes',
  );
}
