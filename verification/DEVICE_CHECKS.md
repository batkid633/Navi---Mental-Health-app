# Authorized device/release checks

These supplement the automated gate; they are not run against live accounts by
`verification/run.py`. Use synthetic accounts and a dedicated test project. Obtain
explicit authorization before any real account/data access or cloud mutation.

For changes affecting these capabilities, record actual platform/version, actions,
and observed outcomes. Do not include private content, tokens, keys or passphrases.

- Android/iOS: clean start, consent, sign-in/out and account switching; journal
  creation/edit/delete and draft retention with keyboard, navigation and rotation.
- Offline/reconnect: save locally, restart, reconnect and verify retries/deduplication;
  distinguish local-only deletion from remote account deletion and interrupted work.
- Devices: permission denied/revoked, microphone interruption, audio encryption and
  playback/analysis where implemented; BLE disconnect/reconnect; real HealthKit
  availability. Do not claim the unimplemented audio playback UI is verified.
- Recovery: use synthetic device keys to create a kit; update without clearing
  storage; restore on another platform; reject wrong passphrase/account; interrupt
  rotation and retry. Keep a working original device until recovery succeeds.
- Wearables: provider sandbox/test-account connection, callback replay/expiry, token
  refresh, two-account isolation, revoked grant, reconnection and missing credentials.
- Notifications: OS permission, timezone/daylight-saving transitions, local schedule,
  actual push delivery, duplicate suppression and opt-out/account deletion.
- Cloud: validate deployed rules/IAM and authenticated backend; confirm deletion
  failures remain visible and retries complete; test backup/log/research retention
  according to the agreed operational policy, not by assuming all copies vanished.
- Build/release: signed native builds on supported toolchains (iOS requires macOS),
  app/web versions and rules coordinated; no marketing-site deployment by accident.

If access/hardware is unavailable, explicitly mark the affected checks **unrun**.
Do not use production credentials or broaden access to make an automated unit test
stand in for these checks.
