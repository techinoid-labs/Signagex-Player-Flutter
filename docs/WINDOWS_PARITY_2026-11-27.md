# Windows player: parity with Android and Linux (2026-11-27)

Branch `feat/windows-parity`, made from `origin/windows` (PR #67, kiosk campaigns). It is local only and has not been pushed.

Windows and Linux split on 2026-06-15 and have been developed separately since, so nothing could be merged across. Each fix below was ported by hand, following Android (the reference) and the backend contracts in `signageX-backend/docs`.

## What changed

### Layout and rotation

- **Portrait layouts on landscape screens, and the reverse.**
  - The bug: zones were scaled from `resolution`, which is landscape-shaped for every preset layout. They sat to one side and their lower half was cut off.
  - Now: they scale from the layout's `canvas`, then fall back to `resolution`, then grow to the furthest zone edge. These are the same rules as Android's `ZoneCanvas` (`lib/utils/zone_canvas.dart`).
- **Nested campaigns** use their own `canvas`, so they keep their shape at any depth.
- **CMS screen rotation.**
  - The bug: the player turned the picture, but laid out the zones for the unrotated window, so content ran off every 90° and 270° screen.
  - Now: zones are laid out in the space the player is actually given, and they lay out again when the rotation changes.
  - Touch regions are mapped in the rotated space too.
- **A campaign holding a composition** no longer loses its canvas and device tags.

Scaling stays as Windows already did it: one even scale with bars, so circles stay round. Android and Linux stretch to fill the screen. The difference only shows when a layout's shape differs from the screen's.

### Rules

| Rule | Before | Now (as Android, and as the backend writes rules) |
|---|---|---|
| "Don't play when" (`logic_operator: NOT`) | read as a normal rule, so it played the opposite way | negated |
| Date "on" | on or after the date | one of the listed days |
| Date "not on" | only the first date blocked ("don't play between A and B" blocked only A) | none of the listed days |
| Date "is after" | included the day itself | strictly after |
| `always_play` off with no rules | skipped as not scheduled | plays |
| Device Attribute | always passed | evaluated against the attributes set in the CMS (`{code}/attrs` and the pairing response). Attributes are kept across restarts and cleared on unpair. |

### Playback

- **`remove_campaign` / `remove_playlist`** no longer blank the screen. The backend sends them right after the new `publish_campaign`, for example when a screen leaves a group. The screen acknowledges them and asks for its current content (`request_playback`).
- **An unchanged re-send** (on every reconnect, or in answer to `request_playback`) is acknowledged without restarting playback. It used to blink and restart every zone.
- **On-demand content** stays out of the loop until `play_on_demand`. It then plays for its loops (or until midnight when repeat is 0) and stops on `stop_on_demand`. It used to play in the normal loop.
- **`now_playing`** is sent for the CMS Playing Loop, and the last report is re-sent on `request_now_playing`.
- **Ad hourly cap.** `ad_slot.schedule.rules[].plays_per_hour` is applied per clock hour and spread over the hour, as on Android. It used to be ignored, so a capped ad played on every loop.
- **Web apps:**
  - A page that fails to load is retried (after 5 seconds, then backing off to 60 seconds).
  - A frozen page is reloaded. If it freezes again, the player restarts. A reboot is the last resort, at most once every 6 hours.
  - It logs "Screen content froze…" and "…moving again…", the lines the CMS screen-health alert ("content froze") reads.
- **Content update interval** (Player Configuration → Connectivity) asks for the content again on that interval.

### Reporting

- **Content proof of play** (`lib/services/content_pop.dart`), as `PLAYER_PROOF_OF_PLAY_CONTRACT.md` describes. Windows used to report ads only, so Windows screens were missing from content reports.
  - **What counts:** every image and video with an `item_id`. A play is `completed` when shown for 90% of its time or more, `partial` when cut short, and `failed` when it could not load. A single-item zone counts one play per duration.
  - **Queue:** plays wait in the app data folder (`content_proof_of_play_queue.json`), which survives restarts and updates. Entries older than 30 days are dropped.
  - **Sending:** over REST every 5 minutes, at 200 entries and on reconnect, with a `client_event_id` per entry and the contract's handling of each response.

### Web apps, plugins and data feeds (second round)

- **Web app SDK host** (`lib/services/app_sdk.dart`), as `APP_SDK_CONTRACT.md` describes. Web apps on Windows used to run standalone.
  - **The bridge:** a small script defines `SignageXHost.postMessage` in web app pages only (`/v1/web-app-instance-offline/...`). The page's SDK sends `hello` through it, and the player answers with `welcome`.
  - **What `welcome` carries:** the screen, its tags and attributes; the campaign, its tags and duration; the zone size; and `visible`. `visible` is false while the page preloads off screen, and true once it is in its zone.
  - **Updates the player sends:** `restart` when the same app plays again, a size change, and attribute changes.
  - **Calls the player handles:**
    - `stopThisItem` (at most once per playback) and `stopCurrentCampaign`;
    - `sendEvent`, published as MQTT `app_event`: validated, at most 200 an hour, and queued while offline;
    - `log` and `getGeoLocation`;
    - `triggerInteractivity`, which runs the local API triggers;
    - `setPlayerAttributes`, which stores the values, sends them to the other open apps, and reports `player_attributes` upstream (merged for 5 seconds).
- **Plugins** (`lib/services/plugins.dart`), as `PLAYER_PLUGIN_CONTRACT.md` describes. Plugins assigned in the CMS used to do nothing on Windows.
  - **How they run:** each plugin in `{code}/plugins` runs in a hidden WebView2 page with the `SignageXPlugin` bridge (`setAttributes`, `getLocation`, `log`).
  - **Lifecycle:** new plugins start, removed ones stop, and a changed `version` reloads. Every plugin page is also reloaded once a day.
  - **Where values go:** the attribute store, so Device Attribute rules use them. They are also reported upstream and shared with web apps.
  - **Unpair** stops every plugin.
- **Device Attribute rules now follow Android exactly:**
  - text compares case-sensitively;
  - numbers compare as numbers, so "21.5" equals 21.5;
  - with no value stored, only "empty" matches.
- **Local API (triggers):**
  - It now listens on **127.0.0.1:5544**, as the CMS documents and Android does. It used to listen on port 5757 on every network interface.
  - Port 5757 still works, on 127.0.0.1 only, for existing local scripts.
  - A value now also matches as a regular expression, as the CMS describes.
- **Data feeds in compositions:** text and images bound to a feed cycle through the feed's rows (all rows, matching rows, or a fixed row; by step and interval) and refresh every 60 seconds. This was ported from Linux, which follows Android.

### Audit against what was verified on Android (third round)

The payloads the backend sends for the cases tested on Android were fed to the Windows parser (`test/windows_payload_test.dart`):
- items inside a playlist with device-tag rules;
- a web app, a composition and a nested campaign inside a playlist;
- the same playlist placed in a campaign zone.

Two bugs came out of it, both fixed:

- **A composition inside a playlist or a campaign zone also played on its own.** It was added to the screen's main loop and shown full screen between campaigns. Now only compositions the backend lists separately are added; a nested one plays only where it was placed. **Linux has the same bug** (`_appendMissingStandaloneCompositions` in `compaign_model.dart` is given every composition found). That fix belongs on the Linux branch.
- **Rebuilt items lost the newer fields.** Items rebuilt while compositions were merged in kept only their basic fields, dropping `canvas`, `item_id`, the ad rules and the feed binding. `MediaItem.copyWith` now keeps everything.

### End-to-end run on a Windows PC (local backend and CMS, test tenant)

**What passed:**
- media types, every rule kind and device tags (same results as Android);
- portrait and nested layouts;
- CMS rotation while playing;
- web apps, with the SDK welcome;
- a nested campaign and a composition inside a playlist;
- local API (5544, and 5757 on loopback) and Run now;
- kiosk campaign;
- Weather plugin values reaching the CMS;
- `remove_campaign` without blanking;
- unchanged re-sends without a restart;
- proof of play stored for content reports.

Three Windows bugs found and fixed in the run:
- **Nested campaigns restarted every few seconds.** A zone restarted whenever its item list was a new object, and nested zones get a new list on every rebuild. Items are now compared by content. **Linux has the same bug** (`campaign_view.dart`, `oldWidget.mediaItems != widget.mediaItems`).
- **Plugins couldn't start.** WebView2 refuses headless pages, and the failed attempt broke every later WebView (web apps, kiosk). Plugins now run in 1x1 WebViews that are never shown.
- **Hard to check on a screen.** The SDK handshake and proof of play now log success, not only failures.

Local test builds: `flutter build windows --release --dart-define=API_ORIGIN=http://localhost:3001 --dart-define=FRONTEND_ORIGIN=http://localhost:3000`. These settings are for local testing only; release builds never set them.

## Still different from Android

- **Scaling:** Windows fits a layout with one even scale and bars. Android and Linux stretch it. Say if Windows should stretch too.
- **Optional SDK methods:** the "later phase" methods (`playbackLoops`, TTS, LEDs, serial, brightness and volume) are not offered. They are not in `methods`, so apps know they are missing.

## Tests

- **Automated:** `flutter test` with Flutter 3.47.4 (the CI pin) gives **164 passed**, against 104 before. The new tests are in `test/windows_parity_test.dart`, `test/windows_sdk_plugins_test.dart`, `test/windows_payload_test.dart`, `test/content_pop_test.dart`, `test/web_stall_policy_test.dart` and `test/web_page_retry_test.dart`.
- **Analyzer:** `dart analyze lib` reports no errors, with the same warning count as before.
- **Device:** this was not tested on a Windows screen. This machine has no Visual Studio C++ build tools.

### On a Windows screen (staging build)

1. A portrait campaign (built-in "default 4") on a landscape screen fills the screen height, centred. A landscape campaign looks as before.
2. Set Screen Rotation to 90° in the CMS. The zones re-fit while playing, without a republish, and touch triggers fire where the regions are drawn.
3. A campaign nested in a zone keeps its shape, including a portrait campaign inside a portrait campaign's zone.
4. Add a "Don't play when Device Tag is lobby" rule, then add and remove the tag on the screen. Content plays only without the tag.
5. Add a "Don't play between today and tomorrow" date rule. The item doesn't play today.
6. Set a Device Attribute on the screen (for example `mode = promo`) and a matching rule on an item. The item follows the attribute.
7. Move the screen into a group and out again. The content changes without a blank screen.
8. Disconnect the network for a minute and reconnect. Playback doesn't restart.
9. Publish content "on demand", then use Run now. It plays for its loops, then the loop resumes. Stop ends it.
10. The CMS Playing Loop shows what is on screen live.
11. Book an ad with 4 plays per hour. It plays about every 15 minutes, not every loop.
12. Play images and videos for 10 minutes, wait 5 minutes, and generate a content report for today. The Windows screen's plays appear.
13. Point a web app at a page that never loads. It retries, and the Events tab shows the retry line.
14. Add the SDK test app (APP_SDK_CONTRACT.md section 12) to a zone. `playbackInfo` shows the screen name and tags and the campaign name and tags. Its zone size and "visible" are right, and `stopThisItem` moves the zone on.
15. Assign a Weather plugin to the screen. Within its refresh time the Plugins tab shows its values, and a Device Attribute rule on `temperature` follows it.
16. A web app calls `signage.setPlayerAttributes({promo: 'on'})`. Another web app on screen sees the change, and the Plugins tab shows it.
17. On the screen itself, run `curl http://127.0.0.1:5544/trigger/<value>`. The matching trigger fires, and the old port 5757 still works locally.
18. Bind a composition text element to a data feed with "all rows", step 1 and 5 s. It cycles through the rows.

## How to release

There are no database changes, no environment variables, and no backend or CMS changes.

1. **Push:**
   ```bash
   git push -u origin feat/windows-parity
   ```
   Then open a PR into `windows`.
2. **CI:** `ci.yml` runs the tests. Merging to `windows` runs `build-windows.yml`, which builds and publishes to the **staging** update feed only.
3. **Test:** use a staging Windows screen and the checklist above.
4. **Release:** run **Promote to production** (`promote-production.yml`, workflow_dispatch) and type `release`. It publishes the exact tested build to the production feed, and Windows screens auto-update from it.
5. **Rollback:** promote the previous build ID with the same workflow.

### Building locally (optional)

You need:
- Visual Studio 2022 with the "Desktop development with C++" workload;
- Windows Developer Mode, so plugins can be symlinked;
- Flutter 3.47.4.

Then run `flutter build windows --release --dart-define=APP_ENV=staging`.
