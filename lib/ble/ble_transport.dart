import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:flutter/foundation.dart';

import '../core/constants.dart';
import '../core/identity.dart';
import 'ble_protocol.dart';
import 'crypto.dart';
import 'file_transfer.dart';
import 'peer_gate.dart';

/// A nearby phone heard advertising the Campus Connect service.
class NearbyPeer {
  final String shortId;
  String displayName;
  final Peripheral peripheral;
  int rssi;
  DateTime lastSeen;
  bool linkUp;

  NearbyPeer({
    required this.shortId,
    required this.displayName,
    required this.peripheral,
    required this.rssi,
    required this.lastSeen,
    this.linkUp = false,
  });
}

/// One logical chat link to a nearby phone.
///
/// Exactly one link exists per pair of phones (see [BleProtocol] tie-break).
/// The link is keyed by the peer's advertised short id until the HELLO
/// handshake reveals the full user id.
class PeerLink {
  final String shortId;
  String? userId;
  String displayName;
  final bool iAmCentral;
  final Peripheral? peripheral; // set when iAmCentral
  final Central? central; // set when !iAmCentral
  GATTCharacteristic? rxChar; // central-side write target
  GATTCharacteristic? txChar; // central-side notify source
  int chunkSize;
  final FrameReassembler reassembler = FrameReassembler();

  /// M2 per-conversation AES-256 key for this peer, derived from the
  /// X25519 public keys exchanged in HELLO. Null until the exchange
  /// completes — and forever null for pre-M2 peers, whose links stay
  /// plaintext v1.
  SecretKey? conversationKey;

  bool get encrypted => conversationKey != null;

  /// Peer admission (v0.15): true while this link belongs to a
  /// stranger whose connection request the user hasn't answered.
  /// A held link is frozen mid-handshake — on the peripheral side
  /// our HELLO answer hasn't been sent, on the central side the
  /// peer's HELLO hasn't been acted on — and every chat packet
  /// from it is dropped, so nothing is stored or shown before
  /// acceptance. See [PeerGate].
  bool heldByGate = false;

  /// True once this link's HELLO handshake completed and the
  /// link-up event was emitted. A duplicate HELLO on the same
  /// link (rapid reconnect / handshake retry, issue #5) must
  /// not re-emit link-up — that would re-flush the outbox and
  /// re-run admission for a link that never went down.
  bool handshakeComplete = false;

  /// The stranger's HELLO packet, kept while [heldByGate]: the
  /// M2 key exchange runs from it when the user accepts.
  BlePacket? heldHello;

  /// Serialises incoming-payload handling on this link: the peer's
  /// HELLO (which derives [conversationKey]) is always fully
  /// processed before any encrypted payload that follows it.
  Future<void> incomingChain = Future.value();

  PeerLink({
    required this.shortId,
    this.userId,
    required this.displayName,
    required this.iAmCentral,
    this.peripheral,
    this.central,
    this.rxChar,
    this.txChar,
    this.chunkSize = 64,
  });
}

/// Owns the whole BLE layer: advertising + GATT server (peripheral role),
/// scanning + connections (central role), framing, and packet routing.
///
/// Incoming `msg`/`ack` packets are exposed on [incoming]; the chat
/// repository subscribes and persists them. UI observes [peers], [links]
/// and [btState] via [ChangeNotifier].
class BleChatService extends ChangeNotifier {
  final IdentityStore identity;

  /// M2 identity keys (X25519). Loaded/created in [start]; the
  /// private key never leaves the platform keystore (see crypto.dart).
  final IdentityCrypto crypto = IdentityCrypto();

  /// Peer admission + blocking policy (v0.15). The repository
  /// seeds the known/blocked sets from the database and owns the
  /// pending-request list; this service owns the link mechanics
  /// (hold / release / teardown) the decisions need.
  final PeerGate gate = PeerGate();

  /// Called once per NEW held connection request, so the
  /// repository can prompt the user. Set by the repository in
  /// `bind`; may be null before that (nothing can be held before
  /// the repository exists to answer for it — BLE only starts
  /// after bind in both engines).
  void Function(PendingPeerRequest request)? onPendingPeerRequest;

  /// Called when a held request stops being pending through a
  /// path the repository didn't initiate — a send to that peer
  /// implies acceptance (see [sendTo]) — so the repository can
  /// drop its copy of the request and dismiss the prompt state.
  void Function(String userId)? onPendingPeerResolved;

  // Lazy: constructing the platform managers throws on platforms
  // without a BLE implementation (headless widget tests, issue #7).
  // They are only touched from start()/send paths, never at
  // construction, so a fake subclass can stand in for tests.
  late final CentralManager _central = CentralManager();
  late final PeripheralManager _peripheral = PeripheralManager();

  final Map<String, NearbyPeer> _peers = {}; // key: peripheral uuid
  final Map<String, PeerLink> _links = {}; // key: peer shortId
  final Map<String, String> _userIdToShortId = {};
  final Set<String> _connecting = {};
  final Map<String, FrameReassembler> _incomingReassemblers = {};

  final StreamController<BlePacket> _incoming =
      StreamController<BlePacket>.broadcast();
  Stream<BlePacket> get incoming => _incoming.stream;

  /// User ids whose link completed the HELLO handshake (either
  /// role). Emitted once per handshake, including reconnects —
  /// the repository flushes queued outgoing messages on it
  /// (v0.13 outbox), which is what makes background delivery of
  /// previously-failed messages work when a peer comes back
  /// into range.
  final StreamController<String> _linkUp =
      StreamController<String>.broadcast();
  Stream<String> get linkUpEvents => _linkUp.stream;

  final List<StreamSubscription> _subs = [];
  Timer? _pruneTimer;
  Timer? _reconnectTimer;

  /// Collects incoming file-transfer packets (fileStart/fileChunk/
  /// fileEnd) and assembles the file bytes.
  final FileReceiver fileReceiver = FileReceiver();

  late GATTCharacteristic _hostRxChar; // peripheral-side RX
  late GATTCharacteristic _hostTxChar; // peripheral-side TX

  /// The hosted GATT service, kept so [stop] can remove it: the
  /// platform refuses to add a service whose UUID is already
  /// registered, so without the removal a stop → start cycle
  /// (the chat list's pull-to-refresh) died inside [start] at
  /// addService and left the whole BLE stack down.
  GATTService? _hostService;

  bool _running = false;
  bool get isRunning => _running;

  /// True while the radio is down (Bluetooth toggled off, or
  /// permission revoked mid-session — issue #5). Links/peers
  /// are cleared when it goes down; advertising + discovery
  /// are restarted when it comes back, because [start] would
  /// otherwise return early on `_running` and the app would
  /// never scan or advertise again until force-stopped.
  bool _radioDown = false;
  bool get isRadioDown => _radioDown;

  BluetoothLowEnergyState _btState = BluetoothLowEnergyState.unknown;
  BluetoothLowEnergyState get btState => _btState;

  List<NearbyPeer> get peers {
    final list = _peers.values.toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    return list;
  }

  /// Smoothed RSSI per peer (exponential moving average, keyed by
  /// shortId). Raw RSSI jumps several dBm scan to scan as the phone
  /// moves or the signal reflects; the EMA steadies the distance
  /// estimate without hiding real movement.
  final Map<String, double> _smoothedRssi = {};

  /// Rough distance estimate in metres from an RSSI reading, via the
  /// log-distance path-loss model: d = 10 ^ ((txPower − rssi) / 10n).
  /// txPower −59 dBm ≈ RSSI at 1 m, n = 2.0 (free-space-ish). BLE
  /// cannot measure true distance — walls, bodies and reflections
  /// shift RSSI by metres — so treat the number as an estimate.
  static double estimateDistanceMeters(int rssi) {
    const txPower = -59.0;
    const pathLossExponent = 2.0;
    return math.pow(10, (txPower - rssi) / (10 * pathLossExponent))
        .toDouble();
  }

  /// Estimated distance in metres to a connected peer, from their
  /// smoothed advertisement RSSI. Null when no recent advertisement
  /// is known (e.g. the peer is linked but their ads stopped).
  double? distanceToUser(String userId) {
    final shortId = _userIdToShortId[userId];
    if (shortId == null) return null;
    final smoothed = _smoothedRssi[shortId];
    if (smoothed == null) return null;
    return estimateDistanceMeters(smoothed.round());
  }

  List<PeerLink> get links => _links.values.toList();

  PeerLink? linkForUser(String userId) {
    final short = _userIdToShortId[userId];
    return short == null ? null : _links[short];
  }

  BleChatService(this.identity);

  // ---------------------------------------------------------------- start

  Future<void> start() async {
    if (_running) return;

    // M2: load (or create) the X25519 identity key pair so HELLO can
    // carry our public key. A keystore failure must not stop the app
    // starting — links simply stay plaintext v1.
    try {
      await crypto.loadOrCreate();
    } catch (_) {}

    _btState = _central.state;
    _radioDown = _btState != BluetoothLowEnergyState.poweredOn;
    _subs.add(_central.stateChanged.listen((e) {
      _btState = e.state;
      _onRadioStateChanged(e.state);
      notifyListeners();
    }));

    // ---- peripheral role: host the service, advertise it ----
    _hostRxChar = GATTCharacteristic.mutable(
      uuid: BleProtocol.rxUuid,
      properties: [
        GATTCharacteristicProperty.write,
        GATTCharacteristicProperty.writeWithoutResponse,
      ],
      permissions: [GATTCharacteristicPermission.write],
      descriptors: [],
    );
    _hostTxChar = GATTCharacteristic.mutable(
      uuid: BleProtocol.txUuid,
      properties: [GATTCharacteristicProperty.notify],
      permissions: [GATTCharacteristicPermission.read],
      descriptors: [],
    );
    final service = GATTService(
      uuid: BleProtocol.serviceUuid,
      isPrimary: true,
      includedServices: [],
      characteristics: [_hostRxChar, _hostTxChar],
    );
    _hostService = service;
    await _peripheral.addService(service);
    _subs.add(
        _peripheral.characteristicWriteRequested.listen(_onWriteRequested));
    _subs.add(_peripheral.connectionStateChanged.listen(_onPeripheralConn));

    await _startAdvertising();

    // ---- central role: scan for the service ----
    _subs.add(_central.discovered.listen(_onDiscovered));
    _subs.add(_central.connectionStateChanged.listen(_onCentralConn));
    _subs.add(_central.characteristicNotified.listen(_onNotified));
    await _startDiscovery();

    _pruneTimer =
        Timer.periodic(AppConstants.peerPruneInterval, (_) => _prunePeers());
    // Auto-reconnect sweep: retry unlinked peers that are still
    // advertising (covers discovery events the scan may have missed).
    _reconnectTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _retryPendingLinks(),
    );

    _running = true;
    notifyListeners();
  }

  /// Bluetooth toggled off/on or permission revoked/restored
  /// mid-session (issue #5).
  ///
  /// Going down: every link is dead whether the platform
  /// reports each disconnect or not, so link/peer/partial-
  /// transfer state is cleared here — no stale "connected"
  /// peers, no half-received files held in memory, no
  /// reconnect sweep dialling into a dead radio.
  ///
  /// Coming back: advertising and discovery are restarted.
  /// Without this the service stayed `_running` with a dead
  /// scan/advertisement and nearby chat never recovered.
  void _onRadioStateChanged(BluetoothLowEnergyState state) {
    if (state == BluetoothLowEnergyState.poweredOn) {
      if (!_radioDown) return;
      _radioDown = false;
      if (_running) {
        unawaited(_startAdvertising());
        unawaited(_startDiscovery());
      }
      return;
    }
    if (_radioDown) return;
    _radioDown = true;
    _links.clear();
    _peers.clear();
    _connecting.clear();
    _incomingReassemblers.clear();
    _smoothedRssi.clear();
    fileReceiver.clear();
  }

  Future<void> _startDiscovery() async {
    try {
      await _central.startDiscovery(
          serviceUUIDs: [BleProtocol.serviceUuid]);
    } catch (_) {
      // Already discovering, or the radio dropped again — the
      // next state change / sweep retries.
    }
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _links.clear();
    _peers.clear();
    _connecting.clear();
    _incomingReassemblers.clear();
    fileReceiver.clear();
    _pruneTimer?.cancel();
    _reconnectTimer?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    try {
      await _central.stopDiscovery();
    } catch (_) {}
    try {
      await _peripheral.stopAdvertising();
    } catch (_) {}
    // Unregister the hosted service so a later start() can add it
    // again (see _hostService). Best effort: a failure here must
    // not block the rest of the teardown.
    final service = _hostService;
    if (service != null) {
      try {
        await _peripheral.removeService(service);
      } catch (_) {}
      _hostService = null;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(stop());
    unawaited(_incoming.close());
    unawaited(_linkUp.close());
    super.dispose();
  }

  /// (Re)starts advertising our presence. Called at startup and
  /// again after a peripheral-side disconnect: a peripheral stops
  /// advertising while connected and does NOT resume on its own, so
  /// without this the other phone could never re-discover us and
  /// auto-reconnect would be dead.
  Future<void> _startAdvertising() async {
    try {
      await _peripheral.startAdvertising(Advertisement(
        name: BleProtocol.advName(identity.shortId, identity.displayName),
        serviceUUIDs: [BleProtocol.serviceUuid],
        serviceData: {},
        manufacturerSpecificData: [],
      ));
    } catch (_) {
      // Already advertising (or Bluetooth off) — the sweep and the
      // next discovery round will pick it up.
    }
  }

  /// Retries links to peers that are still advertising but unlinked.
  /// Only the tie-break winner (larger shortId) initiates, so exactly
  /// one side dials.
  void _retryPendingLinks() {
    if (!_running || _radioDown) return;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 60));
    for (final peer in _peers.values) {
      if (peer.linkUp) continue;
      if (peer.lastSeen.isBefore(cutoff)) continue;
      if (identity.shortId.compareTo(peer.shortId) <= 0) continue;
      // Blocked / recently rejected peers are never dialled —
      // the gate recognises them from the advertised short id.
      if (gate.dialSuppressed(peer.shortId)) continue;
      unawaited(_connectAsCentral(peer));
    }
  }

  /// Manual reconnect to a peer by user id. Returns true when the
  /// link is up afterwards. False when the peer is not nearby
  /// (no recent advertisement) or the connect failed.
  Future<bool> reconnectTo(String userId) async {
    final shortId = _userIdToShortId[userId];
    if (shortId == null) return false;
    NearbyPeer? peer;
    for (final p in _peers.values) {
      if (p.shortId == shortId) {
        peer = p;
        break;
      }
    }
    if (peer == null) return false;
    await _connectAsCentral(peer);
    return _links.containsKey(shortId);
  }

  /// Our HELLO packet, carrying the M2 X25519 public key when the
  /// identity key pair is available.
  BlePacket _helloPacket() => BlePacket.hello(
        from: identity.userId,
        name: identity.displayName,
        shortId: identity.shortId,
        pubKey: crypto.isReady ? crypto.publicKeyBase64 : null,
      );

  /// Runs the M2 key exchange for [link] from the peer's HELLO:
  /// derives the per-conversation AES key from their public key and
  /// remembers the key for the fast file paths. No-op (the link stays
  /// plaintext) when either side has no key — e.g. a pre-M2 peer.
  Future<void> _deriveLinkKey(PeerLink link, BlePacket hello) async {
    final peerPub = hello.pubKey;
    if (peerPub == null || !crypto.isReady) return;
    final key = await crypto.conversationKey(
      myUserId: identity.userId,
      peerUserId: hello.from,
      peerPublicKeyBase64: peerPub,
    );
    if (key == null) return;
    link.conversationKey = key;
    unawaited(crypto.storePeerPublicKey(hello.from, peerPub));
  }

  // ------------------------------------------------- peer gate (v0.15)

  /// Freezes [link] mid-handshake for a stranger and reports the
  /// request. Nothing from the peer is handled, answered or stored
  /// until [acceptPeer] / [rejectPeer] / a block resolves it.
  void _holdLink(PeerLink link, BlePacket hello) {
    link.heldByGate = true;
    link.heldHello = hello;
    final request = gate.holdFor(
      hello.from,
      hello.name.isEmpty ? link.displayName : hello.name,
    );
    onPendingPeerRequest?.call(request);
    notifyListeners();
  }

  /// The user accepted a held request (or a send to that peer
  /// implied acceptance — see [sendTo]): run the M2 key exchange
  /// from the held HELLO, complete the handshake (the peripheral
  /// side answers HELLO now; the central side sent ours at
  /// connect time), and announce the link-up so the repository
  /// flushes anything queued for this peer.
  Future<void> acceptPeer(String userId) async {
    final wasPending = gate.isPending(userId);
    gate.recordAccept(userId);
    if (wasPending) onPendingPeerResolved?.call(userId);
    final link = linkForUser(userId);
    if (link == null || !link.heldByGate) return;
    link.heldByGate = false;
    final hello = link.heldHello;
    link.heldHello = null;
    if (hello != null) await _deriveLinkKey(link, hello);
    if (!link.iAmCentral) {
      // Answer the handshake so the requester's side completes
      // too (their outbox flush keys off receiving our HELLO).
      await _writeToLink(link, _helloPacket());
    }
    link.handshakeComplete = true;
    if (!_linkUp.isClosed) _linkUp.add(userId);
    notifyListeners();
  }

  /// The user rejected a held request: tear the link down. The
  /// requester sees only a connection that never comes up — no
  /// reason is ever sent. The gate keeps their retries silent
  /// for the reject cooldown.
  void rejectPeer(String userId) {
    gate.recordReject(userId);
    final link = linkForUser(userId);
    if (link != null) unawaited(_teardownLink(link));
  }

  /// Drops a peer's live link after the user blocked them (the
  /// repository records the block in the gate + database first).
  /// Future packets find no link, and their HELLO is refused by
  /// the gate — silently, like everything from a blocked peer.
  Future<void> dropPeerLink(String userId) async {
    final link = linkForUser(userId);
    if (link != null) await _teardownLink(link);
  }

  /// Removes a link and, for the central role, disconnects.
  /// A peripheral cannot force-disconnect a central; dropping our
  /// link state is enough there — the peer's packets find no
  /// link, and its HELLO is refused by the gate.
  Future<void> _teardownLink(PeerLink link) async {
    _links.remove(link.shortId);
    // Partial incoming file from this peer is cleaned up now,
    // not left buffered (issue #5). The sender's failed
    // message offers tap-to-retry.
    final uid = link.userId;
    if (uid != null) fileReceiver.dropTransfersFrom(uid);
    for (final peer in _peers.values) {
      if (peer.shortId == link.shortId) peer.linkUp = false;
    }
    if (link.iAmCentral) {
      final peripheral = link.peripheral;
      if (peripheral != null) {
        try {
          await _central.disconnect(peripheral);
        } catch (_) {}
      }
    } else {
      final central = link.central;
      if (central != null) {
        _incomingReassemblers.remove(central.uuid.toString());
      }
      unawaited(_startAdvertising());
    }
    notifyListeners();
  }

  /// Decrypts (for a v2 encrypted frame) and routes one reassembled
  /// payload from [link]. Undecryptable payloads are dropped silently,
  /// exactly like corrupt frames.
  Future<void> _handlePayload(
      PeerLink link, ReassembledPayload frame) async {
    var payload = frame.bytes;
    if (frame.encrypted) {
      final key = link.conversationKey;
      if (key == null) return; // sealed frame before handshake: drop
      final clear = await IdentityCrypto.decryptPayload(key, payload);
      if (clear == null) return; // tampered / wrong key: drop
      payload = clear;
    }
    await _handlePacket(link, payload, wasEncrypted: frame.encrypted);
  }

  void _onDiscovered(DiscoveredEventArgs e) {
    final parsed = BleProtocol.parseAdvName(e.advertisement.name);
    if (parsed == null) return;
    if (parsed.shortId == identity.shortId) return; // our own advertisement

    final key = e.peripheral.uuid.toString();
    // Smooth the RSSI: raw readings jitter by several dBm per scan.
    final previous = _smoothedRssi[parsed.shortId];
    _smoothedRssi[parsed.shortId] = previous == null
        ? e.rssi.toDouble()
        : previous * 0.7 + e.rssi * 0.3;
    final existing = _peers[key];
    if (existing != null) {
      existing.rssi = e.rssi;
      existing.lastSeen = DateTime.now();
      if (parsed.displayName.isNotEmpty) {
        existing.displayName = parsed.displayName;
      }
    } else {
      _peers[key] = NearbyPeer(
        shortId: parsed.shortId,
        displayName:
            parsed.displayName.isEmpty ? 'Campus user' : parsed.displayName,
        peripheral: e.peripheral,
        rssi: e.rssi,
        lastSeen: DateTime.now(),
        linkUp: _links.containsKey(parsed.shortId),
      );
    }

    // Deterministic tie-break: the larger short id connects as central.
    // Blocked / recently rejected peers are not dialled at all.
    if (identity.shortId.compareTo(parsed.shortId) > 0 &&
        !gate.dialSuppressed(parsed.shortId)) {
      unawaited(_connectAsCentral(_peers[key]!));
    }
    notifyListeners();
  }

  void _prunePeers() {
    final cutoff =
        DateTime.now().subtract(AppConstants.peerStaleAfter);
    final removedShortIds = <String>{};
    _peers.removeWhere((_, p) {
      final stale = p.lastSeen.isBefore(cutoff) && !p.linkUp;
      if (stale) removedShortIds.add(p.shortId);
      return stale;
    });
    // Drop user-id mappings that point at pruned peers so
    // reconnectTo() reports "not nearby" instead of chasing ghosts.
    _userIdToShortId
        .removeWhere((_, shortId) => removedShortIds.contains(shortId));
    notifyListeners();
  }

  // ------------------------------------------------------- central role TX

  Future<void> _connectAsCentral(NearbyPeer peer) async {
    if (_radioDown) return; // radio off: don't dial into the void
    final pkey = peer.peripheral.uuid.toString();
    if (_connecting.contains(pkey) || _links.containsKey(peer.shortId)) return;
    _connecting.add(pkey);
    try {
      await _central.connect(peer.peripheral);
      try {
        await _central.requestMTU(peer.peripheral, mtu: 512);
      } catch (_) {
        // MTU negotiation is best-effort; chunking still works at 23.
      }
      final services = await _central.discoverGATT(peer.peripheral);
      final svcUuid = BleProtocol.serviceUuid.toString();
      final svc = services.firstWhere(
        (s) => s.uuid.toString() == svcUuid,
        orElse: () => throw StateError('Campus Connect service not found'),
      );
      final rxUuid = BleProtocol.rxUuid.toString();
      final txUuid = BleProtocol.txUuid.toString();
      final rx = svc.characteristics
          .firstWhere((c) => c.uuid.toString() == rxUuid);
      final tx = svc.characteristics
          .firstWhere((c) => c.uuid.toString() == txUuid);

      await _central.setCharacteristicNotifyState(peer.peripheral, tx,
          state: true);

      var chunk = 64;
      try {
        final maxWrite = await _central.getMaximumWriteLength(
          peer.peripheral,
          type: GATTCharacteristicWriteType.withResponse,
        );
        chunk = (maxWrite - BleProtocol.frameHeaderLength).clamp(16, 512).toInt();
      } catch (_) {}

      final link = PeerLink(
        shortId: peer.shortId,
        displayName: peer.displayName,
        iAmCentral: true,
        peripheral: peer.peripheral,
        rxChar: rx,
        txChar: tx,
        chunkSize: chunk,
      );
      _links[peer.shortId] = link;
      peer.linkUp = true;

      await _writeToLink(link, _helloPacket());
      notifyListeners();
    } catch (_) {
      // Link failed; the next discovery round will retry.
      try {
        await _central.disconnect(peer.peripheral);
      } catch (_) {}
    } finally {
      _connecting.remove(pkey);
    }
  }

  void _onCentralConn(PeripheralConnectionStateChangedEventArgs e) {
    if (e.state == ConnectionState.disconnected) {
      final pkey = e.peripheral.uuid.toString();
      PeerLink? dead;
      for (final link in _links.values) {
        if (link.iAmCentral &&
            link.peripheral?.uuid.toString() == pkey) {
          dead = link;
          break;
        }
      }
      if (dead != null) {
        _links.remove(dead.shortId);
        final deadUid = dead.userId;
        if (deadUid != null) {
          fileReceiver.dropTransfersFrom(deadUid);
        }
        // Keep the userId → shortId mapping: reconnectTo() needs it
        // to find this peer again. _prunePeers clears it once the
        // peer is gone for good.
        for (final peer in _peers.values) {
          if (peer.shortId == dead.shortId) peer.linkUp = false;
        }
        notifyListeners();
      }
    }
  }

  void _onNotified(GATTCharacteristicNotifiedEventArgs e) {
    if (e.characteristic.uuid.toString() != BleProtocol.txUuid.toString()) {
      return;
    }
    final pkey = e.peripheral.uuid.toString();
    PeerLink? found;
    for (final l in _links.values) {
      if (l.iAmCentral && l.peripheral?.uuid.toString() == pkey) {
        found = l;
        break;
      }
    }
    // Final alias: the closures below capture the link, and Dart only
    // promotes final locals after a null check.
    final link = found;
    if (link == null) return;
    final frame = link.reassembler.add(e.value);
    if (frame != null) {
      // Chain the handling so the HELLO that derives the link's key
      // is fully processed before any sealed payload behind it. The
      // onError arm keeps one bad payload from wedging the chain.
      link.incomingChain = link.incomingChain.then(
        (_) => _handlePayload(link, frame),
        onError: (_) => _handlePayload(link, frame),
      );
    }
  }

  // ---------------------------------------------------- peripheral role RX

  Future<void> _onWriteRequested(
      GATTCharacteristicWriteRequestedEventArgs e) async {
    try {
      await _peripheral.respondWriteRequest(e.request);
    } catch (_) {
      // Best effort: a failed response just means the central retries.
    }
    if (e.characteristic.uuid.toString() != BleProtocol.rxUuid.toString()) {
      return;
    }
    final ckey = e.central.uuid.toString();
    final reassembler =
        _incomingReassemblers.putIfAbsent(ckey, () => FrameReassembler());
    final frame = reassembler.add(e.request.value);
    if (frame == null) return;

    var link = _linkForCentral(ckey);

    // A sealed (v2) payload can only arrive once the link exists and
    // its key was derived from the plaintext HELLO that created it.
    var payload = frame.bytes;
    if (frame.encrypted) {
      final key = link?.conversationKey;
      if (key == null) return;
      final clear = await IdentityCrypto.decryptPayload(key, payload);
      if (clear == null) return; // tampered / wrong key: drop
      payload = clear;
    }

    BlePacket packet;
    try {
      packet = BlePacket.decode(payload);
    } catch (_) {
      return;
    }
    if (packet.from == identity.userId) return;
    if (!packet.withinPayloadLimits) return;

    if (link == null) {
      // First contact on this link must be a HELLO carrying the short id.
      if (packet.type != 'hello' ||
          packet.shortId == null ||
          packet.shortId!.isEmpty) {
        return;
      }
      // Peer admission (v0.15): a blocked peer — or one inside
      // the reject cooldown — gets nothing: no link, no HELLO
      // answer, no trace. They see only a connection that never
      // comes up.
      final admission = gate.admissionFor(packet.from);
      if (admission == PeerAdmission.blocked ||
          admission == PeerAdmission.rejected) {
        return;
      }
      var chunk = 64;
      try {
        final maxNotify =
            await _peripheral.getMaximumNotifyLength(e.central);
        chunk = (maxNotify - BleProtocol.frameHeaderLength).clamp(16, 512).toInt();
      } catch (_) {}
      link = PeerLink(
        shortId: packet.shortId!,
        userId: packet.from,
        displayName: packet.name.isEmpty ? 'Campus user' : packet.name,
        iAmCentral: false,
        central: e.central,
        chunkSize: chunk,
      );
      _links[link.shortId] = link;
      _userIdToShortId[packet.from] = link.shortId;
      if (admission == PeerAdmission.needsApproval) {
        // Stranger: freeze the link mid-handshake and ask the
        // user. The key exchange and our HELLO answer wait for
        // acceptance (see acceptPeer).
        _holdLink(link, packet);
        return;
      }
      // M2: derive the conversation key BEFORE answering, so anything
      // the peer sends after our HELLO can already be sealed.
      await _deriveLinkKey(link, packet);
      // Answer the handshake so the central learns our full identity.
      await _writeToLink(link, _helloPacket());
      notifyListeners();
    }
    // A held link's packets are dropped until the user decides:
    // nothing is stored, shown or acked before acceptance.
    if (link.heldByGate) return;
    await _handlePacket(link, payload, wasEncrypted: frame.encrypted);
  }

  PeerLink? _linkForCentral(String centralKey) {
    for (final link in _links.values) {
      if (!link.iAmCentral && link.central?.uuid.toString() == centralKey) {
        return link;
      }
    }
    return null;
  }

  void _onPeripheralConn(CentralConnectionStateChangedEventArgs e) {
    if (e.state == ConnectionState.disconnected) {
      final ckey = e.central.uuid.toString();
      final link = _linkForCentral(ckey);
      if (link != null) {
        _links.remove(link.shortId);
        final linkUid = link.userId;
        if (linkUid != null) {
          fileReceiver.dropTransfersFrom(linkUid);
        }
        // Keep the userId → shortId mapping (see _onCentralConn):
        // reconnectTo() needs it to find this peer again.
        _incomingReassemblers.remove(ckey);
        for (final peer in _peers.values) {
          if (peer.shortId == link.shortId) peer.linkUp = false;
        }
        // Restart advertising: a peripheral stops advertising while
        // connected and does not resume on its own. Without this the
        // other phone can never re-discover us.
        unawaited(_startAdvertising());
        notifyListeners();
      }
    }
  }

  // -------------------------------------------------------------- packets

  Future<void> _handlePacket(PeerLink link, Uint8List payload,
      {bool wasEncrypted = false}) async {
    late BlePacket packet;
    try {
      packet = BlePacket.decode(payload);
    } catch (_) {
      return;
    }
    if (packet.from == identity.userId) return; // ignore our own echo

    // Payload limits (issue #9): an oversized packet is dropped
    // whole — not stored, not acked. Legitimate senders enforce
    // the same limits in their composer, so this only fires for
    // a buggy or hostile peer.
    if (!packet.withinPayloadLimits) return;

    // Downgrade guard: once this link has a conversation key, the
    // only plaintext packet still accepted is HELLO (a handshake
    // retry). Everything else must arrive sealed — a plaintext msg
    // here means a downgrade attempt or a confused peer; drop it.
    if (!wasEncrypted && link.encrypted && packet.type != 'hello') {
      return;
    }

    // Learn / refresh the peer's full identity.
    if (link.userId == null) {
      link.userId = packet.from;
      _userIdToShortId[packet.from] = link.shortId;
    }
    if (packet.name.isNotEmpty && packet.name != link.displayName) {
      link.displayName = packet.name;
    }

    // Peer gate (v0.15): a blocked peer's packets are dropped
    // wherever they surface, and any live link is torn down. A
    // held link (connection request still unanswered) handles
    // nothing at all — no storage, no acks, no UI.
    if (gate.isBlocked(packet.from)) {
      unawaited(_teardownLink(link));
      return;
    }
    if (link.heldByGate) return;

    switch (packet.type) {
      case 'hello':
        // Duplicate HELLO on an established link (rapid
        // reconnect / handshake retry, issue #5): admission,
        // key exchange and the link-up flush already ran for
        // this link — running them again only duplicates work.
        if (link.handshakeComplete) break;
        // Peer admission (v0.15), central side: this HELLO is
        // where the peer's identity becomes known (the link was
        // dialled from an advertisement, which carries only the
        // short id). A stranger's link is held here — the key
        // exchange and the link-up event wait for the user.
        final admission = gate.admissionFor(packet.from);
        if (admission == PeerAdmission.needsApproval) {
          _holdLink(link, packet);
          break;
        }
        if (admission != PeerAdmission.known) {
          // Inside the reject cooldown (blocked is handled
          // above): end the link without a word.
          unawaited(_teardownLink(link));
          break;
        }
        // M2 key exchange: when this HELLO carried the peer's X25519
        // public key, derive the conversation key — everything after
        // this point on the link is AES-GCM sealed.
        if (!link.encrypted) await _deriveLinkKey(link, packet);
        // The handshake is complete: tell the repository so it can
        // flush any queued outgoing messages for this peer (v0.13).
        link.handshakeComplete = true;
        final uid = link.userId;
        if (uid != null && !_linkUp.isClosed) _linkUp.add(uid);
        break;
      case 'msg':
        _incoming.add(packet);
        unawaited(_writeToLink(
            link,
            BlePacket.ack(
              forId: packet.id,
              from: identity.userId,
              name: identity.displayName,
            )));
        break;
      case 'ack':
        _incoming.add(packet);
        break;
      case 'bye':
        break;
      case 'fileStart':
        fileReceiver.handleStart(packet);
        break;
      case 'fileChunk':
        fileReceiver.handleChunk(packet);
        break;
      case 'fileEnd':
        unawaited(_finishIncomingFile(link, packet));
        break;
      case 'groupMsg':
        _incoming.add(packet);
        unawaited(_writeToLink(
            link,
            BlePacket.ack(
              forId: packet.id,
              from: identity.userId,
              name: identity.displayName,
            )));
        break;
      case 'groupUpdate':
        // Owner-only group settings (see BlePacket.groupUpdate).
        // The repository applies it only when the sender is the owner.
        _incoming.add(packet);
        unawaited(_writeToLink(
            link,
            BlePacket.ack(
              forId: packet.id,
              from: identity.userId,
              name: identity.displayName,
            )));
        break;
      case 'edit':
      case 'delete':
      case 'react':
        // Message actions: apply on the receiver, ack like a message.
        _incoming.add(packet);
        unawaited(_writeToLink(
            link,
            BlePacket.ack(
              forId: packet.id,
              from: identity.userId,
              name: identity.displayName,
            )));
        break;
      case 'read':
        // Read receipt: hand to the repository. Receipts are never
        // acked themselves (that would ping-pong forever).
        _incoming.add(packet);
        break;
    }
    notifyListeners();
  }

  /// Assembles an incoming file transfer, saves it, emits a synthetic
  /// `file` packet for the repository, and acks the transfer id so the
  /// sender can mark its file message delivered.
  Future<void> _finishIncomingFile(PeerLink link, BlePacket packet) async {
    final completed = fileReceiver.handleEnd(packet);
    if (completed == null) return; // incomplete or corrupt transfer
    late final String path;
    try {
      path = await FileStorage.saveIncoming(
        fileName: completed.fileName,
        bytes: completed.bytes,
      );
    } catch (_) {
      return;
    }
    _incoming.add(BlePacket.file(
      transferId: packet.id,
      from: completed.from,
      name: completed.name,
      ts: completed.ts,
      fileName: completed.fileName,
      fileSize: completed.fileSize,
      mimeType: completed.mimeType,
      filePath: path,
      groupId: completed.groupId,
    ));
    await _writeToLink(
        link,
        BlePacket.ack(
          forId: packet.id,
          from: identity.userId,
          name: identity.displayName,
        ));
  }

  Future<void> _writeToLink(PeerLink link, BlePacket packet) async {
    // M2: seal every post-handshake packet when the link has a
    // conversation key; sealed payloads travel in v2 frames. HELLO
    // itself always stays plaintext (it carries the key exchange).
    var payload = packet.encode();
    var version = BleProtocol.frameVersion;
    final key = link.conversationKey;
    if (key != null && packet.type != 'hello') {
      payload = await IdentityCrypto.encryptPayload(key, payload);
      version = BleProtocol.frameVersionEncrypted;
    }
    final frames = FrameCodec.encode(payload,
        chunkSize: link.chunkSize, version: version);
    if (link.iAmCentral) {
      final peripheral = link.peripheral!;
      final rx = link.rxChar!;
      for (final frame in frames) {
        await _central.writeCharacteristic(
          peripheral,
          rx,
          value: frame,
          type: GATTCharacteristicWriteType.withResponse,
        );
      }
    } else {
      final central = link.central!;
      for (final frame in frames) {
        await _peripheral.notifyCharacteristic(
          central,
          _hostTxChar,
          value: frame,
        );
      }
    }
  }

  /// Sends [packet] to the phone owned by [userId].
  /// Returns false when there is no live link to that user.
  Future<bool> sendTo(String userId, BlePacket packet) async {
    // Sending to a peer IS accepting them: if their connection
    // request is still held (the user found them in the nearby
    // list and wrote first), release the hold before writing, so
    // the key exchange completes and this packet travels sealed
    // like any other post-handshake packet.
    if (gate.isPending(userId)) {
      await acceptPeer(userId);
    }
    final link = linkForUser(userId);
    if (link == null) return false;
    try {
      await _writeToLink(link, packet);
      return true;
    } catch (_) {
      return false;
    }
  }
}
