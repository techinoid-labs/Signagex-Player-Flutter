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

## Not done yet (Windows still behind Android)

| Gap | Effect | Notes |
|---|---|---|
| Plugin runtime (catalogue plugins such as Weather) | Plugins assigned in the CMS do not run on Windows, so they never set attributes. Attributes set by hand in the CMS do work. | Android runs them in a hidden WebView with the `SignageXPlugin` bridge. Windows would need a headless WebView2. |
| Web app SDK host (`window.signage` calls to the player) | `playbackInfo()`, `triggerInteractivity`, `setAttributes` and the like get no answer from the player. The page itself still runs. | Linux lacks this too. Android has it (`AppSdkController`). |
| Data feed row cycling in compositions (`rowMode: "all"`) | The backend sends the current value, so bound text shows live data. It does not step through rows on screen. | Android and Linux cycle. |

None of these needs a backend or CMS change.

## Tests

- **Automated:** `flutter test` with Flutter 3.47.4 (the CI pin) gives **150 passed**, against 104 before. The new tests are in `test/windows_parity_test.dart`, `test/content_pop_test.dart`, `test/web_stall_policy_test.dart` and `test/web_page_retry_test.dart`.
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
