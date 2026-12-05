/// Plain data models for the chat layer. Persistence lives in
/// [AppDatabase]/[ChatRepository]; the BLE layer never touches these.
import 'dart:convert';

import 'group_permissions.dart';
enum MessageDirection { outgoing, incoming }

enum MessageStatus {
  sending, // queued, no link yet
  sent, // written to the peer's GATT characteristic
  delivered, // peer acknowledged
  failed, // no link / write error
  read, // peer opened the conversation (read receipt received)
}

/// Text messages carry [text]; file messages carry the file metadata and
/// the local [filePath] (sender side: the picked file; receiver side:
/// the saved copy under the app documents folder).
enum MessageKind { text, file, voice }

class ChatMessage {
  final String id;
  final String conversationId; // peer user id
  final String senderId;
  final String text;
  final int ts; // epoch millis
  final MessageDirection direction;
  final MessageStatus status;
  final MessageKind kind;
  final String? fileName;
  final int? fileSize;
  final String? mimeType;
  final String? filePath;

  /// True when the author edited this message after sending.
  final bool edited;

  /// Reactions by sender user id → emoji. One reaction per sender;
  /// sending the same emoji again removes it.
  final Map<String, String> reactions;

  /// Quote this message replies to (null when it is not a reply).
  final String? replyToId;
  final String? replyToText;
  final String? replyToSender;

  /// True when this message was forwarded from another chat.
  final bool forwarded;

  /// Local-only: the user starred this message (Starred view).
  final bool starred;

  /// Local-only: this message is pinned in its conversation (at most
  /// one pinned message per conversation; shown in the pinned banner).
  final bool pinned;

  /// Tombstone: the author deleted this message for everyone. The row
  /// stays so both sides render "This message was deleted".
  final bool deleted;

  /// When the peer's ack arrived (outgoing messages), epoch millis.
  final int? deliveredAt;

  /// When the peer's read receipt arrived (outgoing), epoch millis.
  final int? readAt;

  ChatMessage({
    required this.id,
    required this.conversationId,
    required this.senderId,
    required this.text,
    required this.ts,
    required this.direction,
    required this.status,
    this.kind = MessageKind.text,
    this.fileName,
    this.fileSize,
    this.mimeType,
    this.filePath,
    this.edited = false,
    this.reactions = const {},
    this.replyToId,
    this.replyToText,
    this.replyToSender,
    this.forwarded = false,
    this.starred = false,
    this.pinned = false,
    this.deleted = false,
    this.deliveredAt,
    this.readAt,
  });

  /// Copies the message, replacing only the given fields. Used when a
  /// status flips (sent → delivered / read / failed) so file metadata
  /// survives.
  ChatMessage copyWith({
    MessageStatus? status,
    bool? starred,
    bool? pinned,
    bool? deleted,
    int? deliveredAt,
    int? readAt,
  }) =>
      ChatMessage(
        id: id,
        conversationId: conversationId,
        senderId: senderId,
        text: text,
        ts: ts,
        direction: direction,
        status: status ?? this.status,
        kind: kind,
        fileName: fileName,
        fileSize: fileSize,
        mimeType: mimeType,
        filePath: filePath,
        edited: edited,
        reactions: reactions,
        replyToId: replyToId,
        replyToText: replyToText,
        replyToSender: replyToSender,
        forwarded: forwarded,
        starred: starred ?? this.starred,
        pinned: pinned ?? this.pinned,
        deleted: deleted ?? this.deleted,
        deliveredAt: deliveredAt ?? this.deliveredAt,
        readAt: readAt ?? this.readAt,
      );

  Map<String, Object?> toMap() => {
        'id': id,
        'conversation_id': conversationId,
        'sender_id': senderId,
        'text': text,
        'ts': ts,
        'direction': direction.index,
        'status': status.index,
        'kind': kind.index,
        'file_name': fileName,
        'file_size': fileSize,
        'mime_type': mimeType,
        'file_path': filePath,
        'edited': edited ? 1 : 0,
        'reactions': jsonEncode(reactions),
        'reply_to_id': replyToId,
        'reply_to_text': replyToText,
        'reply_to_sender': replyToSender,
        'forwarded': forwarded ? 1 : 0,
        'starred': starred ? 1 : 0,
        'pinned': pinned ? 1 : 0,
        'deleted': deleted ? 1 : 0,
        'delivered_at': deliveredAt,
        'read_at': readAt,
      };

  factory ChatMessage.fromMap(Map<String, Object?> m) {
    final rawReactions = m['reactions'];
    final decodedReactions = rawReactions == null
        ? <String, dynamic>{}
        : jsonDecode(rawReactions as String);
    return ChatMessage(
      id: m['id'] as String,
      conversationId: m['conversation_id'] as String,
      senderId: m['sender_id'] as String,
      text: m['text'] as String,
      ts: (m['ts'] as num).toInt(),
      direction: MessageDirection.values[(m['direction'] as num).toInt()],
      status: MessageStatus.values[(m['status'] as num).toInt()],
      kind: MessageKind.values[(m['kind'] as num?)?.toInt() ?? 0],
      fileName: m['file_name'] as String?,
      fileSize: (m['file_size'] as num?)?.toInt(),
      mimeType: m['mime_type'] as String?,
      filePath: m['file_path'] as String?,
      edited: ((m['edited'] as num?)?.toInt() ?? 0) == 1,
      reactions: (decodedReactions as Map)
          .map((k, v) => MapEntry(k.toString(), v.toString())),
      replyToId: m['reply_to_id'] as String?,
      replyToText: m['reply_to_text'] as String?,
      replyToSender: m['reply_to_sender'] as String?,
      forwarded: ((m['forwarded'] as num?)?.toInt() ?? 0) == 1,
      starred: ((m['starred'] as num?)?.toInt() ?? 0) == 1,
      pinned: ((m['pinned'] as num?)?.toInt() ?? 0) == 1,
      deleted: ((m['deleted'] as num?)?.toInt() ?? 0) == 1,
      deliveredAt: (m['delivered_at'] as num?)?.toInt(),
      readAt: (m['read_at'] as num?)?.toInt(),
    );
  }
}

/// A group chat: one shared conversation across several phones.
///
/// Group messages travel as fan-out: the sender writes the same
/// `groupMsg` packet to each member over their 1:1 BLE link. [members]
/// maps every member's user id to their display name (excluding self);
/// it arrives inside `groupMsg` packets so a receiver who has never
/// seen the group can create it locally.
///
/// [ownerId] is the creator's user id (null for groups created before
/// v0.9, which predate ownership). Only the owner can change
/// [permissions]. The group photo ([photoPath]) is local-only, like
/// the profile photo — it is never sent to peers.
class Group {
  final String id;
  final String name;
  final Map<String, String> members;
  final String? lastMessage;
  final int lastTs;
  final int unread;
  final String? ownerId;
  final GroupPermissions permissions;
  final String? photoPath;

  /// Chat-list state (local-only): archived out of the main lists,
  /// muted badge, pinned to the top, manually marked unread.
  final bool archived;
  final bool muted;
  final bool pinned;
  final bool markedUnread;

  Group({
    required this.id,
    required this.name,
    required this.members,
    this.lastMessage,
    required this.lastTs,
    required this.unread,
    this.ownerId,
    this.permissions = const GroupPermissions(),
    this.photoPath,
    this.archived = false,
    this.muted = false,
    this.pinned = false,
    this.markedUnread = false,
  });

  Map<String, Object?> toMap() => {
        'group_id': id,
        'name': name,
        'members': jsonEncode(members),
        'last_message': lastMessage,
        'last_ts': lastTs,
        'unread': unread,
        'owner_id': ownerId,
        'perm_send': permissions.sendMessagesOnlyOwner ? 1 : 0,
        'perm_edit': permissions.editInfoOnlyOwner ? 1 : 0,
        'perm_add': permissions.addMembersOnlyOwner ? 1 : 0,
        'photo_path': photoPath,
        'archived': archived ? 1 : 0,
        'muted': muted ? 1 : 0,
        'chat_pinned': pinned ? 1 : 0,
        'marked_unread': markedUnread ? 1 : 0,
      };

  factory Group.fromMap(Map<String, Object?> m) {
    final raw = m['members'];
    final decoded =
        raw == null ? <String, dynamic>{} : jsonDecode(raw as String);
    return Group(
      id: m['group_id'] as String,
      name: m['name'] as String,
      members: (decoded as Map)
          .map((k, v) => MapEntry(k.toString(), v.toString())),
      lastMessage: m['last_message'] as String?,
      lastTs: (m['last_ts'] as num).toInt(),
      unread: (m['unread'] as num).toInt(),
      ownerId: m['owner_id'] as String?,
      permissions: GroupPermissions(
        sendMessagesOnlyOwner:
            ((m['perm_send'] as num?)?.toInt() ?? 0) == 1,
        editInfoOnlyOwner:
            ((m['perm_edit'] as num?)?.toInt() ?? 0) == 1,
        addMembersOnlyOwner:
            ((m['perm_add'] as num?)?.toInt() ?? 0) == 1,
      ),
      photoPath: m['photo_path'] as String?,
      archived: ((m['archived'] as num?)?.toInt() ?? 0) == 1,
      muted: ((m['muted'] as num?)?.toInt() ?? 0) == 1,
      pinned: ((m['chat_pinned'] as num?)?.toInt() ?? 0) == 1,
      markedUnread: ((m['marked_unread'] as num?)?.toInt() ?? 0) == 1,
    );
  }

  /// Display names of everyone in the group, including self handled by
  /// the caller (self is not stored in [members]).
  List<String> get memberNames => members.values.toList();
}

/// A peer the user blocked (v0.15). Their connection attempts and
/// packets are dropped silently at the transport; their existing
/// chat history is untouched and stays readable. Stored in the
/// `blocked_peers` table (schema v7) and listed under Profile →
/// Blocked peers, where the block can be lifted.
class BlockedPeer {
  final String userId;
  final String peerName;
  final int blockedAt; // epoch millis

  const BlockedPeer({
    required this.userId,
    required this.peerName,
    required this.blockedAt,
  });

  Map<String, Object?> toMap() => {
        'user_id': userId,
        'peer_name': peerName,
        'blocked_at': blockedAt,
      };

  factory BlockedPeer.fromMap(Map<String, Object?> m) => BlockedPeer(
        userId: m['user_id'] as String,
        peerName: m['peer_name'] as String,
        blockedAt: (m['blocked_at'] as num?)?.toInt() ?? 0,
      );
}

class Conversation {
  final String peerUserId;
  final String peerName;
  final String? lastMessage;
  final int lastTs;
  final int unread;

  /// Chat-list state (local-only): archived out of the main lists,
  /// muted badge, pinned to the top, manually marked unread.
  final bool archived;
  final bool muted;
  final bool pinned;
  final bool markedUnread;

  Conversation({
    required this.peerUserId,
    required this.peerName,
    this.lastMessage,
    required this.lastTs,
    required this.unread,
    this.archived = false,
    this.muted = false,
    this.pinned = false,
    this.markedUnread = false,
  });

  factory Conversation.fromMap(Map<String, Object?> m) => Conversation(
        peerUserId: m['peer_user_id'] as String,
        peerName: m['peer_name'] as String,
        lastMessage: m['last_message'] as String?,
        lastTs: (m['last_ts'] as num).toInt(),
        unread: (m['unread'] as num).toInt(),
        archived: ((m['archived'] as num?)?.toInt() ?? 0) == 1,
        muted: ((m['muted'] as num?)?.toInt() ?? 0) == 1,
        pinned: ((m['chat_pinned'] as num?)?.toInt() ?? 0) == 1,
        markedUnread: ((m['marked_unread'] as num?)?.toInt() ?? 0) == 1,
      );
}
