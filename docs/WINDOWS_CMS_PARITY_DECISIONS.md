# Windows player: CMS parity decisions (2026-12-02)

Branch `feat/windows-cms-parity`. Source of the gap list: signageX-backend `docs/player-parity-2026-12-01/parity-matrix.md`, section 4.1.

**Rule used where Android and Linux disagree:**
1. The CMS help text and labels decide (signageX-frontend `i18n/locales/en.ts`, `players.configuration.form.*`, and the `settingsForm.ts` comments).
2. The backend contract decides next.
3. Where both are silent, Android decides.

## How settings are applied and reported

- `lib/services/windows_configuration.dart` applies every key the CMS form sends.
  - It persists them to `windows_configuration` in shared preferences.
  - At start it puts back rotation, touch feedback, hidden messages, transitions, safe video, volume and mute.
  - A 30-second tick keeps working hours, scheduled brightness, the volume and brightness timeouts, the scheduled reboot and the download window in force.
- Settings arrive from three places:
  - MQTT `action_setup_player`;
  - the `player/connection` response, both at pairing and on the 60-second status poll, so a save made while the screen was offline is applied;
  - the flat settings echo.
- A revision equal to or older than the stored one is answered without being applied again.
- A new CMS player record (re-pairing or transfer, identified by `data.id`) starts the revision count again.
- `settings_applied` is sent `{action, revision, results{key:{status,message,value}}}` at QoS 1 and is never retained. It reports what was really done:
  - `applied`;
  - `failed`, with the reason;
  - `unsupported`: only `use_html5_webview: true`, because WebView2 is the only web engine;
  - `pending`: off-hours content still downloading. A fresh report follows once it is applied or has failed.
- `capabilities` goes in `player_details` with:
  - per-key supported or unsupported;
  - `brightness_kind`: `backlight` or `software`;
  - `schedule_timezone: device-local`.

## Decisions per setting

| Setting | Decision | Why |
|---|---|---|
| Working schedule (S18) | Android `ScheduleWindow`/`WorkingHours`: Sunday-first days; a range whose end is at or before its start runs past midnight and belongs to its start day; `24:00` is end of day; an unknown mode means black; message or content with nothing to show means black; a custom schedule with no usable range stays open | CMS help ("A range that ends before it starts runs past midnight") + Android |
| Outside hours (S19-S22) | The playback screens, and a kiosk over them, are **replaced** by the off-hours screen. Videos and web pages stop, so nothing plays or counts as a play. Triggers do not fire and a trigger on screen stops. Pairing, stopped and download screens are unaffected | CMS: "Stops playback and shows…". Linux blocks triggers too, Android leaks; the CMS text decides |
| Off-hours content audio | Plays with the device's audio (not muted) | CMS silent; Android plays it with sound |
| display_off (S20) | `SC_MONITORPOWER` (PostMessage broadcast) on every tick while closed, over a black screen; at opening, power on plus a zero mouse nudge | CMS: "others show a black screen". Many HDMI displays ignore the power request |
| Brightness (S14-S16) | WMI backlight where the panel supports it (built-in panels); otherwise software dimming over the whole picture, where 0% keeps 10% of the light. The timeout uses the CMS/Android meaning: a change made on the device returns after N minutes. Only a backlight can be changed outside the player; for software dimming the report says there is nothing to restore | CMS help (Android meaning). Linux's "force 100% after timeout" was not ported |
| volume_timeout (S11) | Android meaning: the endpoint volume is read every minute and the global level is restored N minutes after it drifted | CMS help: "returns to the global level after this many minutes" |
| Reboot (S13) | `Restart-Computer -Force` at the due minute, once per minute (prefs stamp), never within 5 minutes of app start. If Windows refuses, the player app restarts | CMS: "other devices restart the device app" |
| apply_app_updates (S03) | On: the update banner installs silently through the verified, retry-bounded `runInstallerSilently`. The install is held while the download policy forbids downloads. Off: unchanged; the banner still offers a tap | CMS help. Keeping the tap path avoids a regression for screens where someone taps |
| Download policy (S26-S28) | Only new downloads wait. With no restriction (the default) a publish applies at once, exactly as before. With a restriction, a publish whose files are all cached applies at once; one that needs new files is held (persisted, the latest replaces an older one) while the screen keeps playing what it has, then applied when allowed. Data saving also pauses `resource_usage` | CMS: "until then the device keeps playing what it already has" |
| Data saving: logs every 15 minutes | Done. `DataSavingLogBatcher` holds every `player_logs` publish in `MqttClientService.publish` and sends the batch every 15 minutes, as on Android. Up to 300 lines are kept and a batch waits while offline; turning data saving off sends what waited at once | CMS help. One choke point instead of every log call site |
| Content update interval (S24) | Unchanged: it only sends `request_playback`; it never delays a CMS publish | Lead rule |
| Logo (S17) | Downloaded (PNG/JPEG/WebP, at most 2 MB), shown on start-up, pairing, no-content (when "hide messages" is on), stopped and closed screens | CMS logo help |
| hide_no_campaign_messages (S04) | Shows the logo (custom or SignageX) instead of a blank screen | CMS: "Shows only your logo instead of a message" |
| launch_on_boot (S02) | On: this install's sign-in shortcut, or an HKCU Run value. Off: both removed (shortcuts of other installs are left alone) | Installer creates `{userstartup}` |
| safe_video_mode (S07) | libmpv `hwdec=no` set before the next video opens; set back to `auto` only if it was changed | Applies from the next video, so it is reported `applied` |
| disable_transitions (S08) | `normalizeTransitionName` returns `none` | - |
| manual_location (S01/P25) | The picked name and coordinates replace the device's own in location rules. `player_state` still reports the device's own position | CMS: "null = device's own" |
| Default item duration (P15) | 10 s | Backend contract and Android |
| Paused playlist items (P16) | Skipped; if every item is paused the list is kept | Backend sends the playlist paused in that case |
| other_media_volume (P17) | **Not applied** (unchanged behaviour). The backend sends 0 for every item, meaning "not set", so applying it would mute zones. No player applies it | Lead decision |

## MQTT and reporting

- The `{code}/#` subscription is at QoS 1.
- Retained copies of one-shot commands are ignored: reboot, logs, on-demand, run trigger, proof screenshot and the legacy remote v1 commands.
- Every `{code}/player_status` message and the Last Will carry the connection's `session` id. The 30-second `online` beat was already there.
- `player_state {latitude, longitude}` is sent when the device position changes.
- Ad proof of play carries a `client_event_id` (UUID), kept through retries.
- Content proof of play is signed once the screen holds a key, per PLAYER_PROOF_OF_PLAY_V2:
  - The key comes from `POST player/pop-key` and is stored in the app data folder.
  - A 401 keeps the plays and checks the key again.
  - Without a key, plays are sent unsigned as v1.
- Proof screenshots: `capture_proof_screenshot` and `proof_screenshot_schedule`.
  - They use the GDI desktop capture, saved as JPEG of at most 1280 px and 2 MB.
  - They are uploaded to `POST player/screenshot`, signed when there is a key, with 3 attempts.
  - The schedule survives a restart.
- Remote View v2 is the protocol of the Linux adapter, in Dart (pointycastle):
  - The RSA-2048 identity is DPAPI-protected and announced retained on `{code}/remote/v2/hello`.
  - Commands must be signed by the backend key and newer than the stored revision; retained copies are refused.
  - Frames, AES-GCM sealed and RSA signed, go to `{code}/remote` once a second while a lease runs.
  - Receipts and the summary go to `{code}/remote/v2/events`.
  - Input uses SendInput (click, drag, long press, Unicode text, Alt+Left back, front). Restart and reboot need confirmation.
  - A local backend with its own key needs `--dart-define=REMOTE_VIEW_PUBLIC_KEY=<base64 SPKI>`.

## Still not done

- **C17, CMS-triggered OTA.** The backend has no Windows OTA contract, so this needs backend work first. Auto-update through the release feed works.
- ~~Legacy remote v1 handlers~~: **removed 2026-12-03**, as on Android.
  - The player sent an unencrypted JPEG of the whole desktop to `{code}/remote` every 15 s, and every 2 s on `start_remote_view`, from the moment reporting started.
  - The unsigned `click` / `send_text` / `press_*` let anyone on the shared broker drive the PC.
  - The CMS sends none of these: it only joins a v2 session when the screen's `remote/v2/hello` exists, and its live preview uses that session.
  - v2 Back now also steps back inside a kiosk (`WindowsRemoteInput.kioskBack`), which v1 Back did.
