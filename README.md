# Campus Connect

Nearby-first campus messaging over **Bluetooth Low Energy**. No internet, no
servers, no accounts — open the app near another phone running it and chat.

> **Status:** v0.15.5+19 (Android, release candidate —
> two-phone test pass pending, see issue #4). See `docs/ARCHITECTURE.md` for the
> current design and decision log.

## Download

Latest APK: https://github.com/SUJITHCHALLA12/Campus-Connect/releases/download/latest/campus-connect.apk

All releases: https://github.com/SUJITHCHALLA12/Campus-Connect/releases

### Install / update

1. Download `campus-connect.apk` from the link above.
2. Install it **over** the existing app if you already have Campus Connect
   (`adb install -r campus-connect.apk` works too).
3. **Never uninstall first to update** — chats are stored locally on the
   phone only, and uninstalling wipes them. Same signing key + higher
   version means the APK updates in place and keeps your chats.

## Features

- **BLE messaging** — 1:1 and group chat over Bluetooth Low Energy, no
  internet or account needed; messages stored locally in SQLite.
- **Background auto-connect** — known peers reconnect automatically in the
  background, with a notification when they come back in range.
- **Peer gate** — strangers get an accept / reject prompt before they can
  connect; blocked peers never connect. Group co-members count as known.
- **File transfer** — image + file sending in 1:1 and group chats. Larger
  files go over Nearby Connections / Wi-Fi Direct first, with BLE as the
  fallback for small files (chunked `fileStart` / `fileChunk` / `fileEnd`
  packets, 1 MB BLE cap). Received files save to the app's documents
  folder and open with a tap.
- **Voice notes** — tap-to-record (60 s cap), sent as audio file transfers,
  with voice-bubble playback.
- **Message actions** — reply (with quote), react, edit own text (5 min
  window), copy, forward (labelled), info, delete for me / for everyone.
- **Per-chat themes**, group photo/owner/permissions, live peer distance
  (RSSI), tap-to-resend for failed messages, and an in-app update check
  against `version.json` on main.

## Screenshots

<!-- TODO: add screenshots (home, chat, nearby pairing) -->

_Screenshots coming soon._

## How it works

Every phone runs both BLE roles at once: it **advertises** a Campus Connect
GATT service and **scans** for others. When two phones find each other, a
deterministic tie-break (larger advertised id connects) creates exactly one
link. Messages are JSON packets, split into small BLE frames, reassembled on
arrival, acknowledged, and stored locally in SQLite.

Full wire spec: [`docs/PROTOCOL.md`](docs/PROTOCOL.md).
Architecture + decision log: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Build from source

```bat
cd Campus-Connect
flutter pub get
flutter run            :: on a physical phone (BLE needs real hardware)
```

Then install on a **second** physical phone, open the app on both, enter
different names, grant the Bluetooth permissions — each phone should list the
other under "+ → Pair with nearby" within ~10 seconds. Tap to chat.

Notes:
- `android/gradlew` is self-bootstrapping (downloads Gradle 8.14 once);
  the binary wrapper jar is intentionally not committed.
- `minSdk` is 24 (required by the BLE plugin).
- Emulators can't do BLE — use physical devices.
- Updating an existing install: install over it, never uninstall first
  (chats are local-only — see Install / update above).

## Project layout

```
lib/
  main.dart  app.dart
  core/      identity, constants
  ble/       protocol, frame codec, BLE transport (the interesting part)
  data/      models, sqflite database, chat repository
  ui/        onboarding, home (Home/Chats/Groups/Profile + + sheet),
           1:1 + group chat screens, create-group, nearby sheet
android/     Android scaffold, BLE permissions, self-bootstrapping gradlew
docs/        PROTOCOL.md, ARCHITECTURE.md
```

## Roadmap

1. **M1** — BLE 1:1 chat MVP ✅ (shipped 2026-10-11)
2. **M1.5 / v0.2** — Aquatic liquid-glass UI redesign ✅:
   welcome screen, bottom-tab home (Chats / Nearby / Settings), glass
   chat screen. Same BLE core underneath.
3. **M1.6 / v0.3** — Logo branding + file sharing ✅: app theme
   and launcher icon from the Campus Connect logo (cyan → violet on
   deep navy), splash loading page → "Dive in" → chats, image + file
   sending over BLE (1 MB cap).
4. **M1.7 / v0.4** — Group chats + mockup home ✅: bottom nav
   Home / Chats / + / Groups / Profile, Chats / Groups / Updates tabs,
   centre + button → pair with nearby or create a group chat. Group
   messages fan out to every member over their 1:1 BLE link.
5. **M1.8 / v0.5** — WhatsApp-style composer + voice ✅: rounded
   input pill (emoji · Message · attach · camera), send button when
   typing / mic button when empty, tap-to-record voice notes (60 s cap)
   sent as audio file transfers, emoji picker, voice bubble playback.
6. **M1.9 / v0.6** — Live distance + message actions ✅: chat
   header shows the peer's estimated distance (RSSI, 3 decimals,
   refreshed every 30 s). Long-press a message for Reply / React /
   Edit (own text, 5 min window) / Copy / Forward / Info / Delete
   (for me / for everyone). Slide any bubble to reply; replies carry
   a quote, forwarded messages a label, edits an "Edited" tag.
7. **M1.10 / v0.7** — Startup popups ✅: Bluetooth permission
   prompts, then a "Turn on Bluetooth?" popup when Bluetooth is off
   (Turn on opens system Bluetooth settings; Not now leaves a
   tap-to-turn-on banner). On launch the app also checks
   `version.json` on main — when a newer release is out it offers an
   Update popup that opens the Releases page.
8. **M1.11 / v0.7.0+3** — Reliability fixes ✅: splash loading
   page truly centred (Stack + SafeArea had pinned it left);
   tap-to-resend for failed messages (failed row is replaced by a
   fresh send, so no duplicates); reconnect — tap "Out of range"
   in a 1:1 chat to redial, plus auto-reconnect (advertising
   restarts after disconnect + a 10 s retry sweep).
9. **M1.12 / v0.8** — Message menu, groups, profile ✅: long-press
   now opens a WhatsApp-style popup anchored at the message (quick
   reactions + a "+" full reaction grid) instead of a bottom
   sheet; group creation failures surface the real error instead
   of silently doing nothing, and the empty member list offers
   "Pair with nearby"; Profile tab gains a profile photo setting
   (local-only for now — peers still see the initials avatar).
10. **M1.13 / v0.9** — Per-chat themes, group owner, group files ✅:
    each 1:1 chat gets its own theme (6 themes: Ocean, Sunset,
    Forest, Grape, Rose, Mono — background tint + own-bubble
    gradient, stored per peer, app theme untouched); groups gain
    a photo (local-only, like the profile photo), an owner (the
    creator), a Group Info screen, and Group Permissions —
    Send messages / Edit group info / Add members, each Everyone
    or Only owner, enforced on every member's phone; the file
    button now works in group chats too (files fan out to members
    and land in the group conversation), and the 1:1 picker no
    longer silently drops picks that yield no bytes.
11. **M1.14 / v0.10** — Fast file transfer ✅: files now go over
    Nearby Connections first (the Quick Share transport — BLE
    discovery, then a high-throughput Wi-Fi socket), raw Wi-Fi
    Direct second, BLE last. Larger files go over those fast
    paths first, with BLE as the fallback for small files (BLE
    keeps its 1 MB cap); chat and signalling stay on BLE. Group
    files fan out per member over the same paths.
12. **v0.15** — Peer gate + background presence ✅: background
    auto-connect to known peers with a notification; strangers get
    accept / reject, blocked peers never connect, and group
    co-members count as known to the gate.
13. **v0.15.4+18** — Launch-crash fix shipped as a distinct build ✅
    (cached FlutterEngine startup crash + foreground-service guard);
    installs cleanly over 0.15.3, keeping all chats.
14. **v0.15.5+19** — BLE edge cases, retry backoff, payload limits
    (PR #11) shipped as a distinct build over 0.15.4, keeping all
    chats: permission/Bluetooth-off recovery, disconnect-mid-transfer
    cleanup, duplicate-HELLO guard, message retry with exponential
    backoff, text/file payload limits, chat widget tests (71/71
    local). Release candidate — two-phone pass (#4) pending before
    the tagged v0.15.x release (#6). See `CHANGELOG.md`.
15. **M2** — Privacy: ECDH + AES-GCM per conversation
16. **M4** — Internet relay for distant users (Supabase project on standby)
17. **M5** — iOS support

The app theme follows the logo: cyan → violet gradients on a deep-navy
background, with the logo on the splash and welcome screens.

## Credits

- BLE transport uses the `bluetooth_low_energy` Flutter plugin.
