# Linux browser responsiveness recovery

Status: v97 passed full x64 CI, the live injected JavaScript freeze test, and the static-content check, and was subsequently published to the production feed on explicit user approval. A separate, already-running managed update installed v98 on the pilot during that publication; the campaign remained unpaused and no device control commands were sent by the publication task. See [the pilot test report](LINUX-PILOT-v97-FREEZE-RECOVERY-2026-11-23.md) and [production follow-up](LINUX-PRODUCTION-v97-2026-11-23.md) for the distinct build identities and timeline. Existing unrelated working-tree changes were preserved.

## Incident

CapMetro LumApps Pilot (d5c774 / signage-x86-90deff) displayed an unchanged story and stopped progress bar while native news fetches, process health, and CMS connectivity continued. Direct X11 captures confirmed the screen was stationary. Restarting only the player app restored carousel progression. The initiating cause was not conclusively identified.

## Safeguard

`LinuxWebView` now sends one nonce-bearing JavaScript animation-frame probe every 15 seconds. The Linux-only CEF safety override consumes this internal console message, reports script responsiveness separately, calls `Invalidate(PET_VIEW)` and acknowledges paint only after a subsequent native view paint is delivered to the texture publisher. This distinguishes missing script responses from missing native paints in the diagnostic history. It requests an explicit repaint so normal static content does not need to change to pass. There is no screenshot comparison or page-content upload.

The host grants a 60-second initial/load/resume grace period, then requires three missed responses before recovery. First recovery reloads only the affected page. Repeated failures recreate only that browser, using increasing cooldowns capped at 10 minutes. Load completion alone does not reset escalation; five minutes of successful responses does. Old document/browser acknowledgements are ignored. Outstanding native requests are bounded to one per browser and cleared on main-frame navigation and close.

The watchdog pauses while kiosk campaigns cover signage, outside working hours, when Flutter tickers are disabled, or while the application is backgrounded. It does not monitor or restart `LinuxKioskView` or the whole player/OS. Failed network loads continue to use the existing load retry policy. An older native plugin that echoes an unconsumed probe disables this watchdog rather than repeatedly reloading healthy pages.

## Pilot diagnostics

The new `BrowserRecoveryDiagnostics` writes structured startup, unsupported-probe, recovery-request, command-failure and restored-response events. A bounded periodic sample runs every five minutes per web view. Data includes timestamp, build, process ID, player hostname, browser generation, CMS content instance ID when the known URL pattern matches, missed probe counts, last missed stage, script/paint response ages and latency, recovery count, cooldown, and whether monitoring is enabled. Related recovery actions share an incident ID; individual events have distinct IDs.

Events go independently to the existing offline `linux_event_spool` and the rotating local `signagex_debug.log` (`BrowserRecovery` tag). Existing transport sends queued player logs when connected; the queue retains at most 100 total events across all subsystems, while the local logger retains an 8 MB file and one previous file. Transport flushing does not delete local diagnostic history. Disk or transport failures cannot block recovery or the other sink. Credentials, URL user information, query/fragment strings, arbitrary URL paths, page contents and console messages are not included. Browser probe nonces are also excluded.

The v97 pilot now emits these events. Local retention across an app restart and client queue draining were verified. The current CMS drops unknown metadata fields, so a compact context summary is also included in standard log text for backward compatibility. The user chose player-side checks only; server-side CMS receipt has not been independently confirmed.

## Scope and limitations

This detects missing JS/animation-frame/native-paint responses. It does not prove semantic carousel progress, video decoding progress, or final physical scanout. A live page whose own carousel logic has stopped can still answer; a fault after native texture publication may also escape detection. It is a recovery safeguard, not a confirmed repair of the initiating incident. No new CMS playback-state field or status UI was added. Whole-process restart escalation is intentionally outside this change.

## Validation performed

- Flutter 3.27.4 / Dart 3.6.2 with dependencies resolved using `linux/packaging/pubspec.lock` and `flutter pub get --enforce-lockfile`.
- Fifteen tests passed across `browser_recovery_diagnostics_test.dart`, `browser_recovery_policy_test.dart`, `web_page_retry_test.dart`, and `linux_playback_health_test.dart`. Includes two simulated hours of healthy static-page acknowledgements, three-miss detection, load grace, reload-to-recreate escalation, increasing cooldowns, stale acknowledgements, suspension/resume, stable recovery reset, and script responses without native paints. Diagnostic tests verify offline retention, correlation IDs, metadata, credential/path redaction, independent sinks, retention after transport flush, and five-minute sample throttling.
- Targeted Dart analysis: no errors or warnings; existing/style logging info diagnostics only.
- Extended native page-gate/probe test compiled and passed with ASan/UBSan. Tests independent browser requests, bounded replacement, token validation, one-shot acknowledgement, and navigation/close cleanup.
- `prepare.py` successfully generated overrides from the exact pinned upstream sources; source hash and patch anchor checks remain enforced.
- Two existing CEF load-event packaging tests passed. `git diff --check` passed.
- The x64 Linux package build, full CI checks and CI package-install verification passed for v97. Live fault injection verified automatic browser recreation restored responses before the bounded fault expired. A two-minute healthy static-page check passed without false recovery.

## Required lab acceptance before release

1. Build the complete Linux package through the existing x64/arm64 workflows, including the generated native override; run the normal release checks.
2. Install on the lab player only. Verify a static page answers continuously without reload and the LumApps carousel completes full cycles.
3. Deliberately hang the renderer in a disposable test campaign; verify three missed responses produce a page reload, then browser recreation if the fault persists.
4. Stop native paints separately while JS remains responsive; verify missing paint acknowledgement triggers recovery.
5. Confirm cooldowns and stale callback handling during reload, URL changes, campaign transitions, unmount and browser recreation.
6. Activate a kiosk session and confirm background signage is not recovered while covered. Check off-hours and background/resume behavior.
7. Verify diagnostic events reach the CMS, then soak overnight. If the original display freeze recurs while the probes still succeed, instrument the Flutter texture-consumption/presentation path and application-specific progress rather than treating the watchdog as a complete fix.

The native header test is included in the existing CI page-frame-gate test target. The completed pilot checks and still-unperformed GPU/presentation, ARM64, live kiosk and overnight checks are distinguished in the pilot report. Immediate production publication was subsequently authorized and performed as recorded in the production follow-up.
