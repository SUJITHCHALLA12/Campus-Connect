/// Peer admission gate (v0.15): decides what happens when a phone
/// we may not know tries to link with us, and who is blocked.
///
/// The rule set, in priority order:
///   * **blocked** — the user blocked this peer. Every packet and
///     connection attempt from them is dropped silently, forever,
///     until the user unblocks them (Profile → Blocked peers).
///   * **known** — we already have a 1:1 conversation with this
///     peer (or accepted them before, which creates one), OR we
///     share at least one group with them (v0.15.1 — Sujith's
///     call: "anyone in group is fine"). Links proceed exactly as
///     they always have. Group co-membership is looked up live
///     (see [sharesGroupWith]), never copied into the known set:
///     it mints no conversation, and a peer whose last shared
///     group stops listing them is a stranger again.
///   * **rejected** — the user rejected this peer's request a
///     moment ago. For a short cooldown their retries are dropped
///     silently too, so a phone that keeps re-dialling cannot spam
///     the prompt. After the cooldown a fresh attempt asks again.
///   * **needsApproval** — a stranger. The link is HELD at the
///     HELLO handshake (see ble_transport.dart): no key is derived,
///     no HELLO is answered, no chat packet is handled, until the
///     user picks Accept / Reject / Block in the prompt.
///
/// This class is pure Dart on purpose: the whole policy is
/// unit-testable without a radio (test/peer_gate_test.dart). The
/// transport owns the BLE mechanics of holding / tearing down a
/// link; the repository owns persistence (the blocked list lives
/// in the database, schema v7), seeds the known/blocked sets into
/// the gate at startup, and supplies the live group lookup.
library;

/// What the gate decided for one peer.
enum PeerAdmission {
  /// We know this peer — a 1:1 conversation, or a shared group
  /// (v0.15.1) — proceed as always.
  known,

  /// Stranger — hold the link and ask the user.
  needsApproval,

  /// Blocked by the user — drop everything, silently.
  blocked,

  /// Rejected recently — drop silently until the cooldown ends.
  rejected,
}

/// The user's answer to a connection-request prompt.
enum PeerDecision { accept, reject, block }

/// One outstanding connection request: a stranger whose link is
/// being held while the user decides.
class PendingPeerRequest {
  final String userId;
  final String displayName;
  final DateTime requestedAt;

  const PendingPeerRequest({
    required this.userId,
    required this.displayName,
    required this.requestedAt,
  });
}

class PeerGate {
  /// How long a rejected peer's retries stay silent. Long enough
  /// to stop the auto-reconnect sweep (10 s) from re-prompting,
  /// short enough that a genuine second attempt later in the day
  /// asks again.
  static const Duration defaultRejectCooldown = Duration(minutes: 10);

  final DateTime Function() _clock;
  final Duration rejectCooldown;

  final Set<String> _knownUserIds = {};
  final Set<String> _blockedUserIds = {};
  final Map<String, PendingPeerRequest> _pending = {};
  final Map<String, DateTime> _rejectedAt = {};

  /// Live group co-membership lookup, supplied by the repository
  /// (it owns the group list). Consulted on every [admissionFor]
  /// call — deliberately NOT cached in a set — so the verdict
  /// always reflects the groups as they are at connect time: a
  /// peer who has joined a shared group is admitted from their
  /// next link, and one whose last shared group stops listing
  /// them is a stranger again. Co-membership never mints a
  /// conversation row and never enters [_knownUserIds]; blocking
  /// still wins over it (the blocked check runs first).
  bool Function(String userId)? sharesGroupWith;

  PeerGate({
    DateTime Function()? clock,
    this.rejectCooldown = defaultRejectCooldown,
  }) : _clock = clock ?? DateTime.now;

  /// The advertised short id for a user id — the first 8 hex chars
  /// of the id with dashes removed. Mirrors [IdentityStore.shortId]
  /// exactly; the transport uses it to recognise a blocked or
  /// recently-rejected peer from its advertisement alone, before
  /// any HELLO arrives.
  static String shortIdFor(String userId) {
    final flat = userId.replaceAll('-', '');
    return flat.length <= 8 ? flat : flat.substring(0, 8);
  }

  /// Replaces the known/blocked sets (repository seeds them from
  /// the database at startup).
  void seed({
    Iterable<String> knownUserIds = const [],
    Iterable<String> blockedUserIds = const [],
  }) {
    _knownUserIds
      ..clear()
      ..addAll(knownUserIds);
    _blockedUserIds
      ..clear()
      ..addAll(blockedUserIds);
  }

  /// The admission verdict for [userId] right now. Order:
  /// blocked > known (1:1 conversation or group co-member) >
  /// rejected (cooldown) > needsApproval.
  PeerAdmission admissionFor(String userId) {
    if (_blockedUserIds.contains(userId)) return PeerAdmission.blocked;
    if (_knownUserIds.contains(userId) || _isGroupPeer(userId)) {
      return PeerAdmission.known;
    }
    final rejectedAt = _rejectedAt[userId];
    if (rejectedAt != null &&
        _clock().difference(rejectedAt) < rejectCooldown) {
      return PeerAdmission.rejected;
    }
    return PeerAdmission.needsApproval;
  }

  bool isBlocked(String userId) => _blockedUserIds.contains(userId);

  /// True when [userId] currently shares at least one group with
  /// us, per the repository's live lookup (false when no lookup
  /// was supplied).
  bool _isGroupPeer(String userId) => sharesGroupWith?.call(userId) ?? false;

  bool isPending(String userId) => _pending.containsKey(userId);

  PendingPeerRequest? pendingFor(String userId) => _pending[userId];

  List<PendingPeerRequest> get pendingRequests =>
      _pending.values.toList()
        ..sort((a, b) => a.requestedAt.compareTo(b.requestedAt));

  /// Registers (or returns the existing) held request for a
  /// stranger whose HELLO just arrived.
  PendingPeerRequest holdFor(String userId, String displayName) {
    return _pending.putIfAbsent(
      userId,
      () => PendingPeerRequest(
        userId: userId,
        displayName: displayName,
        requestedAt: _clock(),
      ),
    );
  }

  /// The user accepted: the peer is known from now on (accepting
  /// also creates their conversation row — see ChatRepository).
  void recordAccept(String userId) {
    _pending.remove(userId);
    _rejectedAt.remove(userId);
    _knownUserIds.add(userId);
  }

  /// The user rejected: drop this link, and keep the peer's
  /// retries silent for [rejectCooldown].
  void recordReject(String userId) {
    _pending.remove(userId);
    _rejectedAt[userId] = _clock();
  }

  /// The user blocked: drop everything from this peer until
  /// unblocked. Blocking wins over known — a blocked peer who has
  /// a conversation (or shares a group) is still blocked (their
  /// history stays, their packets don't land). Unblocking
  /// restores the known state.
  void recordBlock(String userId) {
    _pending.remove(userId);
    _rejectedAt.remove(userId);
    _blockedUserIds.add(userId);
  }

  /// The user unblocked: the peer goes back to whatever they were
  /// before — known when a conversation (or a shared group)
  /// exists, a stranger who will be asked about otherwise.
  void recordUnblock(String userId) {
    _blockedUserIds.remove(userId);
  }

  /// Marks a peer known without a prompt decision — the user
  /// started a conversation with them from the nearby list, which
  /// is its own act of acceptance.
  void markKnown(String userId) {
    _knownUserIds.add(userId);
  }

  /// True when the transport should not even dial the peer behind
  /// [shortId]: they are blocked, or inside the reject cooldown.
  /// Checked from advertisements, before any connection exists.
  bool dialSuppressed(String shortId) {
    for (final userId in _blockedUserIds) {
      if (shortIdFor(userId) == shortId) return true;
    }
    final now = _clock();
    for (final entry in _rejectedAt.entries) {
      if (now.difference(entry.value) < rejectCooldown &&
          shortIdFor(entry.key) == shortId) {
        return true;
      }
    }
    return false;
  }
}
