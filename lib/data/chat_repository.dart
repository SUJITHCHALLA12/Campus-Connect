import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../ble/ble_protocol.dart';
import '../ble/ble_transport.dart';
import '../ble/peer_gate.dart';
import '../core/identity.dart';
import 'group_permissions.dart';
import 'message_retry.dart';
import 'models.dart';

/// A stored incoming message, announced for background
/// notifications (v0.13). The background-mode service listens and
/// posts a system notification when the app is not in the
/// foreground; the UI itself never uses this.
class IncomingNotice {
  /// Conversation (peer user id) or group id the message landed in.
  final String conversationId;

  /// Notification title: the peer's name, or the group name.
  final String title;

  /// One-line preview (group messages are prefixed with the
  /// sender's name).
  final String preview;

  /// The conversation is muted — the listener must not alert.
  final bool muted;

  const IncomingNotice({
    required this.conversationId,
    required this.title,
    required this.preview,
    required this.muted,
  });
}

/// Persists chats and exposes them to the UI.
///
/// Subscribes to [BleChatService.incoming]: received `msg` packets are
/// stored (and the conversation's unread count bumped unless that chat is
/// open); `ack` packets flip the matching outgoing message to delivered;
/// `file` packets (emitted by the transport after an incoming file is
/// saved) are stored as file messages.
class ChatRepository extends ChangeNotifier {
  late Database _db;
  StreamSubscription<BlePacket>? _bleSub;
  StreamSubscription<String>? _linkUpSub;
  IdentityStore? _identity;
  BleChatService? _ble;

  /// Stored incoming messages, announced for background
  /// notifications (see [IncomingNotice]).
  final StreamController<IncomingNotice> _notices =
      StreamController<IncomingNotice>.broadcast();
  Stream<IncomingNotice> get incomingNotices => _notices.stream;

  /// Blocked peers (v0.15), loaded from the `blocked_peers`
  /// table at startup and kept in step with it by
  /// [blockPeer] / [unblockPeer].
  List<BlockedPeer> _blockedPeers = [];
  List<BlockedPeer> get blockedPeers => _blockedPeers;

  bool isBlocked(String userId) =>
      _blockedPeers.any((b) => b.userId == userId);

  /// Connection requests currently held for the user's decision
  /// (v0.15). In-memory only: if the app restarts, the link is
  /// gone anyway and the peer's next attempt asks again.
  final List<PendingPeerRequest> _pendingRequests = [];
  List<PendingPeerRequest> get pendingPeerRequests =>
      List.unmodifiable(_pendingRequests);

  /// New held requests, announced so background mode can post a
  /// system notification while the app is not in the foreground.
  final StreamController<PendingPeerRequest> _requestNotices =
      StreamController<PendingPeerRequest>.broadcast();
  Stream<PendingPeerRequest> get peerRequestNotices =>
      _requestNotices.stream;

  /// Peers/groups with an outbox flush currently running, so a
  /// reconnect storm can't flush the same queue twice at once.
  final Set<String> _flushing = {};

  /// Exponential-backoff retries for failed text messages
  /// (issue #8), keyed by peer user id. See [MessageRetryScheduler].
  final MessageRetryScheduler _retryScheduler = MessageRetryScheduler();

  /// True while any outbox flush is running. Message deletion
  /// during a flush must not cancel the retry episode — the
  /// flush itself deletes and recreates failed rows.
  bool get _flushInProgress => _flushing.isNotEmpty;

  /// Schedules an automatic backoff retry of the outbox for
  /// [peerUserId] after a send failure (issue #8). Bounded by
  /// [RetryBackoff.maxAttempts]; after that the message stays
  /// failed for manual tap-to-retry / the next link-up flush.
  void scheduleOutboxRetry(String peerUserId) {
    if (isBlocked(peerUserId)) return;
    _retryScheduler.schedule(
      peerUserId,
      () => flushOutboxFor(peerUserId),
    );
  }

  /// Group variant: a group message flushes via any member's
  /// link, so schedule a retry against each member.
  void scheduleGroupOutboxRetry(Iterable<String> memberIds) {
    for (final memberId in memberIds) {
      scheduleOutboxRetry(memberId);
    }
  }

  /// Cancels pending automatic retries for [peerUserId]
  /// (permanent disconnect: blocked, or queue drained).
  void cancelOutboxRetry(String peerUserId) {
    _retryScheduler.cancel(peerUserId);
  }

  /// Message ids a read receipt has already been sent for this
  /// session, so reopening a chat doesn't re-flood the link.
  final Set<String> _receiptsSent = {};

  List<Conversation> _conversations = [];
  List<Conversation> get conversations => _conversations;

  List<Group> _groups = [];
  List<Group> get groups => _groups;

  final Map<String, List<ChatMessage>> _messageCache = {};

  /// Live send progress per outgoing file message id (0.0–1.0).
  /// The chat screen reads this to render the progress bar.
  final Map<String, double> fileProgress = {};

  void updateFileProgress(String messageId, double progress) {
    fileProgress[messageId] = progress;
    notifyListeners();
  }

  void clearFileProgress(String messageId) {
    fileProgress.remove(messageId);
    notifyListeners();
  }

  /// The conversation currently open on screen (null when none).
  /// Used to decide whether an incoming message bumps the unread counter.
  String? openConversationId;

  Future<void> init(Database db) async {
    _db = db;
    await _reloadConversations();
    await _reloadGroups();
    await _reloadBlockedPeers();
  }

  Future<void> _reloadBlockedPeers() async {
    final rows = await _db.query('blocked_peers', orderBy: 'blocked_at DESC');
    _blockedPeers = rows.map(BlockedPeer.fromMap).toList();
  }

  void bind(BleChatService ble, IdentityStore identity) {
    _identity = identity;
    _ble = ble;
    // Peer gate (v0.15): seed who is known (everyone we have a
    // conversation with) and who is blocked, and take the
    // held-request callback. bind runs after init in both the UI
    // and headless engines, so the sets are complete before BLE
    // starts.
    ble.gate.seed(
      knownUserIds: _conversations.map((c) => c.peerUserId),
      blockedUserIds: _blockedPeers.map((b) => b.userId),
    );
    // Peer gate (v0.15.1): group co-members count as known too
    // ("anyone in group is fine"). The lookup reads the live
    // group list on every admission check — nothing is copied
    // into the gate — so co-membership mints no conversation row,
    // and a peer whose last shared group stops listing them is
    // a stranger again from their next link. Blocking is checked
    // before the lookup inside the gate, so a blocked co-member
    // stays blocked.
    ble.gate.sharesGroupWith =
        (userId) => _groups.any((g) => g.members.containsKey(userId));
    ble.onPendingPeerRequest = _onPendingPeerRequest;
    ble.onPendingPeerResolved = (userId) {
      final before = _pendingRequests.length;
      _pendingRequests.removeWhere((r) => r.userId == userId);
      if (_pendingRequests.length != before) notifyListeners();
    };
    _bleSub?.cancel();
    _bleSub = ble.incoming.listen((packet) async {
      // Defense in depth: the transport already drops a blocked
      // peer's packets; never let one reach storage by any path.
      if (isBlocked(packet.from)) return;
      switch (packet.type) {
        case 'msg':
          await saveIncoming(packet);
          break;
        case 'ack':
          await markDelivered(packet.id);
          break;
        case 'read':
          await applyRemoteRead(packet);
          break;
        case 'file':
          await saveIncomingFile(packet);
          break;
        case 'groupMsg':
          await saveIncomingGroupMsg(packet);
          break;
        case 'groupUpdate':
          await applyGroupUpdate(packet);
          break;
        case 'edit':
          await applyRemoteEdit(packet);
          break;
        case 'delete':
          await applyRemoteDelete(packet);
          break;
        case 'react':
          await applyRemoteReaction(packet);
          break;
      }
    });
    // Outbox (v0.13): when a peer's link completes its handshake —
    // in the foreground or in the background — retry the text
    // messages that previously failed to reach them. This is the
    // automatic version of the tap-to-resend flow.
    _linkUpSub?.cancel();
    _linkUpSub = ble.linkUpEvents.listen((userId) {
      // A real link-up starts a fresh retry episode: cancel any
      // backoff timer still counting down and flush now.
      _retryScheduler.cancel(userId);
      unawaited(flushOutboxFor(userId));
    });
  }

  // ─── Peer requests + blocking (v0.15) ─────────────────────

  /// Transport callback: a stranger's link was just held. The
  /// request is listed for the in-app prompt (home screen) and
  /// announced for the background notification.
  void _onPendingPeerRequest(PendingPeerRequest request) {
    if (_pendingRequests.any((r) => r.userId == request.userId)) {
      return;
    }
    _pendingRequests.add(request);
    if (!_requestNotices.isClosed) _requestNotices.add(request);
    notifyListeners();
  }

  PendingPeerRequest? pendingRequestFor(String userId) {
    for (final r in _pendingRequests) {
      if (r.userId == userId) return r;
    }
    return null;
  }

  /// Accept a held request: create the conversation (accepting
  /// starts the chat, and the row is what makes the peer "known"
  /// on every future link), then release the held link so the
  /// handshake completes.
  Future<void> acceptPeerRequest(String userId) async {
    final request = pendingRequestFor(userId);
    _pendingRequests.removeWhere((r) => r.userId == userId);
    await _ensureConversationRow(
      userId,
      request?.displayName ?? 'Campus user',
    );
    await _ble?.acceptPeer(userId);
    notifyListeners();
  }

  /// Reject a held request: the link is torn down and the
  /// requester sees only a connection that never came up.
  void rejectPeerRequest(String userId) {
    _pendingRequests.removeWhere((r) => r.userId == userId);
    _ble?.rejectPeer(userId);
    notifyListeners();
  }

  /// Blocks a peer — from the request prompt, a chat, or group
  /// info. Persisted (schema v7), mirrored into the gate, any
  /// held request resolved, and any live link dropped. Their
  /// chat history is NOT touched: it stays readable.
  Future<void> blockPeer(String userId, {String? peerName}) async {
    _pendingRequests.removeWhere((r) => r.userId == userId);
    var name = peerName;
    if (name == null) {
      for (final c in _conversations) {
        if (c.peerUserId == userId) {
          name = c.peerName;
          break;
        }
      }
    }
    if (name == null) {
      for (final g in _groups) {
        final memberName = g.members[userId];
        if (memberName != null) {
          name = memberName;
          break;
        }
      }
    }
    final blocked = BlockedPeer(
      userId: userId,
      peerName: name ?? 'Campus user',
      blockedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await _db.insert(
      'blocked_peers',
      blocked.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await _reloadBlockedPeers();
    // Blocking is a permanent disconnect: no automatic retries
    // toward this peer (issue #8).
    _retryScheduler.cancel(userId);
    _ble?.gate.recordBlock(userId);
    await _ble?.dropPeerLink(userId);
    notifyListeners();
  }

  /// Lifts a block. The peer goes back to normal: straight
  /// through on the next link when a conversation (or a shared
  /// group, v0.15.1) exists, asked about (like any stranger)
  /// when it doesn't.
  Future<void> unblockPeer(String userId) async {
    await _db.delete(
      'blocked_peers',
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    await _reloadBlockedPeers();
    _ble?.gate.recordUnblock(userId);
    notifyListeners();
  }

  /// Inserts an empty conversation row when none exists (accept
  /// starts the chat). An existing row is left exactly as is.
  Future<void> _ensureConversationRow(String peerUserId, String peerName) async {
    await _db.insert(
      'conversations',
      {
        'peer_user_id': peerUserId,
        'peer_name': peerName,
        'last_message': null,
        'last_ts': DateTime.now().millisecondsSinceEpoch,
        'unread': 0,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await _reloadConversations();
  }

  /// Announces a stored incoming message for background
  /// notification. [title] is the peer or group name; muted
  /// conversations are flagged so the listener can stay silent.
  void _emitNotice({
    required String conversationId,
    required String title,
    required String preview,
  }) {
    var muted = false;
    for (final c in _conversations) {
      if (c.peerUserId == conversationId) {
        muted = c.muted;
        break;
      }
    }
    if (!muted) {
      final g = groupById(conversationId);
      if (g != null) muted = g.muted;
    }
    if (_notices.isClosed) return;
    _notices.add(IncomingNotice(
      conversationId: conversationId,
      title: title,
      preview: preview,
      muted: muted,
    ));
  }

  /// Delivers queued outgoing text messages for the peer whose
  /// link just came up (v0.13 outbox flush).
  ///
  /// Follows the manual resend contract exactly (see ARCHITECTURE
  /// "Reconnect + resend"): the failed row is deleted and a FRESH
  /// message with a new id is sent, so the peer can never receive
  /// a duplicate — a `failed` row only exists when the write never
  /// completed, but the fresh id keeps that guarantee structural
  /// rather than assumed. Group messages fan out to every
  /// currently-linked member, mirroring the group screen's resend;
  /// at least one delivery counts as sent (the ack flips it to
  /// delivered), none marks the fresh copy failed again.
  ///
  /// Files/voice are NOT auto-flushed: a failed transfer may be
  /// large, and silently restarting one in the background could
  /// burn the peer's battery and the radio for minutes. They keep
  /// the manual tap-to-resend flow.
  Future<void> flushOutboxFor(String userId) async {
    final ble = _ble;
    final identity = _identity;
    if (ble == null || identity == null) return;
    if (!_flushing.add(userId)) return;
    var anyFailure = false;
    try {
      // ── 1:1 text messages for this peer ──
      final rows = await _db.query(
        'messages',
        where: 'conversation_id = ? AND direction = ? AND '
            'status = ? AND kind = ? AND deleted = 0',
        whereArgs: [
          userId,
          MessageDirection.outgoing.index,
          MessageStatus.failed.index,
          MessageKind.text.index,
        ],
        orderBy: 'ts ASC',
        limit: 50,
      );
      String peerName = 'Campus user';
      for (final c in _conversations) {
        if (c.peerUserId == userId) {
          peerName = c.peerName;
          break;
        }
      }
      for (final row in rows) {
        final m = ChatMessage.fromMap(row);
        await deleteMessageLocal(m.id);
        final packet = BlePacket.msg(
          from: identity.userId,
          name: identity.displayName,
          text: m.text,
          replyToId: m.replyToId,
          replyToText: m.replyToText,
          replyToSender: m.replyToSender,
          forwarded: m.forwarded,
        );
        await saveOutgoing(
          peerUserId: userId,
          peerName: peerName,
          packet: packet,
        );
        final ok = await ble.sendTo(userId, packet);
        if (!ok) {
          // The link dropped again mid-flush — keep the fresh
          // copy as failed and stop. A backoff retry is
          // scheduled below (issue #8); the next link-up also
          // flushes, whichever comes first.
          anyFailure = true;
          await markFailed(packet.id);
          break;
        }
      }

      // ── Group text messages in groups this peer belongs to ──
      for (final group in _groups) {
        if (!group.members.containsKey(userId)) continue;
        final groupRows = await _db.query(
          'messages',
          where: 'conversation_id = ? AND direction = ? AND '
              'status = ? AND kind = ? AND deleted = 0',
          whereArgs: [
            group.id,
            MessageDirection.outgoing.index,
            MessageStatus.failed.index,
            MessageKind.text.index,
          ],
          orderBy: 'ts ASC',
          limit: 20,
        );
        for (final row in groupRows) {
          final m = ChatMessage.fromMap(row);
          await deleteMessageLocal(m.id);
          final members = Map<String, String>.from(group.members)
            ..[identity.userId] = identity.displayName;
          final packet = BlePacket.groupMsg(
            from: identity.userId,
            name: identity.displayName,
            text: m.text,
            groupId: group.id,
            groupName: group.name,
            members: members,
            replyToId: m.replyToId,
            replyToText: m.replyToText,
            replyToSender: m.replyToSender,
            forwarded: m.forwarded,
            ownerId: group.ownerId,
            permissions: group.permissions,
          );
          await saveOutgoingGroupMsg(group: group, packet: packet);
          var delivered = 0;
          for (final memberId in group.members.keys) {
            if (memberId == identity.userId) continue;
            if (await ble.sendTo(memberId, packet)) delivered++;
          }
          if (delivered == 0) {
            anyFailure = true;
            await markFailed(packet.id);
          } else {
            await markDelivered(packet.id);
          }
        }
      }
    } catch (_) {
      // A flush failure must never break the link handler chain;
      // whatever remains failed is retried on the next link-up.
      anyFailure = true;
    } finally {
      _flushing.remove(userId);
    }
    if (anyFailure) {
      // Brief-disconnect accelerator (issue #8): retry with
      // exponential backoff instead of waiting for the next
      // handshake. Bounded — see RetryBackoff.maxAttempts.
      scheduleOutboxRetry(userId);
    } else {
      // Queue drained: the episode is over.
      _retryScheduler.cancel(userId);
    }
  }

  Future<void> _reloadConversations() async {
    final rows = await _db.query(
      'conversations',
      // Pinned chats float to the top, then most recent first.
      orderBy: 'chat_pinned DESC, last_ts DESC',
    );
    _conversations = rows.map(Conversation.fromMap).toList();
    notifyListeners();
  }

  Future<void> _reloadGroups() async {
    final rows = await _db.query(
      'groups',
      orderBy: 'chat_pinned DESC, last_ts DESC',
    );
    _groups = rows.map(Group.fromMap).toList();
    notifyListeners();
  }

  /// Creates a group with [memberIds] → display names (excluding self).
  /// The creator is the group owner (see [Group.ownerId]).
  /// Returns the stored group.
  Future<Group> createGroup({
    required String name,
    required Map<String, String> members,
  }) async {
    final group = Group(
      id: const Uuid().v4(),
      name: name,
      members: members,
      lastTs: DateTime.now().millisecondsSinceEpoch,
      unread: 0,
      ownerId: _identity!.userId,
    );
    await _db.insert('groups', group.toMap());
    await _reloadGroups();
    return group;
  }

  Group? groupById(String groupId) {
    for (final g in _groups) {
      if (g.id == groupId) return g;
    }
    return null;
  }

  Future<void> _updateGroupSnippet({
    required String groupId,
    required String lastMessage,
    required int ts,
    required int unreadDelta,
  }) async {
    await _db.rawUpdate(
      '''
      UPDATE groups
      SET last_message = ?, last_ts = ?, unread = unread + ?
      WHERE group_id = ?
      ''',
      [lastMessage, ts, unreadDelta, groupId],
    );
    await _reloadGroups();
  }

  /// Stores an outgoing group message as `sent`. The chat screen fans
  /// the packet out to each member and flips it to delivered / failed.
  Future<void> saveOutgoingGroupMsg({
    required Group group,
    required BlePacket packet,
  }) async {
    final message = ChatMessage(
      id: packet.id,
      conversationId: group.id,
      senderId: _identity!.userId,
      text: packet.text ?? '',
      ts: packet.ts,
      direction: MessageDirection.outgoing,
      status: MessageStatus.sent,
      replyToId: packet.replyToId,
      replyToText: packet.replyToText,
      replyToSender: packet.replyToSender,
      forwarded: packet.forwarded,
    );
    await _insertMessage(message);
    await _updateGroupSnippet(
      groupId: group.id,
      lastMessage: message.text,
      ts: message.ts,
      unreadDelta: 0,
    );
  }

  /// Stores a received group message, creating the group first when
  /// this phone has never seen it (name + members ride in the packet).
  /// Owner/permissions from the packet are applied for a new group
  /// outright; for a known group only when the sender IS the owner,
  /// so a non-owner member cannot spoof a settings change.
  Future<void> saveIncomingGroupMsg(BlePacket packet) async {
    if (!packet.withinPayloadLimits) return; // issue #9
    if (await _messageExists(packet.id)) return; // redelivery
    final groupId = packet.groupId;
    if (groupId == null) return;
    var group = groupById(groupId);
    if (group == null) {
      final members = Map<String, String>.from(packet.members ?? {});
      members.remove(_identity!.userId);
      group = Group(
        id: groupId,
        name: packet.groupName ?? 'Group chat',
        members: members,
        lastTs: packet.ts,
        unread: 0,
        ownerId: packet.ownerId,
        permissions: packet.permissions,
      );
      await _db.insert('groups', group.toMap());
      await _reloadGroups();
    } else if (packet.ownerId != null &&
        packet.from == packet.ownerId &&
        (group.ownerId != packet.ownerId ||
            group.permissions != packet.permissions)) {
      await _db.update(
        'groups',
        {
          'owner_id': packet.ownerId,
          'perm_send':
              packet.permissions.sendMessagesOnlyOwner ? 1 : 0,
          'perm_edit':
              packet.permissions.editInfoOnlyOwner ? 1 : 0,
          'perm_add':
              packet.permissions.addMembersOnlyOwner ? 1 : 0,
        },
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
      await _reloadGroups();
    }
    final message = ChatMessage(
      id: packet.id,
      conversationId: groupId,
      senderId: packet.from,
      text: packet.text ?? '',
      ts: packet.ts,
      direction: MessageDirection.incoming,
      status: MessageStatus.delivered,
      replyToId: packet.replyToId,
      replyToText: packet.replyToText,
      replyToSender: packet.replyToSender,
      forwarded: packet.forwarded,
    );
    await _insertMessage(message);
    await _updateGroupSnippet(
      groupId: groupId,
      lastMessage: message.text,
      ts: message.ts,
      unreadDelta: openConversationId == groupId ? 0 : 1,
    );
    _emitNotice(
      conversationId: groupId,
      title: group.name,
      preview: '${packet.name.isEmpty ? 'Someone' : packet.name}: '
          '${message.text}',
    );
    // The group is on screen — receipt this message at once.
    if (openConversationId == groupId) {
      await sendGroupReadReceipts(groupId);
    }
  }

  /// Stores an outgoing group file message as `sending`. The group
  /// chat screen fans the transfer out to each member and flips it
  /// to delivered / failed once the fan-out finishes.
  Future<void> saveOutgoingGroupFile({
    required Group group,
    required String transferId,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required String filePath,
    required int ts,
  }) async {
    final message = ChatMessage(
      id: transferId,
      conversationId: group.id,
      senderId: _identity!.userId,
      text: fileName,
      ts: ts,
      direction: MessageDirection.outgoing,
      status: MessageStatus.sending,
      kind: MessageKind.file,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      filePath: filePath,
    );
    await _insertMessage(message);
    await _updateGroupSnippet(
      groupId: group.id,
      lastMessage: '📎 $fileName',
      ts: message.ts,
      unreadDelta: 0,
    );
  }

  /// Marks a group as read and records it as the open conversation.
  /// Opening a group also sends read receipts to message authors.
  Future<void> markGroupOpen(String groupId) async {
    openConversationId = groupId;
    await _db.update(
      'groups',
      {'unread': 0, 'marked_unread': 0},
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
    await sendGroupReadReceipts(groupId);
  }

  // ─── Group permissions: owner + Everyone / Only-owner ───

  /// Applies an incoming `groupUpdate` packet. Only the owner may
  /// change group permissions, so the packet is applied only when the
  /// sender IS the claimed owner (`from == ownerId`).
  Future<void> applyGroupUpdate(BlePacket packet) async {
    final groupId = packet.groupId;
    final ownerId = packet.ownerId;
    if (groupId == null || ownerId == null) return;
    if (packet.from != ownerId) return; // not the owner — ignore
    final group = groupById(groupId);
    if (group == null) return;
    if (group.ownerId == ownerId &&
        group.permissions == packet.permissions) {
      return; // nothing changed
    }
    await _db.update(
      'groups',
      {
        'owner_id': ownerId,
        'perm_send': packet.permissions.sendMessagesOnlyOwner ? 1 : 0,
        'perm_edit': packet.permissions.editInfoOnlyOwner ? 1 : 0,
        'perm_add': packet.permissions.addMembersOnlyOwner ? 1 : 0,
      },
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
  }

  /// Persists the owner's own permission change locally. The caller
  /// fans a `groupUpdate` packet out to the members afterwards.
  Future<void> updateGroupPermissions({
    required String groupId,
    required GroupPermissions permissions,
  }) async {
    await _db.update(
      'groups',
      {
        'perm_send': permissions.sendMessagesOnlyOwner ? 1 : 0,
        'perm_edit': permissions.editInfoOnlyOwner ? 1 : 0,
        'perm_add': permissions.addMembersOnlyOwner ? 1 : 0,
      },
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
  }

  // ─── Group photo (local-only) ─────────────────────────────

  /// Remembers the group photo at [path]. The caller copies the
  /// picked image into app storage first (see GroupInfoScreen).
  /// The photo is never sent to peers — other phones keep the
  /// default group avatar.
  Future<void> setGroupPhotoPath(String groupId, String path) async {
    await _db.update(
      'groups',
      {'photo_path': path},
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
  }

  /// Forgets the group photo (the caller deletes the file).
  Future<void> clearGroupPhotoPath(String groupId) async {
    await _db.update(
      'groups',
      {'photo_path': null},
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
  }

  // ─── Message actions: edit / delete / react ───────────────────

  /// True when a message with [id] is already stored. Rapid
  /// reconnects can redeliver a packet (issue #5); without this
  /// check the row insert was ignored but unread counts and
  /// background notifications fired again for the same message.
  Future<bool> _messageExists(String id) async {
    final rows = await _db.query(
      'messages',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<ChatMessage?> messageById(String id) async {
    final rows = await _db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ChatMessage.fromMap(rows.first);
  }

  /// Replaces the cached copy of a message with its fresh DB state,
  /// so open chat screens see edits / reactions / stars at once.
  Future<void> _syncCache(String id) async {
    final message = await messageById(id);
    if (message == null) return;
    final list = _messageCache[message.conversationId];
    if (list == null) return;
    final i = list.indexWhere((m) => m.id == id);
    if (i != -1) list[i] = message;
  }

  /// Edits the text of a message this phone authored. The caller
  /// enforces the 15-minute window; the receiver enforces authorship.
  Future<void> updateMessageText(String id, String newText) async {
    await _db.update(
      'messages',
      {'text': newText, 'edited': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
    await _syncCache(id);
    final message = await messageById(id);
    if (message != null) {
      await _refreshSnippet(message.conversationId);
    }
    notifyListeners();
  }

  /// Deletes a message from this phone only ("Delete for me").
  Future<void> deleteMessageLocal(String id) async {
    final message = await messageById(id);
    await _db.delete('messages', where: 'id = ?', whereArgs: [id]);
    if (message != null) {
      _messageCache[message.conversationId]
          ?.removeWhere((m) => m.id == id);
      await _refreshSnippet(message.conversationId);
      // Issue #8: deleting the last failed message in a chat
      // cancels its automatic retries — there is nothing left
      // to deliver. Skipped mid-flush, where row deletion is
      // part of the resend contract, not a user delete.
      if (!_flushInProgress &&
          message.direction == MessageDirection.outgoing &&
          message.status == MessageStatus.failed) {
        final remaining = await _db.query(
          'messages',
          columns: ['id'],
          where: 'conversation_id = ? AND direction = ? AND '
              'status = ? AND kind = ? AND deleted = 0',
          whereArgs: [
            message.conversationId,
            MessageDirection.outgoing.index,
            MessageStatus.failed.index,
            MessageKind.text.index,
          ],
          limit: 1,
        );
        if (remaining.isEmpty) {
          _retryScheduler.cancel(message.conversationId);
          // Group chats retry via member keys; cancelling the
          // group id alone would miss them.
          final group = groupById(message.conversationId);
          if (group != null) {
            for (final memberId in group.members.keys) {
              _retryScheduler.cancel(memberId);
            }
          }
        }
      }
    }
    notifyListeners();
  }

  /// Marks a message deleted-for-everyone on THIS phone: the row
  /// stays as a tombstone so the chat renders "This message was
  /// deleted" in place. Used by the author (after sending the delete
  /// packet) and by receivers via [applyRemoteDelete].
  Future<void> tombstoneMessage(String id) async {
    await _db.update(
      'messages',
      {'deleted': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
    await _syncCache(id);
    final message = await messageById(id);
    if (message != null) {
      await _refreshSnippet(message.conversationId);
    }
    notifyListeners();
  }

  /// Applies an incoming edit: only the original author may edit, and
  /// only text messages are editable.
  Future<void> applyRemoteEdit(BlePacket packet) async {
    if (!packet.withinPayloadLimits) return; // issue #9
    final editId = packet.editId;
    if (editId == null || packet.text == null) return;
    final message = await messageById(editId);
    if (message == null) return;
    if (message.senderId != packet.from) return; // not the author
    if (message.kind != MessageKind.text) return;
    await _db.update(
      'messages',
      {'text': packet.text, 'edited': 1},
      where: 'id = ?',
      whereArgs: [editId],
    );
    await _refreshSnippet(message.conversationId);
    notifyListeners();
  }

  /// Applies an incoming delete-for-everyone: only the original
  /// author may delete. The message becomes a tombstone (both sides
  /// render "This message was deleted"), it is not removed.
  Future<void> applyRemoteDelete(BlePacket packet) async {
    final deleteId = packet.deleteId;
    if (deleteId == null) return;
    final message = await messageById(deleteId);
    if (message == null) return;
    if (message.senderId != packet.from) return; // not the author
    await tombstoneMessage(deleteId);
  }

  /// Toggles [senderId]'s reaction on a message: same emoji again
  /// removes it, a different emoji replaces it.
  Future<void> toggleReaction(
      String messageId, String senderId, String emoji) async {
    final message = await messageById(messageId);
    if (message == null) return;
    final reactions = Map<String, String>.from(message.reactions);
    if (reactions[senderId] == emoji) {
      reactions.remove(senderId);
    } else {
      reactions[senderId] = emoji;
    }
    await _db.update(
      'messages',
      {'reactions': jsonEncode(reactions)},
      where: 'id = ?',
      whereArgs: [messageId],
    );
    await _syncCache(messageId);
    notifyListeners();
  }

  // ─── Star / pin (local-only) ──────────────────────────────

  /// Stars or unstars a message on this phone only.
  Future<void> toggleStar(String id) async {
    final message = await messageById(id);
    if (message == null) return;
    await _db.update(
      'messages',
      {'starred': message.starred ? 0 : 1},
      where: 'id = ?',
      whereArgs: [id],
    );
    await _syncCache(id);
    notifyListeners();
  }

  /// Pins or unpins a message in its conversation (local-only).
  /// Pinning one message unpins any other in the same conversation —
  /// the pinned banner shows a single message.
  Future<void> setMessagePinned(String id, bool pinned) async {
    final message = await messageById(id);
    if (message == null) return;
    if (pinned) {
      await _db.update(
        'messages',
        {'pinned': 0},
        where: 'conversation_id = ? AND pinned = 1',
        whereArgs: [message.conversationId],
      );
      final list = _messageCache[message.conversationId];
      if (list != null) {
        for (var i = 0; i < list.length; i++) {
          if (list[i].pinned) {
            list[i] = list[i].copyWith(pinned: false);
          }
        }
      }
    }
    await _db.update(
      'messages',
      {'pinned': pinned ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
    await _syncCache(id);
    notifyListeners();
  }

  /// Every starred message across all conversations, newest first —
  /// feeds the Starred Messages view.
  Future<List<ChatMessage>> starredMessages() async {
    final rows = await _db.query(
      'messages',
      where: 'starred = 1 AND deleted = 0',
      orderBy: 'ts DESC',
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// Keyword search inside one conversation (oldest first, matching
  /// the chat's scroll order).
  Future<List<ChatMessage>> searchMessages(
      String conversationId, String query) async {
    final rows = await _db.query(
      'messages',
      where: 'conversation_id = ? AND text LIKE ?',
      whereArgs: [conversationId, '%$query%'],
      orderBy: 'ts ASC',
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  // ─── Read receipts ────────────────────────────────────────

  /// Applies an incoming read receipt: flips my outgoing message to
  /// read and stamps when. In groups the first member's receipt
  /// flips it (per-member read state is not tracked in v1).
  Future<void> applyRemoteRead(BlePacket packet) async {
    final readId = packet.readId;
    if (readId == null) return;
    final message = await messageById(readId);
    if (message == null) return;
    if (message.direction != MessageDirection.outgoing) return;
    if (message.status == MessageStatus.read) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.update(
      'messages',
      {'status': MessageStatus.read.index, 'read_at': now},
      where: 'id = ?',
      whereArgs: [readId],
    );
    await _syncCache(readId);
    notifyListeners();
  }

  /// Sends read receipts for the incoming messages of a 1:1
  /// conversation (to the peer) — called when the chat is opened
  /// and when a message arrives in the open chat.
  Future<void> sendReadReceipts(String peerUserId) async {
    final ble = _ble;
    final identity = _identity;
    if (ble == null || identity == null) return;
    final rows = await _db.query(
      'messages',
      where: 'conversation_id = ? AND direction = ? AND deleted = 0',
      whereArgs: [peerUserId, MessageDirection.incoming.index],
      orderBy: 'ts DESC',
      limit: 100,
    );
    for (final row in rows) {
      final id = row['id'] as String;
      if (!_receiptsSent.add(id)) continue;
      unawaited(ble.sendTo(
        peerUserId,
        BlePacket.readReceipt(
          from: identity.userId,
          name: identity.displayName,
          readId: id,
        ),
      ));
    }
  }

  /// Group variant: a receipt goes to each incoming message's
  /// author (not the whole group).
  Future<void> sendGroupReadReceipts(String groupId) async {
    final ble = _ble;
    final identity = _identity;
    if (ble == null || identity == null) return;
    final rows = await _db.query(
      'messages',
      where: 'conversation_id = ? AND direction = ? AND deleted = 0',
      whereArgs: [groupId, MessageDirection.incoming.index],
      orderBy: 'ts DESC',
      limit: 100,
    );
    for (final row in rows) {
      final id = row['id'] as String;
      if (!_receiptsSent.add(id)) continue;
      unawaited(ble.sendTo(
        row['sender_id'] as String,
        BlePacket.readReceipt(
          from: identity.userId,
          name: identity.displayName,
          readId: id,
          groupId: groupId,
        ),
      ));
    }
  }

  // ─── Chat-list state: archive / mute / pin / mark unread ──

  Future<void> setConversationState(
    String peerUserId, {
    bool? archived,
    bool? muted,
    bool? pinned,
    bool? markedUnread,
  }) async {
    final values = <String, Object?>{};
    if (archived != null) values['archived'] = archived ? 1 : 0;
    if (muted != null) values['muted'] = muted ? 1 : 0;
    if (pinned != null) values['chat_pinned'] = pinned ? 1 : 0;
    if (markedUnread != null) {
      values['marked_unread'] = markedUnread ? 1 : 0;
    }
    if (values.isEmpty) return;
    await _db.update(
      'conversations',
      values,
      where: 'peer_user_id = ?',
      whereArgs: [peerUserId],
    );
    await _reloadConversations();
  }

  Future<void> setGroupState(
    String groupId, {
    bool? archived,
    bool? muted,
    bool? pinned,
    bool? markedUnread,
  }) async {
    final values = <String, Object?>{};
    if (archived != null) values['archived'] = archived ? 1 : 0;
    if (muted != null) values['muted'] = muted ? 1 : 0;
    if (pinned != null) values['chat_pinned'] = pinned ? 1 : 0;
    if (markedUnread != null) {
      values['marked_unread'] = markedUnread ? 1 : 0;
    }
    if (values.isEmpty) return;
    await _db.update(
      'groups',
      values,
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    await _reloadGroups();
  }

  /// Applies an incoming reaction.
  Future<void> applyRemoteReaction(BlePacket packet) async {
    final reactId = packet.reactId;
    final emoji = packet.reactEmoji;
    if (reactId == null || emoji == null) return;
    await toggleReaction(reactId, packet.from, emoji);
  }

  /// Recomputes a conversation/group list snippet from its latest
  /// remaining message (used after edits and deletes).
  Future<void> _refreshSnippet(String conversationId) async {
    final rows = await _db.query(
      'messages',
      where: 'conversation_id = ?',
      whereArgs: [conversationId],
      orderBy: 'ts DESC',
      limit: 1,
    );
    final snippet =
        rows.isEmpty ? null : _snippetFor(ChatMessage.fromMap(rows.first));
    final ts = rows.isEmpty
        ? 0
        : (rows.first['ts'] as num).toInt();
    if (groupById(conversationId) != null) {
      await _db.update(
        'groups',
        {'last_message': snippet, 'last_ts': ts},
        where: 'group_id = ?',
        whereArgs: [conversationId],
      );
      await _reloadGroups();
    } else {
      await _db.update(
        'conversations',
        {'last_message': snippet, 'last_ts': ts},
        where: 'peer_user_id = ?',
        whereArgs: [conversationId],
      );
      await _reloadConversations();
    }
  }

  String _snippetFor(ChatMessage m) {
    if (m.deleted) return '🚫 This message was deleted';
    switch (m.kind) {
      case MessageKind.voice:
        return '🎤 Voice message';
      case MessageKind.file:
        return '📎 ${m.fileName ?? m.text}';
      case MessageKind.text:
        return m.text;
    }
  }

  Future<List<ChatMessage>> messagesFor(String peerUserId) async {
    final cached = _messageCache[peerUserId];
    if (cached != null) return cached;
    // Load the MOST RECENT 500 messages: query newest-first, then
    // flip back to chat order. The previous ascending query loaded
    // the OLDEST 500, so in a long chat a cold start showed the
    // beginning of the history and none of the recent messages
    // until new ones happened to arrive.
    final rows = await _db.query(
      'messages',
      where: 'conversation_id = ?',
      whereArgs: [peerUserId],
      orderBy: 'ts DESC',
      limit: 500,
    );
    final messages =
        rows.map(ChatMessage.fromMap).toList().reversed.toList();
    _messageCache[peerUserId] = messages;
    return messages;
  }

  Future<void> _upsertConversation({
    required String peerUserId,
    required String peerName,
    required String lastMessage,
    required int ts,
    required int unreadDelta,
  }) async {
    await _db.insert(
      'conversations',
      {
        'peer_user_id': peerUserId,
        'peer_name': peerName,
        'last_message': lastMessage,
        'last_ts': ts,
        'unread': unreadDelta,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    // Merge with the existing row: refresh name/snippet/time, add unread.
    await _db.rawUpdate(
      '''
      UPDATE conversations
      SET peer_name = ?, last_message = ?, last_ts = ?,
          unread = unread + ?
      WHERE peer_user_id = ?
      ''',
      [peerName, lastMessage, ts, unreadDelta, peerUserId],
    );
    // A conversation existing is what makes a peer "known" to
    // the admission gate (v0.15) — keep the gate in step when a
    // first conversation appears mid-session (e.g. the user
    // wrote to a nearby peer before any prompt was answered).
    _ble?.gate.markKnown(peerUserId);
    await _reloadConversations();
  }

  Future<void> _insertMessage(ChatMessage m) async {
    await _db.insert(
      'messages',
      m.toMap(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    final list = await messagesFor(m.conversationId);
    if (!list.any((x) => x.id == m.id)) {
      list.add(m);
      // Ensure ordering even if clocks skew.
      list.sort((a, b) => a.ts.compareTo(b.ts));
    }
    notifyListeners();
  }

  /// Stores an outgoing message as `sent` (caller flips to failed if needed).
  Future<void> saveOutgoing({
    required String peerUserId,
    required String peerName,
    required BlePacket packet,
  }) async {
    final message = ChatMessage(
      id: packet.id,
      conversationId: peerUserId,
      senderId: _identity!.userId,
      text: packet.text ?? '',
      ts: packet.ts,
      direction: MessageDirection.outgoing,
      status: MessageStatus.sent,
      replyToId: packet.replyToId,
      replyToText: packet.replyToText,
      replyToSender: packet.replyToSender,
      forwarded: packet.forwarded,
    );
    await _insertMessage(message);
    await _upsertConversation(
      peerUserId: peerUserId,
      peerName: peerName,
      lastMessage: message.text,
      ts: message.ts,
      unreadDelta: 0,
    );
  }

  Future<void> saveIncoming(BlePacket packet) async {
    // Issue #9: never store an oversized incoming message, even
    // if a future transport path forgets to check.
    if (!packet.withinPayloadLimits) return;
    if (await _messageExists(packet.id)) return; // redelivery
    final message = ChatMessage(
      id: packet.id,
      conversationId: packet.from,
      senderId: packet.from,
      text: packet.text ?? '',
      ts: packet.ts,
      direction: MessageDirection.incoming,
      status: MessageStatus.delivered,
      replyToId: packet.replyToId,
      replyToText: packet.replyToText,
      replyToSender: packet.replyToSender,
      forwarded: packet.forwarded,
    );
    await _insertMessage(message);
    await _upsertConversation(
      peerUserId: packet.from,
      peerName: packet.name.isEmpty ? 'Campus user' : packet.name,
      lastMessage: message.text,
      ts: message.ts,
      unreadDelta: openConversationId == packet.from ? 0 : 1,
    );
    _emitNotice(
      conversationId: packet.from,
      title: packet.name.isEmpty ? 'Campus user' : packet.name,
      preview: message.text,
    );
    // The chat is on screen — receipt this message at once.
    if (openConversationId == packet.from) {
      await sendReadReceipts(packet.from);
    }
  }

  /// Stores an outgoing file message as `sending`. The chat screen
  /// flips it to delivered / failed once the transfer finishes.
  Future<void> saveOutgoingFile({
    required String peerUserId,
    required String peerName,
    required String transferId,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required String filePath,
    required int ts,
    MessageKind kind = MessageKind.file,
  }) async {
    final message = ChatMessage(
      id: transferId,
      conversationId: peerUserId,
      senderId: _identity!.userId,
      text: fileName,
      ts: ts,
      direction: MessageDirection.outgoing,
      status: MessageStatus.sending,
      kind: kind,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      filePath: filePath,
    );
    await _insertMessage(message);
    await _upsertConversation(
      peerUserId: peerUserId,
      peerName: peerName,
      lastMessage: kind == MessageKind.voice
          ? '🎤 Voice message'
          : '📎 $fileName',
      ts: message.ts,
      unreadDelta: 0,
    );
  }

  /// Stores a received file (the transport already saved the bytes and
  /// hands us the local path in the synthetic `file` packet). When the
  /// packet carries a known group id, the file lands in that group
  /// conversation; otherwise it lands in the 1:1 chat with the sender.
  Future<void> saveIncomingFile(BlePacket packet) async {
    if (await _messageExists(packet.id)) return; // redelivery
    // Voice notes travel as file transfers with an audio mime type —
    // they get the voice kind so the UI shows a player bubble.
    final kind = (packet.mimeType ?? '').startsWith('audio/')
        ? MessageKind.voice
        : MessageKind.file;
    final groupId = packet.groupId;
    final isGroupFile = groupId != null && groupById(groupId) != null;
    final conversationId = isGroupFile ? groupId : packet.from;
    final message = ChatMessage(
      id: packet.id,
      conversationId: conversationId,
      senderId: packet.from,
      text: packet.fileName ?? 'File',
      ts: packet.ts,
      direction: MessageDirection.incoming,
      status: MessageStatus.delivered,
      kind: kind,
      fileName: packet.fileName,
      fileSize: packet.fileSize,
      mimeType: packet.mimeType,
      filePath: packet.filePath,
    );
    await _insertMessage(message);
    if (isGroupFile) {
      await _updateGroupSnippet(
        groupId: groupId,
        lastMessage: kind == MessageKind.voice
            ? '🎤 Voice message'
            : '📎 ${message.text}',
        ts: message.ts,
        unreadDelta: openConversationId == groupId ? 0 : 1,
      );
      _emitNotice(
        conversationId: groupId,
        title: groupById(groupId)?.name ?? 'Group chat',
        preview: kind == MessageKind.voice
            ? '🎤 Voice message'
            : '📎 ${message.text}',
      );
      return;
    }
    await _upsertConversation(
      peerUserId: packet.from,
      peerName: packet.name.isEmpty ? 'Campus user' : packet.name,
      lastMessage: kind == MessageKind.voice
          ? '🎤 Voice message'
          : '📎 ${message.text}',
      ts: message.ts,
      unreadDelta: openConversationId == packet.from ? 0 : 1,
    );
    _emitNotice(
      conversationId: packet.from,
      title: packet.name.isEmpty ? 'Campus user' : packet.name,
      preview: kind == MessageKind.voice
          ? '🎤 Voice message'
          : '📎 ${message.text}',
    );
  }

  /// Stores a file received over a fast path (Nearby / Wi-Fi
  /// Direct). Mirrors [saveIncomingFile], but takes explicit fields
  /// instead of a BLE packet — the fast paths are out-of-band from
  /// the BLE protocol, so there is no packet to unpack. The caller
  /// (FastFileTransferService) has already saved the bytes and
  /// hands us the local path. Group files land in the group
  /// conversation when the group is known, else the 1:1 chat.
  Future<void> saveIncomingFastFile({
    required String transferId,
    required String from,
    required String senderName,
    required String fileName,
    required int fileSize,
    required String mimeType,
    required String filePath,
    required int ts,
    String? groupId,
    MessageKind kind = MessageKind.file,
  }) async {
    // Blocked peers (v0.15): the fast paths bypass the BLE
    // transport, so the drop happens here, at the repository
    // boundary — a blocked peer's file is never stored.
    if (isBlocked(from)) return;
    if (await _messageExists(transferId)) return; // redelivery
    // Voice notes travel as file transfers with an audio mime type —
    // they get the voice kind so the UI shows a player bubble.
    final resolvedKind =
        (kind == MessageKind.voice || mimeType.startsWith('audio/'))
            ? MessageKind.voice
            : MessageKind.file;
    final isGroupFile = groupId != null && groupById(groupId) != null;
    final conversationId = isGroupFile ? groupId : from;
    final message = ChatMessage(
      id: transferId,
      conversationId: conversationId,
      senderId: from,
      text: fileName,
      ts: ts,
      direction: MessageDirection.incoming,
      status: MessageStatus.delivered,
      kind: resolvedKind,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      filePath: filePath,
    );
    await _insertMessage(message);
    if (isGroupFile) {
      await _updateGroupSnippet(
        groupId: groupId,
        lastMessage: resolvedKind == MessageKind.voice
            ? '🎤 Voice message'
            : '📎 ${message.text}',
        ts: message.ts,
        unreadDelta: openConversationId == groupId ? 0 : 1,
      );
      return;
    }
    await _upsertConversation(
      peerUserId: from,
      peerName: senderName.isEmpty ? 'Campus user' : senderName,
      lastMessage: resolvedKind == MessageKind.voice
          ? '🎤 Voice message'
          : '📎 ${message.text}',
      ts: message.ts,
      unreadDelta: openConversationId == from ? 0 : 1,
    );
  }

  Future<void> markDelivered(String packetId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.update(
      'messages',
      {
        'status': MessageStatus.delivered.index,
        'delivered_at': now,
      },
      // Never downgrade a message that is already read.
      where: 'id = ? AND direction = ? AND status != ?',
      whereArgs: [
        packetId,
        MessageDirection.outgoing.index,
        MessageStatus.read.index,
      ],
    );
    for (final entry in _messageCache.entries) {
      final i = entry.value.indexWhere((m) => m.id == packetId);
      if (i != -1 && entry.value[i].status != MessageStatus.read) {
        entry.value[i] = entry.value[i].copyWith(
          status: MessageStatus.delivered,
          deliveredAt: now,
        );
      }
    }
    clearFileProgress(packetId);
    notifyListeners();
  }

  Future<void> markFailed(String packetId) async {
    await _db.update(
      'messages',
      {'status': MessageStatus.failed.index},
      where: 'id = ? AND direction = ?',
      whereArgs: [packetId, MessageDirection.outgoing.index],
    );
    for (final entry in _messageCache.entries) {
      final i = entry.value.indexWhere((m) => m.id == packetId);
      if (i != -1) {
        entry.value[i] =
            entry.value[i].copyWith(status: MessageStatus.failed);
      }
    }
    clearFileProgress(packetId);
    notifyListeners();
  }

  /// Marks a conversation as read and records it as the open one.
  /// Opening a chat also sends read receipts for its messages.
  Future<void> markOpen(String peerUserId) async {
    openConversationId = peerUserId;
    await _db.update(
      'conversations',
      {'unread': 0, 'marked_unread': 0},
      where: 'peer_user_id = ?',
      whereArgs: [peerUserId],
    );
    await _reloadConversations();
    await sendReadReceipts(peerUserId);
  }

  void clearOpen() {
    openConversationId = null;
  }

  @override
  void dispose() {
    _retryScheduler.cancelAll();
    _bleSub?.cancel();
    _linkUpSub?.cancel();
    unawaited(_notices.close());
    unawaited(_requestNotices.close());
    super.dispose();
  }
}
