import 'package:flutter_test/flutter_test.dart';

import 'package:campus_connect/ble/peer_gate.dart';

/// Peer admission + blocking (v0.15; group co-membership v0.15.1):
/// the gate policy that the BLE transport enforces at the HELLO
/// handshake — strangers are held for an Accept / Reject / Block
/// decision, known peers (a 1:1 conversation, or anyone sharing
/// a group with us) go straight through, blocked peers are
/// dropped silently, and a rejected peer's retries stay silent
/// for the cooldown. The radio mechanics (holding a link,
/// tearing it down) are covered by the two-phone checklist in
/// docs/PROTOCOL.md; everything decidable without a radio is
/// pinned here.
void main() {
  const alice = 'aaaaaaaa-1111-4000-8000-000000000001';
  const bob = 'bbbbbbbb-2222-4000-8000-000000000002';

  late DateTime now;
  late PeerGate gate;

  setUp(() {
    now = DateTime(2026, 12, 5, 12, 0);
    gate = PeerGate(clock: () => now);
  });

  group('shortIdFor', () {
    test('derives the advertised short id from a user id', () {
      // IdentityStore.shortId: first 8 hex chars, dashes removed.
      expect(PeerGate.shortIdFor(alice), 'aaaaaaaa');
      expect(PeerGate.shortIdFor(bob), 'bbbbbbbb');
    });
  });

  group('admission', () {
    test('a stranger needs approval', () {
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
    });

    test('a known peer goes straight through', () {
      gate.seed(knownUserIds: [alice]);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('markKnown admits without a prompt decision', () {
      gate.markKnown(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('blocked wins over known', () {
      gate.seed(knownUserIds: [alice]);
      gate.recordBlock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.blocked);
      expect(gate.isBlocked(alice), isTrue);
    });
  });

  group('pending requests', () {
    test('hold registers one request per peer', () {
      final first = gate.holdFor(alice, 'Alice');
      final again = gate.holdFor(alice, 'Alice');
      expect(identical(first, again), isTrue);
      expect(gate.pendingRequests, hasLength(1));
      expect(gate.isPending(alice), isTrue);
      expect(gate.pendingFor(alice)?.displayName, 'Alice');
      // Still a stranger until the user decides.
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
    });

    test('accept makes the peer known and clears the request', () {
      gate.holdFor(alice, 'Alice');
      gate.recordAccept(alice);
      expect(gate.isPending(alice), isFalse);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('block clears a pending request', () {
      gate.holdFor(alice, 'Alice');
      gate.recordBlock(alice);
      expect(gate.isPending(alice), isFalse);
      expect(gate.admissionFor(alice), PeerAdmission.blocked);
    });
  });

  group('reject cooldown', () {
    test('a rejected peer is silent during the cooldown', () {
      gate.holdFor(alice, 'Alice');
      gate.recordReject(alice);
      expect(gate.admissionFor(alice), PeerAdmission.rejected);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(alice)), isTrue);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(bob)), isFalse);
    });

    test('after the cooldown the peer may ask again', () {
      gate.recordReject(alice);
      now = now.add(PeerGate.defaultRejectCooldown +
          const Duration(seconds: 1));
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(alice)), isFalse);
    });

    test('accepting clears a previous rejection', () {
      gate.recordReject(alice);
      gate.recordAccept(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });
  });

  group('block / unblock', () {
    test('a blocked stranger stays blocked until unblocked', () {
      gate.recordBlock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.blocked);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(alice)), isTrue);
      gate.recordUnblock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(alice)), isFalse);
    });

    test('unblocking a known peer restores straight-through', () {
      gate.seed(knownUserIds: [alice]);
      gate.recordBlock(alice);
      gate.recordUnblock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('seed replaces both sets', () {
      gate.seed(knownUserIds: [alice], blockedUserIds: [bob]);
      expect(gate.admissionFor(alice), PeerAdmission.known);
      expect(gate.admissionFor(bob), PeerAdmission.blocked);
      gate.seed();
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
      expect(gate.admissionFor(bob), PeerAdmission.needsApproval);
    });
  });

  group('group co-membership (v0.15.1)', () {
    // The repository's live lookup, faked with a mutable set:
    // adding/removing an id mid-test is exactly what a group
    // gaining/losing the peer looks like at connect time.
    late Set<String> groupPeers;

    setUp(() {
      groupPeers = {};
      gate.sharesGroupWith = (userId) => groupPeers.contains(userId);
    });

    test('a group co-member is admitted without a prompt', () {
      groupPeers.add(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
      // A true stranger still prompts.
      expect(gate.admissionFor(bob), PeerAdmission.needsApproval);
    });

    test('co-membership mints no conversation: once the last '
        'shared group stops listing the peer, they need approval '
        'again', () {
      groupPeers.add(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
      groupPeers.remove(alice);
      expect(gate.admissionFor(alice), PeerAdmission.needsApproval);
    });

    test('a blocked group co-member stays fully blocked', () {
      groupPeers.add(alice);
      gate.recordBlock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.blocked);
      expect(gate.isBlocked(alice), isTrue);
      expect(gate.dialSuppressed(PeerGate.shortIdFor(alice)), isTrue);
    });

    test('unblocking a group co-member restores straight-through',
        () {
      groupPeers.add(alice);
      gate.recordBlock(alice);
      gate.recordUnblock(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('group membership beats an active reject cooldown', () {
      gate.recordReject(alice);
      expect(gate.admissionFor(alice), PeerAdmission.rejected);
      groupPeers.add(alice);
      expect(gate.admissionFor(alice), PeerAdmission.known);
    });

    test('with no lookup supplied, a peer is judged on the sets '
        'alone', () {
      final bare = PeerGate(clock: () => now);
      expect(bare.admissionFor(alice), PeerAdmission.needsApproval);
      bare.seed(knownUserIds: [alice]);
      expect(bare.admissionFor(alice), PeerAdmission.known);
    });
  });
}
