# Production feed v97 publication — 23 November 2026

The user explicitly requested publishing the exact pilot-tested v97 package without restarting or pausing the pilot. Production was discovered to already serve v98; the user then explicitly approved replacing the production feed with tested v97.

## Verified production artifact

- Version: v97, Linux amd64.
- Source build: https://github.com/techinoid-labs/Signagex-Player-Flutter/actions/runs/45230827484 (successful tests and package jobs).
- Built commit: `16150ce00d98e926de031253d409a5551fb4923b`.
- SHA-256: `1d7186113acc1afd63be9e51db41592a92003541476300dda031db9af5e4241c`.
- Production promotion: https://github.com/techinoid-labs/Signagex-Player-Flutter/actions/runs/45237733292 (success).
- Publication time: 2026-11-23 18:23:26.891 UTC / 12:23:26.891 PM CST.
- Authoritative `api.signagex.ai` Linux feed verified v97 and the exact tested checksum. Public installer HEAD returned HTTP 200 and 143,568,944 bytes. The original downloaded build artifact independently matched the same SHA-256.

Used the existing operational production workflow on the repository's `windows` ref, unchanged—the same workflow used for the preceding v98 release. It promotes an existing build and has no player restart, pause, update or content commands. No release guard, backend configuration, secret, or deployed backend image was changed. The release key was not extracted or printed. A preliminary backend configuration check only reported its channel, port and whether authentication was configured.

The prior production feed was v98 with SHA-256 `a15a241c6ad916054f727242eea3f5955dddedba7fa2bb3edea7c1e19bb8c5a9`. This operation replaced the feed; it did not force already-installed v98 devices to downgrade.

## Separate update observed on the pilot

Read-only checks before this publication found pilot d5c774 on v97, PID 63969, with its campaign unpaused. The post-publication check unexpectedly found v98, PID 66476, also with its campaign unpaused.

The pilot's journal establishes this timeline:

| Event | UTC | CST |
| --- | --- | --- |
| Separate `signagex-managed-update.service` started with `update-player --now v98` and the v98 checksum | 18:21:58.241 | 12:21:58 PM |
| This v97 publication workflow started | 18:22:44 | 12:22:44 PM |
| Production feed published v97 | 18:23:26.891 | 12:23:26 PM |
| Pilot's old process stopped during the already-running v98 update | approximately 18:23:32.885 | approximately 12:23:32 PM |
| Separate v98 managed update completed successfully | 18:23:53.298 | 12:23:53 PM |

The v98 device update had already started before this publication workflow. Its initiator was not established from these checks. This publication task sent no device restart, pause, install or update commands; only read-only SSH checks were made. The running v98 pilot was left untouched, in accordance with the user's no-interruption instruction. Its installed package should not be mistaken for the v97 artifact tested earlier.

The Linux updater installs only a strictly newer Debian version and normalizes the feed's `v` prefix. A feed pointing to v97 does not downgrade an installed v98 or reinstall an equal v97. No forced pilot downgrade was attempted.

Local publication/audit evidence: `output/incidents/production-v97-promotion-20261123.json` in the SignageX workspace. The original v97 pilot fault-test results remain in `LINUX-PILOT-v97-FREEZE-RECOVERY-2026-11-23.md`. Overnight soak testing had not completed when immediate publication was requested.
