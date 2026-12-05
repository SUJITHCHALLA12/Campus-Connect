# Campus Connect BLE Wire Protocol — v2

This document is the source of truth for how two phones talk to each other.
Both sides implement it identically; there is no client/server asymmetry
beyond the BLE central/peripheral roles.

Protocol v2 (app milestone M2, app v0.11) adds end-to-end encryption:
an X25519 key exchange in HELLO and AES-256-GCM sealed payloads in
version-0x02 frames. See "Encryption" below. v1 framing and packet
JSON are otherwise unchanged, and links to pre-M2 peers still run
plaintext v1 end to end.

## Roles

Every phone runs **both** BLE roles simultaneously:

| Role       | What it does                                              |
|------------|-----------------------------------------------------------|
| Peripheral | Hosts the Campus Connect GATT service, advertises it      |
| Central    | Scans for the service, connects to nearby phones         |

Exactly **one** BLE link exists per pair of phones. Tie-break rule: the phone
whose advertised short id compares **greater** (lexicographically) connects
as central; the other side only accepts the incoming link. This is
deterministic, so no duplicate links and no negotiation round-trips.

## GATT layout

Service UUID: `f2a7b1c0-9d3e-4f5a-8b6c-1d2e3f4a5b6c`

| Characteristic | UUID                                   | Direction                  | Properties                  |
|----------------|----------------------------------------|----------------------------|-----------------------------|
| RX             | `f2a7b1c1-9d3e-4f5a-8b6c-1d2e3f4a5b6c` | central → peripheral       | write, writeWithoutResponse |
| TX             | `f2a7b1c2-9d3e-4f5a-8b6c-1d2e3f4a5b6c` | peripheral → central       | notify                      |

The central subscribes to TX notifications immediately after connecting, then
sends HELLO on RX. The peripheral answers HELLO on TX.

## Advertising

Name format: `CC:<shortId>:<displayName>` (display name clipped to 10 chars;
the stack may truncate further — the full identity always comes via HELLO).

The service UUID is included in the advertisement so scanners can filter.

`shortId` = first 8 hex chars of the phone's random user id.

## Framing

Packets are JSON (UTF-8), then split into frames because a BLE ATT payload
is tiny (20 bytes at MTU 23, ~509 at MTU 512). Frame layout:

```
[0]    0xCC            magic
[1]    version         0x01 = plaintext payload · 0x02 = AES-GCM
                       sealed payload (see "Encryption")
[2..9] 8 random bytes  message id (lets interleaved messages reassemble)
[10]   uint8           total chunk count (1..255)
[11]   uint8           chunk index (0-based)
[12..] payload bytes
```

The sender queries the real ATT limit (`getMaximumWriteLength` /
`getMaximumNotifyLength`) after connect and sizes chunks as
`limit − 12` bytes. MTU 512 is requested; if negotiation fails, chunking
still works at the 20-byte minimum.

Incomplete assemblies expire after 30 s. Frames with an unknown magic
or version, or whose version changes mid-message, are dropped.

## Packets

```jsonc
// hello — first packet on every link, both directions. Always
// plaintext (it carries the key exchange). "pub" is the sender's
// X25519 identity public key, base64 — present on M2 builds only.
{"t":"hello","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"sid":"<shortId>","pub":"<base64 X25519 public key>"}

// msg — a chat message
{"t":"msg","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"text":"hello"}

// groupMsg — a message to a group chat (fan-out: one copy per member).
// owner + perms ride along so a receiver learning the group from this
// message gets the correct owner and permission set.
{"t":"groupMsg","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"text":"hi all","gid":"<group uuid>","gname":"Study Group","members":{"<userId>":"<display>", "...": "..."},"owner":"<owner userId>","permSend":false,"permEdit":false,"permAdd":false}

// groupUpdate — group permissions changed by the owner. Receivers
// apply it only when from == owner.
{"t":"groupUpdate","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"gid":"<group uuid>","owner":"<owner userId>","permSend":true,"permEdit":false,"permAdd":false}

// ack — delivery acknowledgement for a msg id
{"t":"ack","id":"<msg uuid>","from":"<userId>","name":"<display>","ts":123}

// bye — graceful teardown notice (optional)
{"t":"bye","id":"<uuid>","from":"<userId>","name":"<display>","ts":123}

// fileStart — begins a file transfer (id = transfer id).
// gid set → the file belongs to that group chat, not a 1:1 chat.
{"t":"fileStart","id":"<transfer uuid>","from":"<userId>","name":"<display>","ts":123,"fileName":"photo.jpg","fileSize":184320,"mime":"image/jpeg","gid":"<group uuid, if group>"}

// fileChunk — one chunk: base64 of up to 1 KB raw bytes (keeps the
// packet under the 255-frame cap even at the MTU-23 minimum)
{"t":"fileChunk","id":"<transfer uuid>","from":"<userId>","name":"<display>","ts":123,"seq":0,"data":"<base64>","gid":"<group uuid, if group>"}

// fileEnd — ends a file transfer; receiver assembles + saves it
{"t":"fileEnd","id":"<transfer uuid>","from":"<userId>","name":"<display>","ts":123,"gid":"<group uuid, if group>"}
```

On receiving `msg`, the receiver stores it and replies `ack`. The sender
marks the message delivered when the ack arrives.

On receiving `groupMsg`, the receiver creates the group locally if it
has never seen the id (from `gname` + `members`), stores the message,
and replies `ack` like a normal message. `owner` / `permSend` /
`permEdit` / `permAdd` ride on every `groupMsg`: a new group takes
them outright; a known group only accepts them when the sender IS the
owner.

On receiving `groupUpdate`, the receiver applies the new permission
set only when `from` equals `owner` — a non-owner cannot spoof a
permissions change — and replies `ack`.

### Group permissions (v0.9)

Each permission is Everyone (false) or Only owner (true), defaulting
to Everyone for backward compatibility with existing groups:

| Key | Permission | Enforcement |
|---|---|---|
| `permSend` | Send messages | Composer disabled + notice for non-owners when true |
| `permEdit` | Edit group info (name / photo) | Photo edit hidden/disabled for non-owners when true (no rename UI exists yet) |
| `permAdd` | Add members | No add-members flow exists yet — the flag syncs and will gate that flow when it is built |

Only the group owner (the creator, `owner`) can change permissions.
Groups created before v0.9 have no owner and are never restricted.

// edit — replaces the text of a message the sender authored
// (senders offer edit only within 15 minutes of sending; receivers
// enforce authorship, not the window)
{"t":"edit","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"text":"fixed","editId":"<edited msg uuid>","gid":"<group uuid, if group>"}

// delete — deletes a message the sender authored everywhere.
// Receivers (and the sender) keep a TOMBSTONE: the row stays and
// renders "This message was deleted" (v0.12+; pre-v0.12 receivers
// removed the row outright — same packet, older rendering).
{"t":"delete","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"deleteId":"<deleted msg uuid>","gid":"<group uuid, if group>"}

// react — a reaction (same emoji again removes it)
{"t":"react","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"reactId":"<msg uuid>","reactEmoji":"❤️","gid":"<group uuid, if group>"}

// read — read receipt (v0.12+). Sent by the recipient when a
// conversation is opened, and immediately for messages that arrive
// in the open conversation. The sender flips the message to "read"
// (blue double tick) and stamps the time for Message info. In
// groups the receipt goes to the message's author only (gid set);
// the first member's receipt flips the author's copy — per-member
// read state is not tracked. Read packets are never acked.
{"t":"read","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"readId":"<read msg uuid>","gid":"<group uuid, if group>"}

// msg / groupMsg may also carry a reply quote and/or the forwarded flag
{"t":"msg","id":"<uuid>","from":"<userId>","name":"<display>","ts":123,"text":"got it","replyTo":"<quoted msg uuid>","replyText":"<quoted text>","replyName":"<quoted sender>","fwd":true}

File transfers reuse the same framing: each `fileChunk` packet is itself
split into frames by the codec (a 1 KB chunk fits in ≤255 frames even at
the MTU-23 minimum). The receiver collects chunks per transfer id;
on `fileEnd` it verifies every chunk arrived and the total byte count
matches `fileSize`, saves the file under the app documents `received/`
folder, stores one file message (kind `voice` when the mime type is
`audio/*`, so voice notes render a player bubble), and replies `ack`
with the transfer id so the sender marks its file message delivered. Incomplete or corrupt
transfers are dropped silently. On the BLE path, files are capped
at 1 MB — BLE throughput is low (each frame is a separate GATT
write), so a bigger file is only sent when a fast path (below) is
available; over BLE alone it is refused on the sender side before
any byte goes over the air.
When `gid` is set on the file packets, the file is stored in that
group conversation instead of the 1:1 chat with the sender (group
files fan out: the sender runs one transfer per member).

## Peer admission & blocking (v0.15)

The wire protocol does **not** change in v0.15 — no new packet
types, no new fields. Admission is enforced locally at the HELLO
handshake:

- A peer is **known** when a 1:1 conversation with them exists.
  Known peers complete the handshake exactly as before.
- A **stranger's** link is held the moment their HELLO is read
  (peripheral: our HELLO answer and the key exchange wait;
  central: their answering HELLO is not acted on). All further
  packets from a held link are dropped before routing — nothing
  is stored or shown, for 1:1 and group packets alike.
- **Accept** creates the conversation, derives the key from the
  held HELLO and completes the handshake (including the usual
  link-up / outbox flush). **Reject** disconnects; the requester
  sees only a connection that never came up — no reason is ever
  sent. A 10-minute local cooldown stops reconnect retries from
  re-prompting. **Block** disconnects and persists the block
  (schema v7, `blocked_peers`): connection attempts, BLE packets
  and fast-path file offers from that user id are dropped
  silently; existing chat history is kept and stays readable.
  Blocked/rejected peers are also recognised from their
  advertised short id (first 8 hex chars of the user id) and are
  not dialled. **Unblock** restores normal behaviour.
- Sending to a peer whose request is still held counts as
  accepting them.
- Mixed versions: a pre-v0.15 peer has no gate. To them a held
  link is a slow handshake and a reject is a failed connection —
  nothing on the wire changed, so no crash or wedge. A v0.15
  phone gates a pre-v0.15 peer on its own side as above, and
  once accepted (or known) the conversation runs on protocol v2
  (or v1, per the downgrade rules below) exactly as before.

## Encryption (protocol v2 — app milestone M2)

**Identity keys.** Every install generates one long-term X25519 key
pair. The private key's seed is stored only in the platform keystore
(flutter_secure_storage; on Android, storage wrapped by an Android
Keystore key). It is never written to SharedPreferences or the chat
database, and never leaves the device.

**Key exchange.** HELLO carries the sender's public key in `pub`.
When a link's two HELLOs both carried `pub`, each side derives the
same per-conversation key:

```
shared  = X25519(my private key, peer public key)
key     = HKDF-SHA256(shared,
                      salt = the two user ids, sorted, joined by "|",
                      info = "campus-connect/conversation-key/v2",
                      32 bytes)          → AES-256-GCM key
```

The key is per pair of users — per conversation. Group traffic fans
out over 1:1 links, so each member's copy is sealed with that
member's pairwise key. Receivers remember peers' public keys (in the
same keystore storage) so the fast file paths can seal files to a
peer whose BLE link is not currently up.

**Sealed payloads.** Once a link has a key, every packet except
HELLO is sealed before framing:

```
payload = nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16)
```

and travels in frames with version byte **0x02**. The receiver
reassembles, verifies + decrypts, and only then parses the JSON.
Anything that fails authentication is dropped silently, like a
corrupt frame. Once a link is keyed, plaintext packets other than
HELLO are refused (downgrade guard).

**Interop.** A peer whose HELLO has no `pub` (a pre-M2 build) keeps
the whole link on plaintext v1 — chats, files and acks all work
exactly as before, just unencrypted. Two M2 builds always encrypt;
there is no setting to turn it off.

**Limits, honestly.** Identity keys are static: no forward secrecy
(a seized, unlocked phone's key could decrypt recorded traffic), and
public keys are not authenticated (no safety-number / QR pairing
yet), so an active attacker present at the *first* HELLO exchange
could man-in-the-middle it. Against the v1 threat — anyone nearby
passively reading plaintext off the air — v2 is a complete fix.
Ephemeral ratcheting and key verification are future work.

## Fast file transfer (v0.10) — out-of-band, not a BLE protocol change

The BLE packets above are unchanged. File bytes now prefer two
faster, out-of-band paths before falling back to BLE chunking:

1. **Nearby Connections** (primary, `nearby_connections` plugin) —
   the Quick Share transport: BLE discovery/handshake, then an
   automatic upgrade to a high-throughput Wi-Fi / Bluetooth socket.
   The sender connects to the Nearby endpoint whose endpoint name is
   the peer's user id, sends a FILE payload plus a small JSON
   metadata BYTES payload (`CCFAST` + transfer id, file name, mime,
   group id, sender, kind), and the receiver saves the file under
   `received/` and stores the same file/voice message.
2. **Raw Wi-Fi Direct** (fallback, hand-written Kotlin in
   `WifiDirectHelper.kt`, MethodChannel `.../wifi_direct`) — the
   sender tries discovered devices one by one; the receiver's
   server socket accepts a JSON-line handshake and drops the
   connection when `targetUserId` is not its own user id (Wi-Fi
   Direct devices carry no app-level identity). First-time Wi-Fi
   Direct between two phones may show a system accept prompt on
   the receiver.
3. **BLE** (last resort) — the chunked transfer above, 1 MB cap.

Caps: larger files go over the fast paths first (capped in code by
`FastTransferConfig.fastMaxFileSize`); BLE fallback keeps the 1 MB
cap for small files. A big file whose fast paths both fail is
reported as failed, not truncated. Chat text, reactions and all signalling stay on BLE.
Permissions: `NEARBY_WIFI_DEVICES` (API 33+), Wi-Fi state +
location (API 29–31) — see `docs/ARCHITECTURE.md`.

**Encryption on the fast paths (M2).** When the sender knows the
peer's conversation key (a HELLO exchange happened at some point),
the file bytes are sealed before they move: the sender writes an
encrypted copy — format `'CCENC1' ‖ baseNonce(12) ‖` per-1 MiB-chunk
`len(4) ‖ ciphertext ‖ tag(16)`, chunk nonces derived from the base
nonce — and sends that copy instead. Nearby metadata gains
`"enc": true`; the Wi-Fi Direct handshake gains `"enc": true` the
same way. The receiver unseals into the stored file; a payload that
fails authentication is dropped, never saved. Files to peers whose
key was never learned still travel unsealed (the pre-M2 posture).
BLE-path files need no extra work: their packets are sealed by the
frame layer above.

## Security status (v2 / app M2)

**Encrypted by default between M2 builds.** All chat traffic —
messages, group messages, edits, reactions, acks and BLE file
packets — is AES-256-GCM sealed with per-conversation keys from an
X25519 exchange; fast-path file bytes are sealed the same way when
the peer's key is known. Private keys live in the platform keystore.
Links to pre-M2 builds remain plaintext v1 (see "Encryption" for the
interop rule and the honest limits: no forward secrecy, no key
authentication yet).

## Test checklist (two physical phones)

1. Both phones: fresh install → enter different names → grant BT permissions.
2. Both show each other under "+ → Pair with nearby" within ~10 s.
3. Exactly one side shows the link first; no duplicate conversations.
4. Send messages both ways; each shows double-tick (delivered).
5. Kill Bluetooth on one phone → other shows "Out of range"; sending fails
   visibly (red icon), message stays stored.
6. Re-enable → link re-establishes automatically via rescan.
7. 500-char message → arrives complete (chunking works).
8. Send a small image (< 1 MB) → receiver gets a file tile, taps it,
   and the image opens in the platform viewer.
9. Send a file too big for BLE with no fast path available → the
   send is refused / reported as failed rather than going over BLE;
   with a fast path available, the same file goes over Nearby
   Connections / Wi-Fi Direct instead.
10. Group photo: set a photo in Group Info → it shows in the group
    header and groups list on this phone only; the other phone still
    sees the default avatar (photos are not transmitted).
11. Owner-only messaging: owner flips the Send-messages permission
    in Group Info → members see the composer disabled with the
    notice; the owner can still send. A member's send attempt is
    blocked locally.
12. Group permissions: the owner can set Send / Edit info / Add
    members to Everyone or Only owner; non-owners see the settings
    read-only. Edit-info gates the group photo (no rename UI yet);
    Add-members has no flow to gate yet.
13. Group file: send a file from a group chat → every in-range member
    gets it in the group conversation (not in the 1:1 chat).
14. Encryption (two M2 phones): chat both ways, react, edit, delete,
    send a BLE file and a fast-path file — everything arrives intact.
    With a BLE sniffer (e.g. nRF Sniffer) the post-HELLO frames show
    version byte 0x02 and unreadable payloads; only HELLO is readable.
15. Mixed versions: one M2 phone + one pre-M2 phone → chat and files
    work as before (plaintext v1 on that link).
16. Tamper: nothing to do by hand — covered by unit tests
    (`test/m2_crypto_test.dart`: key agreement, tamper rejection,
    file cipher, v2 framing).
17. Read receipts (v0.12): A sends a message; B opens the chat →
    A's ticks turn blue (read) and Message info shows Delivered and
    Read times. A message arriving while B has the chat open is
    receipted at once.
18. Tombstone (v0.12): A deletes a message for everyone → both
    phones show "This message was deleted" in place; the chat-list
    snippet shows the same when it was the latest message.
19. Interaction layer (v0.12, visual pass): swipe a bubble to reply;
    tap a quote to jump to the original; star a message and find it
    under Starred; pin one and tap the banner to jump; search in
    chat and step through matches; select several messages and
    forward/delete them together; the Unread divider sits above the
    first unseen message; *bold* / _italic_ / ~strike~ / `code`
    render formatted; archive a chat from the list (swipe or
    long-press) and find it under Archived; Reply Privately from a
    group message opens the author's 1:1 chat with the quote set.
20. Background receive (v0.13): on phone A enable Background mode
    (Profile tab) and allow notifications; lock the screen / leave
    the app. B sends a message → A shows a message notification;
    opening the app shows the message stored with the right unread
    count. A muted conversation must NOT notify.
21. Background flush (v0.13): with A and B out of range, A sends B
    a text (it shows failed). A enables Background mode and locks
    the screen. Bring the phones together → without opening the
    app on A, the message is delivered (B receives it once, no
    duplicate; A's copy flips to delivered on the ack). Repeat
    with a group message.
22. Reboot recovery (v0.13): A has Background mode on → reboot A
    → without opening the app, B (app open) sees A appear nearby
    again and a message from B reaches A with a notification.
    On Xiaomi/Redmi, repeat after granting Autostart; without it
    the restart may be blocked — the app must say so in the
    Background mode section rather than failing silently.
23. Toggle honesty (v0.13): deny the notification permission when
    switching Background mode on → the mode stays off and Profile
    explains why, with a settings shortcut. With battery
    optimization on (not exempt), the Background mode section
    shows the warning and its button opens the exemption dialog.
24. Service visibility (v0.13): with Background mode on, the
    persistent "Campus Connect is on in the background"
    notification is visible in the shade; switching the mode off
    removes it. Force-stop the app → reopen → the service is
    running again (self-heal) when the mode was left on.
25. Stranger prompt (v0.15): on two phones with NO existing 1:1
    conversation between them AND no group they are both in
    (a shared group makes the peer known — item 31), bring them
    in range — the
    receiving phone shows an Accept / Reject / Block prompt
    naming the requester, and the requester shows a connection
    that does not complete. Before any decision, have the
    requester try to send a message and a group invite: none of
    it may appear (or be stored) on the receiving phone. With
    Background mode on and the app closed, the request instead
    arrives as a "Connection request" notification.
26. Accept (v0.15): tap Accept — the link completes, the
    requester's queued message is delivered, a conversation now
    exists, and later reconnections happen with no prompt.
27. Reject (v0.15): reject a fresh request — the requester's
    connection simply fails (no reason shown anywhere), their
    retries do not re-prompt within ~10 minutes, and after the
    cooldown a new attempt prompts again.
28. Block (v0.15): block from the prompt, and separately from a
    chat (⋮ menu or tapping the chat header), the chat-list
    long-press menu and a group member's row — each time: the
    link drops, the peer's messages / group packets / fast-file
    offers stop landing, their name appears under Profile →
    Blocked peers, and the earlier chat history with them is
    still fully readable.
29. Unblock (v0.15): unblock from Profile → Blocked peers (or a
    blocked chat's banner / ⋮ menu) — the peer connects again
    normally: straight through if a conversation exists, a fresh
    prompt if it never did.
30. Mixed version (v0.15): run one phone on v0.14 and one on
    v0.15 — the v0.15 phone prompts / accepts / rejects / blocks
    as in items 25–28; the v0.14 phone sees only a slow or failed
    connection for held / rejected links (no crash, no wedge),
    and after acceptance the two chat normally.
31. Group co-member (v0.15.1): on two phones that share a group
    but have NO 1:1 conversation with each other, bring them in
    range — NO prompt appears on either phone; the link
    completes and the co-member's group messages land normally,
    and a 1:1 message from them is delivered like any known
    contact's (no conversation row existed before it — the chat
    is created by the message itself, as usual). Then block the
    co-member (from the group member's row): despite the shared
    group, their group packets and 1:1 messages stop landing.
    Unblock them: straight through again while the group is
    still shared.
