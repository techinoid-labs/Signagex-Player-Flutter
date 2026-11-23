# CapMetro Linux pilot v97 — freeze recovery verification

Result at the end of pilot testing: v97 installed on the approved pilot. Controlled freeze and static-content checks passed. Normal LumApps playback was restored. The pilot-testing phase did not publish a release. Subsequent explicitly approved production publication, and a separate v98 update observed on the pilot, are recorded in [the production follow-up](LINUX-PRODUCTION-v97-2026-11-23.md).

## Build and deployment identity

| Field | Verified value |
| --- | --- |
| Pilot | CapMetro LumApps Pilot / d5c774 |
| Host | signage-x86-90deff |
| Package | signagex-player, version 97, amd64 |
| Build branch | pilot/linux-browser-recovery-20261123 |
| Built commit | 16150ce00d98e926de031253d409a5551fb4923b |
| CI run | https://github.com/techinoid-labs/Signagex-Player-Flutter/actions/runs/45230827484 |
| Package SHA-256 | 1d7186113acc1afd63be9e51db41592a92003541476300dda031db9af5e4241c |
| Previous build / rollback | v95; verified package and exact installed bundle retained privately on the pilot |

The full CI test and package jobs passed, including the Flutter tests, 100 packaging/helper tests, native sanitizer checks, and package installation/library resolution. The staging publishing job was skipped because this was a feature-branch build. The candidate includes the scoped CapMetro attribute transport required by the existing working copy.

## Controlled JavaScript freeze

A temporary localhost-only browser debugging session targeted exactly the existing CapMetro visible web app. A scheduled JavaScript busy loop blocked its renderer for up to 180 seconds. No CMS campaign pause state or published content was changed.

All times below are UTC on 23 November 2026 (subtract six hours for CST).

| Observation | Time |
| --- | --- |
| Fault scheduled | 18:02:28.154 |
| Watchdog requested reload | 18:03:25.714 |
| Reload did not restore responses; browser recreation requested | 18:05:05.714 |
| New browser created | 18:05:05.840 |
| Script and native paint responses confirmed | 18:05:10.759 |

Detection took approximately 58 seconds. Restored responsiveness took approximately 2 minutes 43 seconds, before the injected loop's own three-minute timeout. Browser generation changed from 1 to 2. The main player PID remained 62180 throughout fault detection and recovery: the watchdog did not restart the whole app or OS.

The local diagnostic events recorded `script_or_renderer` as the missing stage and shared one incident ID across reload, recreation, readiness and restored responses. This proves recovery for the injected JavaScript stall, not the initiating cause of the earlier unexplained display freeze.

## Static-content and final playback checks

- A temporary static document remained present for all twelve ten-second observations, without a false watchdog reload. The test then restored LumApps automatically.
- The native LumApps helper continued returning fresh snapshots with 50 stories and 25 images.
- The temporary debugging override was removed and the application was intentionally restarted once to return to its normal launch configuration. This cleanup restart is separate from automatic fault recovery.
- The debug listener on port 9222 was confirmed closed, and the temporary Mac loopback SSH tunnel was closed.
- The normal v97 process was healthy after cleanup, with PID 63969.
- Read-only inspection found one campaign with `is_paused: false`.
- Five physical X11 screen captures over approximately 61 seconds all differed. Visual inspection of the first and final frames confirmed different news headlines and advancing progress, not just a changing remote-view badge.
- Further disruptive testing was stopped at the user's request; the pilot campaign was left running.

## Diagnostic retention

Player-side logs contain startup, periodic health, reload, recreation and restored-response events with build, host, browser generation, content ID and response timing. They persisted across the intentional cleanup restart. The offline event queue was observed draining to zero while connected.

The current CMS discards unknown browser metadata fields, so the candidate also preserves a compact diagnostic summary in standard log text. Full structured events remain in the rotating local `signagex_debug.log` under the `BrowserRecovery` tag. Credentials, raw page contents, query strings and probe nonces are not included.

The user explicitly chose player-side log verification only. Server-side CMS receipt was not independently confirmed and must not be inferred from an empty client queue.

## Release scope and remaining validation

Production stayed on v95 with SHA-256 `39d48d35b8d8d0f3e3280a563235ec413c241bd2ecf4f34571fb5fa5ca500e15`. Staging stayed on version 95 with SHA-256 `f3d921cd21704db8a75f6b4baf872e53874a5a4c9a71ecb1cbd26928653914b1`. Both feeds were compared before and after testing and were unchanged.

The pilot is suitable for continued normal campaign observation. Overnight stability testing has not been completed. Missing-paint-only/GPU/presentation faults, an ARM64 package, and live kiosk/payment-session guard behavior were not exercised on this player. A renderer that remains responsive while its own application logic stops advancing, or a fault after native texture publication, can still escape this watchdog.

Production was held at the end of these pilot checks. The stricter promoter in the `linux` branch requires a successful push build of that branch. The existing operational promoter in the repository's `windows` ref subsequently published the exact tested v97 artifact after explicit user authorization; see the production follow-up for workflow provenance and the separate pilot update timeline.

Private on-device backup/evidence: `/var/lib/signagex-player/pilot-browser-recovery-20261123/`. Verified packages are under the administrator's private `pilot-packages` directory. Local workspace evidence is under `output/incidents/`: `pilot-browser-v97-evidence.jsonl`, `pilot-v97-static-test.jsonl`, feed baseline/after JSON, and final screen captures. Images and raw runtime evidence were not committed to the source branch.
