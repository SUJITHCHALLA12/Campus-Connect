# Campus Connect — Architecture (v0.15)

## Decision log

| # | Decision | Rationale |
|---|----------|-----------|
| 1 | **Flutter + Dart**, Android-first | Single codebase; matches the builder's current Flutter experience (BitLock). iOS later. |
| 2 | **BLE-first, no web client** | Web messaging can't do nearby radio; the product's core is offline nearby chat. Web explicitly dropped 2026-10-11. |
| 3 | **No internet backend in v1** | The retained Supabase project stays untouched. v1 is pure device-to-device; an internet relay for distant users is a later milestone, not MVP. |
| 4 | **`bluetooth_low_energy` package** | `flutter_blue_plus` is central-role only — a two-phone chat needs each phone to advertise too. This package supports both roles on Android/iOS. |
| 5 | **sqflite local store** | No server ⇒ the database is the message store. Conversations + messages persist across restarts. |
| 6 | **Plaintext v1, crypto as explicit milestone** | Shipping the transport first, then adding ECDH+AES-GCM. The privacy goal is recorded, not claimed. |
| 7 | **M2 encryption: static X25519 identity keys + per-conversation AES-GCM (v0.11)** | One long-term identity key pair per install (private key in the platform keystore); HELLO carries the public key; the pairwise conversation key is HKDF-SHA256 over the ECDH secret. Static keys keep the exchange to zero extra round-trips and let the fast file paths encrypt to offline peers; the cost — no forward secrecy, no key authentication — is recorded in the M2 section, not hidden. |
| 8 | **Chat interaction layer rides the existing packets + one new `read` packet (v0.12)** | WhatsApp-style interactions (reactions, edits, deletes, replies, forwards) already had packets; v0.12 adds only the read receipt to the wire. Everything else — star, pin, archive, mute, mark-unread, multi-select, search, unread divider — is local state (DB schema v6), so it works with any peer build and never touches the protocol. Deletes became tombstones so both sides render the deletion in place. Group read receipts go to the author only and the first one flips the tick (no per-member read state in v1). |
| 9 | **Background operation: native foreground service + one shared cached engine (v0.13)** | A hand-written `connectedDevice` foreground service holds the process at foreground priority so the existing single Flutter engine keeps its BLE stack alive — no second engine, no second GATT stack, no new plugin (the WifiDirectHelper precedent). After a reboot or process kill the service revives the same engine headlessly (`backgroundMain` entrypoint, FlutterEngineCache) and the UI later attaches to it. The alternative — a background-isolate plugin running its own BLE stack — was rejected: two engines cannot share one radio coherently. |
| 10 | **Peer admission at the HELLO handshake + persistent blocklist (v0.15)** | A stranger's link is frozen mid-handshake — before the key exchange completes and before any packet is handled — until the user accepts, rejects or blocks; known peers (an existing conversation) are untouched, and no new packet type was added, so pre-v0.15 peers can't be wedged by the flow (they just see a connection that completes only on acceptance, or never completes). Blocking is a transport-level drop keyed by user id (plus the repository boundary for the out-of-band fast file paths), persisted in a new `blocked_peers` table (schema v7); history is never deleted. The policy itself lives in a pure-Dart `PeerGate` so the whole decision table is unit-tested without a radio. **Refined in v0.15.1 (Sujith's call: "anyone in group is fine"): sharing at least one group also counts as known. The check is a live lookup evaluated at connect time against the current group list — it creates no conversation row — so a peer whose last shared group stops listing them needs approval again; a block still overrides co-membership.** |

## Component map

```
android (hand-written Kotlin, no plugins):
  WifiDirectHelper.kt  raw Wi-Fi Direct fallback (MethodChannel)
  BackgroundService.kt foreground service (connectedDevice) that
                       holds the process alive for background mode
  BackgroundEngine.kt  the one cached Flutter engine shared by
                       the UI and the headless background start
  BackgroundBridge.kt  MethodChannel: service control, message
                       notifications, battery/autostart settings
  BootReceiver.kt      restarts the service after reboot when
                       background mode was left on
lib/
  main.dart            bootstrap: DB → identity → repository → BLE → UI;
                       backgroundMain: headless entrypoint (v0.13)
  services/
    background_mode.dart toggle, native bridge, background
                       message notifications (v0.13)
  app.dart             MaterialApp + aquatic "liquid glass" theme
  core/
    constants.dart     app name, timings (visual tokens in theme/)
    theme/             cc_colors.dart, cc_glass.dart — design system,
                       chat_themes.dart + chat_theme_store.dart (per-chat themes)
    identity.dart      userId (uuid v4) + display name, SharedPreferences
    format.dart        chat time formatters
  ble/
    ble_protocol.dart  UUIDs, adv name format, BlePacket, FrameCodec
    ble_transport.dart BleChatService: peripheral + central roles, links, routing
    peer_gate.dart     admission + blocking policy (v0.15): known /
                       needs-approval / blocked / reject-cooldown
    crypto.dart        M2: X25519 identity keys (keystore), HKDF
                       conversation keys, AES-GCM payload + file cipher
  transfer/
    fast_file_transfer.dart FastFileTransferService: Nearby → Wi-Fi
                       Direct → BLE file transfer (v0.10)
  data/
    models.dart        ChatMessage, Conversation, Group, BlockedPeer
    database.dart      sqflite schema (v7: groups, blocked_peers)
    chat_repository.dart persistence + unread + delivery states + groups
                          + peer requests / blocklist (v0.15)
  ui/
    welcome_screen.dart   display-name entry (first run)
    home_screen.dart      bottom nav: Home / Chats / Groups / Profile,
                          centre + button (pair nearby / create group),
                          Chats / Groups / Updates tabs
    chat_screen.dart      1:1 chat, ticks, out-of-range handling,
                          per-chat theme picker
    group_chat_screen.dart group chat (fan-out send, sender names,
                          group files, owner-only composer lock)
    group_info_screen.dart group photo, owner, members, permissions
    create_group_screen.dart group name + member picker
    nearby_sheet.dart     bottom sheet: nearby phones to pair with
    blocked_peers_screen.dart  blocked list + unblock (v0.15)
    widgets/              aurora_background, message_bubble,
                          glass_input_bar, radar_pulse
```

The UI layer (v0.2) uses an aquatic liquid-glass design language —
aquatic palette, glass panels, bubble/input styling — implemented as
original code on top of the BLE-first core. v1 has no internet backend
by design (Sujith's call, 2026-10-11).

## Startup flow (v0.3)

`main()` creates the service instances, then `runApp` immediately —
the splash screen (logo + animated gradient loading bar) is on screen
while `AppBootstrap` opens the database and loads the identity. Once
ready, the app routes to the welcome screen ("Dive in" — first run)
or straight to chats. BLE starts when the home screen boots, as before.

## File sharing (v0.3)

File messages are a second message kind alongside text. Sending: the
chat composer offers image + file pickers; the file moves as
`fileStart` / `fileChunk` / `fileEnd` packets (see `docs/PROTOCOL.md`),
with live progress on the outgoing bubble. Receiving: the transport
assembles the bytes, saves them under the app documents `received/`
folder, and the repository stores one file message pointing at the
local copy. Tapping a file tile opens it with the platform viewer.
DB schema is v2: `messages` gained `kind`, `file_name`, `file_size`,
`mime_type`, `file_path` (v1 installs migrate via `ALTER TABLE`).

## Group chats (v0.4)

There is no group link — groups are fan-out over 1:1 links. The creator
picks members (people chatted with or currently linked), and the
repository stores the group in a `groups` table (id, name, member map,
last message, unread). Sending a group message writes one `groupMsg`
packet to each member over their 1:1 link; the first ack flips it to
delivered. The packet carries the group id, name and full member map,
so a receiver who has never seen the group creates it locally on first
message. A member out of range when a message is sent simply misses
that message — there is no server to hold it. DB schema is v3
(`groups` table added; v1/v2 installs migrate via `CREATE TABLE`).

## Voice messages (v0.5)

Voice notes are file transfers with an audio mime type — no new packet
type. Recording (mic button in the composer, tap ✓ to send, ✕ to
discard, 60 s cap) produces an .m4a file that travels as
`fileStart` / `fileChunk` / `fileEnd` with `mime: audio/m4a`. The
repository stores it with kind `voice` (sender passes the kind
explicitly; the receiver detects `audio/*` mimes), and the chat renders
a play/pause bubble with progress instead of a file tile. Group chats
do not send voice yet — their composer shows the send button only.

## Reconnect + resend (v0.7.0+3)

**Why reconnect was broken.** A BLE peripheral stops advertising
while connected and does not resume on its own — so after a
disconnect the other phone could never re-discover this one, and
"Out of range" was permanent until an app restart. Now the
transport restarts advertising on every peripheral-side
disconnect, and a 10 s sweep retries unlinked, still-advertising
peers (tie-break winner dials). Manual reconnect: tap the
"Out of range · Tap to reconnect" subtitle in a 1:1 chat.
`reconnectTo()` keeps working because the userId → shortId mapping
is no longer dropped on disconnect (pruned only when the peer is
gone for good).

**Resend.** Tapping a failed outgoing message (red error tick)
deletes the failed row and sends a fresh message with the same
text / file / reply / forwarded fields — same id is never reused,
so the peer can never get a duplicate.

**Automatic retry with backoff (issue #8).** A failed text send
also schedules an outbox retry for that peer: 2 s, 4 s, 8 s,
16 s, 32 s (±25% jitter, 5 attempts max — `lib/data/message_retry.dart`).
That rides out a brief disconnect without waiting for the next
handshake; the link-up flush and tap-to-resend still apply after
the budget is spent. Deleting the last failed message, blocking
the peer, or a successful flush cancels the episode. Per-message
state is the existing `sending / sent / delivered / failed / read`
status on the bubble.

**Payload limits (issue #9).** `lib/core/payload_limits.dart` is
the single source of truth: text messages ≤ 3 KiB UTF-8 (fits the
255-frame cap even at minimum chunk size), files ≤ 1 MiB over BLE
and ≤ 100 MiB over the fast paths. Composers reject oversized
text up front with the limit spelled out and the draft kept;
receivers drop oversized packets whole before storage, and the
frame reassembler / file receiver cap buffered partials so a
peer cannot exhaust memory.

**BLE edge cases (issue #5, code side).** Bluetooth toggled off
or permission revoked mid-session clears links/peers/partial
transfers and shows a recovery banner (app settings for
`unauthorized`, Bluetooth settings otherwise); when the radio
returns, advertising + discovery restart instead of the service
staying `_running` with a dead scan. A peer disconnect drops its
partial incoming file at once. Duplicate HELLOs on an established
link and redelivered message packets are deduplicated (no
re-flush, no double unread/notification). On-device verification
of these paths is still the two-phone pass (#4).

**Splash centering.** The splash put a bare `SafeArea` in a `Stack`:
in a Stack, SafeArea sizes to its content and the Stack pins it
top-left, so the whole loading page sat left. `Positioned.fill`
forces full size so the Column truly centres.

## Updates keep your data (v0.7.0+2)

Two things make updates preserve everything:

1. **Stable release signature.** CI signs every build with the same
   release keystore (restored from the `KEYSTORE_BASE64` /
   `KEYSTORE_PASSWORD` / `KEY_ALIAS` / `KEY_PASSWORD` Actions
   secrets; local builds fall back to the debug key). Before this,
   every CI run signed with a fresh debug key, so Android refused to
   install the update over the old app and the only path was
   uninstall → all chats wiped. One-time cost of switching: the first
   stably-signed APK has a different signature from the old
   debug-signed ones, so it needs one uninstall + reinstall; after
   that, updates install over the old app and keep everything.
   Never commit the keystore or `key.properties`.
2. **Migrations, not wipes.** The app never deletes its database or
   preferences on upgrade; sqflite `onUpgrade` migrates the schema
   (v1 → v5) in place. Android Auto Backup (default on) also backs
   up the database + preferences, so a reinstall restores them.

## Startup popups (v0.7)

**Bluetooth.** Home boot requests the BLE permissions (scan /
advertise / connect, + location on Android ≤ 30), then checks the
adapter state. If Bluetooth is off, a "Turn on Bluetooth?" popup
appears: Turn on opens the system Bluetooth settings (Android has no
public API for an app to flip Bluetooth on itself); Not now leaves
the app usable with a tap-to-turn-on "Bluetooth is off" banner.
Returning from settings with Bluetooth on starts BLE via the app
lifecycle resume hook.

**Update.** On launch the app fetches `version.json` from the repo's
main branch (5 s timeout, silent on failure) and compares its
`version` + `build` with the install's. When a newer release is out,
an "Update available" popup offers Update (opens the Releases page)
or Later (once per session). `version.json` must be bumped with
every release, alongside pubspec.

## Live distance + message actions (v0.6)

**Distance.** The chat header shows the peer's estimated distance
("Nearby · 12.345 m away"), refreshed every 30 s from the smoothed
advertisement RSSI (exponential moving average) via the log-distance
path-loss model (txPower −59 dBm at 1 m, exponent 2.0). BLE cannot
measure true distance — walls, bodies and reflections shift RSSI by
metres — so the number is an estimate, shown to 3 decimals as asked.

**Message actions.** Long-press a message for Reply / React / Edit /
Copy / Forward / Info / Delete. Replies carry a quote (original id,
text, sender); slide any bubble horizontally to reply. Reactions are
one emoji per sender stored as a JSON map on the message; sending the
same emoji again removes it. Edit is limited to the author's own text
messages within 5 minutes of sending, and marks the message edited.
Delete for me removes the local copy; delete for everyone sends a
delete packet the receiver applies only if the sender is the author.
Forward sends a copy with the forwarded flag (text to any chat;
files/voice to 1:1 chats only). DB schema is v4: `messages` gained
`edited`, `reactions`, `reply_to_id`, `reply_to_text`,
`reply_to_sender`, `forwarded`.

## Chat interaction layer (v0.12)

The WhatsApp-style interaction pass on top of v0.6's actions:

- **Edit window is now 15 minutes** (was 5). Delete-for-everyone is a
  **tombstone**: the row stays (`messages.deleted`) and both sides
  render "This message was deleted"; the chat-list snippet matches.
- **Read receipts** — new `read` packet (see PROTOCOL.md). Sent when
  a conversation opens and immediately for messages arriving in the
  open chat; ticks go sent → delivered → read (blue), and Message
  info shows Sent / Delivered / Read times (`delivered_at`,
  `read_at`). In groups the receipt goes to the author only and the
  first member's receipt flips the author's copy.
- **Local-only state (no wire frames):** Star (+ a Starred Messages
  view), Pin one message per conversation (+ pinned banner; tap
  jumps to it), multi-select (bulk forward / delete / star),
  in-chat keyword search with match stepping, an Unread-messages
  divider above the first unseen message, and chat-list swipe /
  long-press actions (archive, mute, pin chat, mark unread).
  Tapping a reply quote jumps to the original message.
- **Reply Privately** in groups opens the author's 1:1 chat with the
  quote attached (the quote text/sender ride in the reply fields, so
  it renders on both sides; the quoted id belongs to the group, so
  jump-to-original only resolves inside the group).
- **Text formatting** renders `*bold*`, `_italic_`, `~strike~`,
  `` `code` `` and ```` ```block``` ```` in bubbles, with strict
  pairing rules so ordinary text (2*3*4, snake_case) is untouched.
- DB schema is v6: `messages` gained `starred`, `pinned`, `deleted`,
  `delivered_at`, `read_at`; `conversations`/`groups` gained
  `archived`, `muted`, `chat_pinned`, `marked_unread`. All additive —
  existing chats upgrade untouched.

## Per-chat themes, group owner + group photo (v0.9)

**Per-chat themes.** Each 1:1 chat has its own theme (Ocean, Sunset,
Forest, Grape, Rose, Mono — background tint + own-bubble gradient),
picked from the palette button in the chat app bar and stored in
`SharedPreferences` keyed by peer user id (`ChatThemeStore`). The app
theme is untouched; group chats always use the default Ocean theme.

**Group owner + group permissions.** The group creator is the
owner (`groups.owner_id`, set at creation). The Group Info screen
(reached from the group chat header) shows the photo, name, owner and
member list, and a Group Permissions section: Send messages, Edit
group info, Add members — each Everyone / Only owner. Only the owner
sees and changes the toggles; non-owners see the current permissions
read-only. Toggling updates the local row, then fans a `groupUpdate`
packet (gid, owner, permSend, permEdit, permAdd) to all members;
receivers apply it only when the sender IS the owner. Every
`groupMsg` also carries owner + the permission set so a phone
learning the group from a first message gets the right settings.
When send is owner-only, non-owner members see the composer disabled
with a notice; the owner can still send. Edit-info gates the group
photo edit (there is no rename UI yet, so the name half gates
nothing for now). Add-members has no flow yet, so that flag syncs
and will gate the flow when it is built. Groups created before v0.9
have no owner and are never restricted. DB schema is v5 (`groups`
gained `owner_id`, `perm_send`, `perm_edit`, `perm_add`,
`photo_path`).

**Group photo.** Group Info offers Choose / Change / Remove; the
picked image is copied to app documents as
`group_photo_<groupId>.jpg` and its path stored on the group row.
Local-only, like the profile photo — peers keep the default avatar.
Shown in the group header, Group Info, and the groups list.

**Group file sharing fixed.** The group composer never passed attach
callbacks, so the file button did not even render in group chats;
the 1:1 picker additionally swallowed unusable picks silently and
pushed bytes through the binder with `withData: true`. Group files
now fan out one transfer per member; file packets carry `gid` so the
receiver stores the file in the group conversation, not the 1:1 chat.
See `docs/PROTOCOL.md`.

## Fast file transfer (v0.10)

BLE file transfer is slow (one GATT write per frame, 1 MB cap), so
file bytes now prefer two faster paths. Chat text, reactions and all
signalling stay on BLE — only file bytes move. The BLE protocol is
unchanged; the fast paths are out-of-band (see `docs/PROTOCOL.md`).

**Path choice** (`lib/transfer/fast_file_transfer.dart`,
`FastFileTransferService.sendFile`, per file, per peer):
1. **Nearby Connections** (primary) via the `nearby_connections`
   ^4.3.0 plugin — the Quick Share transport: BLE discovery /
   handshake, then an automatic upgrade to a high-throughput Wi-Fi
   / Bluetooth socket. Both phones advertise + discover with
   endpoint name = their user id (strategy
   `P2P_POINT_TO_POINT`, service id
   `com.sujithchalla.campusconnect`), so the sender connects to
   exactly the intended peer. The sender sends a FILE payload plus
   a `CCFAST` metadata BYTES payload (payload id, transfer id, file
   name, mime, group id, sender, kind); the receiver pairs them by
   payload id, copies the file into `received/` and stores the same
   file/voice message as the BLE path. Connections are
   auto-accepted; the auth token is NOT verified — but since M2 the
   file bytes themselves are sealed with the pairwise conversation
   key whenever the peer's key is known (see "Encryption (M2)"), so
   an unverified connection still only ever carries ciphertext.
   The service starts with the home screen, once the identity exists.
2. **Raw Wi-Fi Direct** (fallback) via hand-written Kotlin
   (`WifiDirectHelper.kt`, MethodChannel
   `com.sujithchalla.campusconnect/wifi_direct`) — no plugin. The
   receiver runs a server socket on port 8988. The sender tries
   discovered devices one by one: connect (groupOwnerIntent 0, so
   the receiver is usually group owner at 192.168.49.1), then send a
   JSON-line handshake + file bytes. The receiver drops the
   connection when the handshake's `targetUserId` is not its own —
   Wi-Fi Direct devices carry no app-level identity, so the
   handshake does the matching. When the sender ends up as group
   owner, the receiver's IP is unknown and that candidate is
   skipped. First-time Wi-Fi Direct between two phones may show a
   system accept prompt on the receiver.
3. **BLE** (last resort) — the existing chunked transfer, 1 MB cap.

**Caps.** Fast paths: larger files first, capped by
`FastTransferConfig.fastMaxFileSize`. BLE fallback: 1 MB. Files over 1 MB are never loaded into memory
(the fast paths stream from disk); a big file whose fast paths both
fail is reported as failed. Group files fan out per member over the
same paths; voice notes travel the same way (kind `voice`).

**Permissions** (AndroidManifest + `ensurePermissions()` in the
service, best effort — denial never blocks BLE chat):
`NEARBY_WIFI_DEVICES` (API 33+), `ACCESS_WIFI_STATE` /
`CHANGE_WIFI_STATE` (≤ API 31), `ACCESS_FINE_LOCATION` (API 29–31,
needed for Nearby / Wi-Fi Direct discovery),
`READ_EXTERNAL_STORAGE` (≤ API 32, file payloads). On Android 10–12
the location permission is requested at fast-transfer start.

## Encryption (M2, v0.11)

Wire details live in `docs/PROTOCOL.md` ("Encryption"); this is the
architecture view. Implementation: `lib/ble/crypto.dart`
(`IdentityCrypto`, `FileCipher`), hooked into the transport — every
send passes through `BleChatService._writeToLink` and every receive
through its reassembler, so no feature (chat, groups, edits,
reactions, acks, BLE files) can accidentally bypass the sealing.

- **Keys.** One long-term X25519 identity key pair per install,
  generated on first start. The private key's seed is stored only
  via flutter_secure_storage (Android Keystore-wrapped); peer public
  keys are remembered in the same store. Conversation keys are
  derived in memory and cached per peer for the process lifetime.
- **Exchange.** HELLO carries `pub`. Both sides derive the pairwise
  key (X25519 → HKDF-SHA256, salt = sorted user ids). From then on
  the link's packets are AES-256-GCM sealed in v2 (0x02) frames;
  HELLO stays plaintext by necessity. Incoming payload handling on a
  link is serialised so the HELLO that derives the key is always
  processed before sealed payloads behind it.
- **Downgrade guard.** Once a link is keyed, plaintext packets other
  than HELLO are dropped. A pre-M2 peer (no `pub` in HELLO) keeps the
  whole link plaintext v1 — full interop, no encryption.
- **Fast paths.** File bytes are sealed with the same pairwise key
  (streaming 1 MiB-chunk AES-GCM, `FileCipher`) whenever the peer's
  public key is known, on both Nearby and Wi-Fi Direct (metadata /
  handshake flag `enc`). Unknown-key peers get plaintext, as before.
- **Group chats** need no group key: fan-out means each member's
  copy is sealed with that member's pairwise key on their own link.
- **Honest limits.** Static identity keys ⇒ no forward secrecy, and
  keys are unauthenticated (no safety numbers yet), so a MITM at the
  first exchange is possible in principle. Both are recorded future
  work (ephemeral ratchet; QR/safety-number verification), not
  silently omitted. Messages at rest are unchanged: the sqflite
  store is not encrypted (device lock + Android sandbox protect it).

Unit coverage: `test/m2_crypto_test.dart` — two-party key agreement,
key persistence, payload + file tamper rejection, third-party
isolation, v2 framing.

## Background operation (v0.13)

Until v0.12 chats only worked while the app was open: Android
freezes or kills a backgrounded process, which stops BLE
advertising/scanning and drops links. v0.13 adds an opt-in
**Background mode** (Profile tab, off by default) built from
hand-written Kotlin in the WifiDirectHelper pattern — no new
plugins, and no change to the wire protocol or the database
schema (still v6).

**How it works.**

- `BackgroundService` (Kotlin) is a foreground service of type
  `connectedDevice` with the required persistent notification.
  It does no Bluetooth work itself; it holds the app process at
  foreground priority so the one Flutter engine — BLE stack,
  repository, reconnect sweep — keeps running with the screen
  off. `MainActivity` never destroys the engine with the host
  any more (`shouldDestroyEngineWithHost() = false`).
- **One engine, shared.** The engine lives in
  `FlutterEngineCache` under a fixed id (`BackgroundEngine`).
  A launcher start creates it via MainActivity as before
  (`main()` entrypoint). If the process is restarted without a
  UI — reboot via `BootReceiver`, or Android restarting the
  sticky service after a kill — the service creates the engine
  headlessly on the `backgroundMain` Dart entrypoint, which runs
  the same bootstrap (DB → identity → repository → BLE → fast
  transfer) minus the screens. When the user opens the app,
  MainActivity attaches to that cached engine and
  `backgroundMain` notices the view and runs the full UI on the
  already-live services. There is never a second BLE stack.
- **Incoming messages** are stored by the repository exactly as
  in the foreground (unread counts included). The repository
  announces each stored message on `incomingNotices`;
  `BackgroundModeService` turns it into a system notification
  (high-importance "Messages" channel) only when background
  mode is on, the app is not in the foreground, and the
  conversation is not muted.
- **Outgoing flush.** The transport emits `linkUpEvents` when a
  link's HELLO handshake completes. The repository's outbox
  flush then retries `failed` outgoing **text** messages for
  that peer — and for groups the peer belongs to — using the
  manual resend contract (delete the failed row, send a fresh
  id), so a peer can never receive a duplicate. Files/voice are
  not auto-flushed: restarting a large transfer uninvited could
  burn minutes of radio time; they keep tap-to-resend.
- **Restart recovery.** The service is `START_STICKY`.
  `BootReceiver` (BOOT_COMPLETED / QUICKBOOT_POWERON) restarts
  it after a reboot **only if** the user left background mode
  on — it reads the same `background_mode_enabled` key from
  SharedPreferences' XML file, because no engine exists yet at
  boot. Dart-side, `BackgroundModeService.load()` also
  self-heals: mode on but service down (e.g. after a
  force-stop + reopen) restarts the service.

**Permissions & platform model** (targetSdk is the Flutter
toolchain's, 35 in CI): `FOREGROUND_SERVICE` +
`FOREGROUND_SERVICE_CONNECTED_DEVICE` (the latter required on
API 34+ for this service type), `POST_NOTIFICATIONS` (API 33+
runtime — asked when the toggle is switched on; denial leaves
the mode off and the UI says so), `RECEIVE_BOOT_COMPLETED`,
`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (lets the app *ask*;
the user decides). The service is `exported=false`; the boot
receiver is exported as system broadcasts require.

**Battery honesty.** The BLE plugin exposes no scan-mode /
duty-cycle setting (`startDiscovery` takes only service UUIDs),
so scanning is continuous while background mode runs —
advertising is low-duty by nature, and the reconnect/prune
sweeps are 10 s timers, but a night in background mode will
cost measurable battery. That trade is the user's: the mode is
off by default, the persistent notification is always visible,
and the Profile section surfaces the real restrictions instead
of hiding them — battery optimization that may stop the
service (with a shortcut to the exemption dialog) and OEM
autostart managers (MIUI etc., with a shortcut to their
settings) that can block the after-reboot restart.

## Peer admission & blocking (v0.15)

Until v0.14, any phone running the app that came in range could
link and immediately send messages — pairing was implicit. v0.15
puts a decision at the one moment both sides already share: the
HELLO handshake. The wire protocol is unchanged — no new packet
types, no new fields.

**The gate.** `PeerGate` (lib/ble/peer_gate.dart) holds two
sets — known user ids, blocked user ids — plus a reject-cooldown
map, and answers one question per peer: *known*, *blocked*,
*rejected* (inside the 10-minute cooldown), or *needsApproval*.
"Known" means a conversation row exists — or, since v0.15.1, the
peer shares at least one group with us (see below). The
repository seeds known/blocked from the database at startup and
keeps them in step, and supplies the live group lookup; the gate
is pure Dart and fully unit-tested (test/peer_gate_test.dart).

**Where it bites.** Both roles learn the peer's user id from
HELLO — the peripheral from the first RX write, the central from
the answering HELLO on TX. For a stranger, the transport freezes
the link right there (`PeerLink.heldByGate`): on the peripheral
side our HELLO answer is not sent and the key exchange does not
run; on the central side the peer's HELLO is not acted on (no key,
no link-up event). Every later packet from a held link is dropped
before routing, so nothing is stored, shown or acked before
acceptance — including group packets, which therefore can't
create a group from a stranger either. The repository surfaces
the request as an in-app prompt (Accept / Reject / Block) plus,
when background mode is on and the app isn't in the foreground, a
system notification.

**Decisions.** *Accept* creates the conversation row (that row
is what "known" means from then on), runs the key exchange from
the held HELLO, completes the handshake, and fires the usual
link-up event so the outbox flushes. *Reject* tears the link
down — the requester sees only a connection that never came up,
never a reason — and the cooldown keeps their auto-reconnect
from re-prompting for 10 minutes (the transport also stops
dialling them: the gate recognises a blocked/rejected peer from
its advertised short id, which is derived from the user id).
*Block* persists a row in `blocked_peers` (schema v7), drops any
live link, and drops everything from that user id from then on:
BLE packets at the transport, fast-path files at the repository
boundary (`saveIncomingFastFile`), 1:1 and group traffic alike.
Chat history is never touched — it stays readable under the
block. Sending to a peer whose request is still held counts as
accepting them (writing first is its own decision), so the
nearby-list flow can't deadlock against the prompt.

**Group co-members (v0.15.1).** Sujith's call — "anyone in
group is fine": a peer who shares at least one group with us is
*known*, with no prompt, and their group and 1:1 packets flow
like any existing contact's. This is deliberately a **live
lookup, not a state**: the repository hands the gate a closure
over its current group list (`sharesGroupWith`), consulted on
every admission check at connect time. Co-membership therefore
creates **no conversation row** and is never copied into the
known set — it lasts exactly as long as the membership does. If
the last shared group stops listing the peer (they were removed,
or the group is gone) and no 1:1 conversation exists, the peer
is a stranger again and the next link prompts. A block still
beats co-membership: the gate checks the blocked set before the
group lookup, so blocking a group member stops everything from
them — group traffic included — until they are unblocked.

**Unblock** (Profile → Blocked peers, or any Block surface)
deletes the row; the peer returns to whatever they were —
straight through if a conversation (or, since v0.15.1, a shared
group) exists, a stranger who will be asked about if not.

**Mixed versions.** A pre-v0.15 peer has no gate: to them, a held
link looks like a slow handshake and a rejected one like a
connection that failed — no crash, no wedge, no protocol error,
because nothing on the wire changed. A v0.15 phone talking to a
pre-v0.15 phone gates on its own side exactly as above.

## Data flow (sending "hi")

1. `ChatScreen` builds `BlePacket.msg` → `ChatRepository.saveOutgoing` (status: sent).
2. `BleChatService.sendTo(peerUserId, packet)` → frames → GATT write/notify.
3. Peer's `BleChatService` reassembles → `_handlePacket` → emits on `incoming`
   and replies `ack`.
4. Peer's `ChatRepository` stores the message (unread+1 unless chat open).
5. Sender's repository gets the `ack` → `markDelivered` → double tick in UI.

## Link lifecycle

- Scan finds `CC:<shortId>:<name>` advertisements with our service UUID.
- Larger shortId connects as central (tie-break ⇒ exactly one link).
- Central: MTU request → discover GATT → subscribe TX → send HELLO on RX.
- Peripheral: first RX write must be HELLO → creates link → answers HELLO on TX.
- Disconnect (either side) → link removed; rescan reconnects automatically.

## Milestones

- **M1 — BLE chat MVP (this build):** onboarding, nearby discovery, 1:1 chat,
  local persistence, delivery acks. Plaintext.
- **M2 — Privacy hardening (DONE, v0.11):** X25519 ECDH per conversation +
  AES-GCM frames, frame version bump (0x02), key storage in platform
  keystore. Fast-path file bytes sealed with the same keys. See
  "Encryption (M2)" above.
- **Chat interaction layer (DONE, v0.12):** read receipts, delete
  tombstones, 15-minute edits, star/pin, multi-select, in-chat
  search, unread divider, chat-list archive/mute/pin/mark-unread,
  Reply Privately, text formatting. See "Chat interaction layer"
  above.
- **Background operation (DONE, v0.13):** opt-in foreground
  service keeps BLE alive with the screen off; background
  message notifications; outbox flush on reconnect; reboot /
  process-kill recovery via a shared headless engine. See
  "Background operation" above.
- **Full code audit + hardening (DONE, v0.14):** the frame codec
  refuses payloads over the 255-frame cap instead of silently
  truncating them (the send now fails honestly); stop() removes
  the hosted GATT service so a stop → start cycle (chat-list
  pull-to-refresh) can re-register it; chat history loads the
  most recent 500 messages instead of the oldest 500; the Wi-Fi
  Direct receiver caps incoming files (128 MiB) and deletes
  partial transfers. No wire-protocol, crypto or schema change.
- **Peer admission & blocking (DONE, v0.15):** a stranger's link
  is held at the HELLO handshake for an Accept / Reject / Block
  decision (in-app prompt + background notification); known
  peers are untouched and the wire protocol is unchanged.
  Blocking persists (schema v7 `blocked_peers`) and drops the
  peer's packets everywhere, history kept. See "Peer admission
  & blocking" above.
- **Group members count as known (DONE, v0.15.1):** policy
  refinement to the v0.15 gate — a peer sharing any group with
  us is admitted with no prompt (live connect-time lookup, no
  conversation row minted; block still overrides). See decision
  #10 and "Group co-members" above.
- **M3 — Group chat:** local group sessions over the same transport.
- **M4 — Internet relay (optional):** use the retained Supabase project as a
  store-and-forward relay for distant users; BLE stays the nearby path.
- **M5 — iOS support:** same Dart code, iOS permission strings + testing.

## Known limitations (v1)

- Android only; BLE doesn't work on emulators — test on 2 physical phones.
- Encryption is on between M2 builds; links to pre-M2 builds are
  plaintext (see M2). No forward secrecy / key authentication yet.
- Background mode (v0.13) keeps chats working with the app
  backgrounded, but platform power management still applies:
  OEM battery killers can stop the service (the app surfaces
  the exemption/autostart settings), scanning is continuous
  while the mode is on (the BLE plugin exposes no duty-cycle
  setting), and failed file/voice transfers are not retried
  automatically in the background (text messages are).
- Range is classic BLE (~10–30 m); no mesh relaying yet.

## Build & release note

The Build APK workflow runs on every push to `main` and
publishes `campus-connect.apk` to the `latest` release. When
several pushes land minutes apart, their runs race: the asset
ends up belonging to whichever run *finishes* last, which may
be an older commit (observed 2026-12-05 with the three v0.13
commits — all runs green, but the release briefly held the
first commit's build). After batched pushes, verify the
release APK's version (e.g. `aapt dump badging`) before
device testing; a single follow-up push re-runs the build
solo and settles the asset on the final tree.

**v0.15.2 (2026-12-05)** is a no-behaviour-change re-release
of v0.15.1, cut after an on-device "App not installed" report.
The full install chain was audited and verified sound: the
published v0.15.1 APK is a single universal APK (all three
ABIs), zipaligned, v2-signed with the stable certificate
(SHA-256 09814066…47fa — the same signer verified on every
release since stable signing began), package
`com.sujithchalla.campusconnect`, minSdk 24, and versionCodes
have risen monotonically (…+12, +13, +14, +15). Nothing in the
build could be found that blocks installs; the remaining
suspects are device/download-side (a stale or partial
download, or an on-phone copy signed by an older key). The
fix for the race itself (issue #1 — a `concurrency:` group
serializing this workflow) is prepared in
`docs/build-apk-concurrency.patch`; it must be applied to
`.github/workflows/build-apk.yml` through the GitHub web
editor because the API integration cannot write workflow
files (403).
