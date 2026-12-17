# Changelog

## 0.15.5+19 — release candidate (2026-12-17)

Distinct build for the fixes merged in PR #11 (108629f), which first
shipped in the `latest` APK under the old 0.15.4+18 version. Installs
cleanly over 0.15.4, keeping all chats. **Install over the existing
app — never uninstall first** (chats are local-only).

- BLE permission/Bluetooth-off handling with a recovery path,
  disconnect-mid-transfer cleanup, duplicate-HELLO guard so rapid
  reconnects do not duplicate chats/notifications (#5, code side;
  on-device confirmation still pending)
- Message retry with exponential backoff + jitter, per-message
  sending/sent/failed state, manual retry (#8)
- Payload size limits for text/files, incoming and outgoing, with a
  clear message and the draft kept on rejection (#9)
- Chat-screen widget tests with a fake transport, headless; lazy BLE
  managers; `dispose()` ancestor-lookup bug fixed in chat and
  group-chat screens (#7, tests landed; CI run still pending)
- Local verification for PR #11: `flutter test` 71/71,
  `flutter analyze --no-fatal-infos` clean

Pending before the tagged v0.15.x release (#6): two-phone test pass
(#4, includes the #5 on-device edge cases), `flutter test` green in
CI (#7), then tag + publish + smoke-test the release APK install.

## 0.15.4+18 (2026-12-15)

Launch-crash fix (PR #2: cached FlutterEngine startup crash +
foreground-service guard) shipped as a distinct build over 0.15.3,
keeping all chats. No feature changes.
