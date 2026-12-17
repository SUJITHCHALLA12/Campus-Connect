import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../ble/ble_protocol.dart';
import '../ble/ble_transport.dart';
import '../ble/file_transfer.dart';
import '../core/constants.dart';
import '../core/identity.dart';
import '../core/payload_limits.dart';
import '../data/chat_repository.dart';
import '../data/models.dart';
import '../transfer/fast_file_transfer.dart';
import 'chat_screen.dart';
import 'forward_screen.dart';
import 'group_info_screen.dart';
import 'message_actions.dart';
import 'widgets/aurora_background.dart';
import 'widgets/glass_input_bar.dart';
import 'widgets/message_bubble.dart';

/// Group chat screen: same look as 1:1 chat, but messages fan out to
/// every member over their 1:1 BLE link, and incoming messages show
/// who sent them.
class GroupChatScreen extends StatefulWidget {
  final Group group;

  const GroupChatScreen({super.key, required this.group});

  @override
  State<GroupChatScreen> createState() => _GroupChatScreenState();
}

class _GroupChatScreenState extends State<GroupChatScreen> {
  final _controller = TextEditingController();
  final _scroll = ScrollController();
  ChatRepository? _repoRef;
  bool _sending = false;
  ChatMessage? _replyingTo;

  /// Multi-select mode: selected message ids (empty = not selecting).
  final Set<String> _selected = {};

  /// Per-message keys for jump-to-message.
  final Map<String, GlobalKey> _itemKeys = {};

  /// Latest list from the repository, cached for callbacks.
  List<ChatMessage> _lastMessages = const [];

  /// First unread incoming message when the group was opened.
  String? _firstUnreadId;

  bool _searching = false;
  String _searchQuery = '';
  int _searchIndex = 0;
  bool _jumpGuard = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Captured here: dispose() must not look up ancestors.
    _repoRef = context.read<ChatRepository>();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final repo = context.read<ChatRepository>();
      // Capture the unread divider BEFORE markGroupOpen zeroes it.
      final group = repo.groupById(widget.group.id);
      final unread = group?.unread ?? 0;
      if (unread > 0) {
        final msgs = await repo.messagesFor(widget.group.id);
        final incoming = msgs
            .where((m) => m.direction == MessageDirection.incoming)
            .toList();
        if (incoming.length >= unread && mounted) {
          setState(() {
            _firstUnreadId = incoming[incoming.length - unread].id;
          });
        }
      }
      await repo.markGroupOpen(widget.group.id);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _scroll.dispose();
    _repoRef?.clearOpen();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _controller.text.trim();
    if (text.isEmpty || _sending) return;
    // Issue #9: same up-front size check as the 1:1 composer —
    // clear limit message, draft kept.
    final tooLong = PayloadLimits.textTooLongMessage(text);
    if (tooLong != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tooLong),
          duration: const Duration(seconds: 4),
        ),
      );
      return;
    }
    final identity = context.read<IdentityStore>();
    final group = _currentGroup();
    if (_isRestricted(group, identity.userId)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Only the owner can send messages in this group.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    setState(() => _sending = true);
    _controller.clear();
    final replyingTo = _replyingTo;
    setState(() => _replyingTo = null);

    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();

    // The packet carries the full roster (including self) so receivers
    // who have never seen this group can create it with all names.
    // Owner + settings ride along so they learn the correct ones.
    final members = Map<String, String>.from(group.members)
      ..[identity.userId] = identity.displayName;
    final packet = BlePacket.groupMsg(
      from: identity.userId,
      name: identity.displayName,
      text: text,
      groupId: group.id,
      groupName: group.name,
      members: members,
      replyToId: replyingTo?.id,
      replyToText:
          replyingTo == null ? null : _quoteText(replyingTo),
      replyToSender:
          replyingTo == null ? null : _senderNameOf(replyingTo),
      ownerId: group.ownerId,
      permissions: group.permissions,
    );
    await repo.saveOutgoingGroupMsg(group: group, packet: packet);

    var delivered = 0;
    for (final memberId in group.members.keys) {
      if (await ble.sendTo(memberId, packet)) delivered++;
    }
    if (delivered == 0) {
      await repo.markFailed(packet.id);
      for (final memberId in group.members.keys) {
        repo.cancelOutboxRetry(memberId);
      }
      repo.scheduleGroupOutboxRetry(group.members.keys);
      repo.scheduleGroupOutboxRetry(group.members.keys);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'No members in range — message kept, will retry automatically.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } else {
      await repo.markDelivered(packet.id);
    }
    if (mounted) {
      setState(() => _sending = false);
      _scrollToBottom();
    }
  }

  void _scrollToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      _scroll.position.maxScrollExtent,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  /// Sends one packet to every member over their 1:1 link.
  Future<int> _fanOut(BlePacket packet) async {
    final ble = context.read<BleChatService>();
    var delivered = 0;
    for (final memberId in _currentGroup().members.keys) {
      if (await ble.sendTo(memberId, packet)) delivered++;
    }
    return delivered;
  }

  /// Fresh copy of this group from the repository (the widget's copy
  /// goes stale when settings/photo change elsewhere).
  Group _currentGroup() =>
      context.read<ChatRepository>().groupById(widget.group.id) ??
      widget.group;

  /// True when this phone may not send in [group]: owner-only
  /// messaging is on and this phone is not the owner. Groups with no
  /// known owner (pre-v0.9) are never restricted.
  bool _isRestricted(Group group, String myUserId) =>
      group.permissions.sendMessagesOnlyOwner &&
      group.ownerId != null &&
      group.ownerId != myUserId;

  String _quoteText(ChatMessage m) {
    switch (m.kind) {
      case MessageKind.voice:
        return '🎤 Voice message';
      case MessageKind.file:
        return m.fileName ?? m.text;
      case MessageKind.text:
        return m.text;
    }
  }

  String _senderNameOf(ChatMessage m) =>
      m.direction == MessageDirection.incoming
          ? _currentGroup().members[m.senderId] ?? 'Someone'
          : 'You';

  // ─── Resend ─────────────────────────────────────────────

  /// Resends a failed outgoing group message (tap on its bubble).
  /// The failed row is removed first and a fresh message is fanned
  /// out, so members can never receive a duplicate of the same id.
  Future<void> _resend(ChatMessage message) async {
    final repo = context.read<ChatRepository>();
    final text = message.text;
    final replyToId = message.replyToId;
    final replyToText = message.replyToText;
    final replyToSender = message.replyToSender;
    final forwarded = message.forwarded;
    await repo.deleteMessageLocal(message.id);

    final identity = context.read<IdentityStore>();
    final group = _currentGroup();
    final members = Map<String, String>.from(group.members)
      ..[identity.userId] = identity.displayName;
    final packet = BlePacket.groupMsg(
      from: identity.userId,
      name: identity.displayName,
      text: text,
      groupId: group.id,
      groupName: group.name,
      members: members,
      replyToId: replyToId,
      replyToText: replyToText,
      replyToSender: replyToSender,
      forwarded: forwarded,
      ownerId: group.ownerId,
      permissions: group.permissions,
    );
    await repo.saveOutgoingGroupMsg(group: group, packet: packet);
    final delivered = await _fanOut(packet);
    if (delivered == 0) {
      await repo.markFailed(packet.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Still out of range — tap the message to retry.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } else {
      await repo.markDelivered(packet.id);
    }
    if (mounted) _scrollToBottom();
  }

  // ─── Message actions ──────────────────────────────────────

  void _showActions(ChatMessage message, Offset anchor) {
    final isOwn = message.direction == MessageDirection.outgoing;
    // Edit window: own text message, within 15 minutes of sending.
    final canEdit = isOwn &&
        !message.deleted &&
        message.kind == MessageKind.text &&
        message.status != MessageStatus.failed &&
        DateTime.now().millisecondsSinceEpoch - message.ts <
            15 * 60 * 1000;
    showMessageActionsMenu(
      context,
      anchor: anchor,
      message: message,
      isOwn: isOwn,
      canEdit: canEdit,
      callbacks: MessageActionCallbacks(
        onReply: () => setState(() => _replyingTo = message),
        onReact: (emoji) => _react(message, emoji),
        onEdit: canEdit ? () => _editMessage(message) : null,
        onCopy: message.kind == MessageKind.text && !message.deleted
            ? () async {
                await Clipboard.setData(
                    ClipboardData(text: message.text));
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Copied'),
                      duration: Duration(seconds: 1),
                    ),
                  );
                }
              }
            : null,
        onForward: () => _forwardMessage(message),
        onInfo: () => _showInfo(message),
        onDeleteForMe: () =>
            context.read<ChatRepository>().deleteMessageLocal(message.id),
        onDeleteForEveryone: isOwn && !message.deleted
            ? () async {
                final identity = context.read<IdentityStore>();
                final packet = BlePacket.deleteMsg(
                  from: identity.userId,
                  name: identity.displayName,
                  deleteId: message.id,
                  groupId: widget.group.id,
                );
                await _fanOut(packet);
                // Tombstone locally too — both sides render
                // "This message was deleted".
                await context
                    .read<ChatRepository>()
                    .tombstoneMessage(message.id);
              }
            : null,
        onToggleStar: () =>
            context.read<ChatRepository>().toggleStar(message.id),
        onTogglePin: () => context
            .read<ChatRepository>()
            .setMessagePinned(message.id, !message.pinned),
        onSelect: () => setState(() => _selected.add(message.id)),
        onReplyPrivately: !isOwn && !message.deleted
            ? () {
                // Open the author's 1:1 chat with this message
                // attached as the reply quote.
                final group = _currentGroup();
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => ChatScreen(
                      peerUserId: message.senderId,
                      peerName:
                          group.members[message.senderId] ?? 'Someone',
                      initialReplyTo: message,
                    ),
                  ),
                );
              }
            : null,
      ),
    );
  }

  Future<void> _react(ChatMessage message, String emoji) async {
    final identity = context.read<IdentityStore>();
    final repo = context.read<ChatRepository>();
    await repo.toggleReaction(message.id, identity.userId, emoji);
    final packet = BlePacket.react(
      from: identity.userId,
      name: identity.displayName,
      reactId: message.id,
      emoji: emoji,
      groupId: widget.group.id,
    );
    await _fanOut(packet);
  }

  Future<void> _editMessage(ChatMessage message) async {
    final controller = TextEditingController(text: message.text);
    final newText = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: CcColors.deepSea,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20)),
        title: Text('Edit message',
            style: GoogleFonts.nunito(
                fontWeight: FontWeight.w700,
                color: CcColors.textPrimary)),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          style: GoogleFonts.dmSans(color: CcColors.textPrimary),
          decoration: const InputDecoration(hintText: 'Message'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (newText == null || newText.isEmpty || newText == message.text) {
      return;
    }
    final editTooLong = PayloadLimits.textTooLongMessage(newText);
    if (editTooLong != null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(editTooLong),
            duration: const Duration(seconds: 4),
          ),
        );
      }
      return;
    }
    final identity = context.read<IdentityStore>();
    final repo = context.read<ChatRepository>();
    await repo.updateMessageText(message.id, newText);
    final packet = BlePacket.edit(
      from: identity.userId,
      name: identity.displayName,
      editId: message.id,
      text: newText,
      groupId: widget.group.id,
    );
    await _fanOut(packet);
  }

  String _timeLabel(int ts) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ts);
    return '${dt.hour % 12 == 0 ? 12 : dt.hour % 12}:${dt.minute.toString().padLeft(2, '0')} ${dt.hour < 12 ? 'AM' : 'PM'}';
  }

  void _showInfo(ChatMessage message) {
    final statusLabel = switch (message.status) {
      MessageStatus.read => 'Read',
      MessageStatus.delivered => 'Delivered',
      MessageStatus.failed => 'Failed',
      MessageStatus.sending => 'Sending…',
      MessageStatus.sent => 'Sent',
    };
    final typeLabel = switch (message.kind) {
      MessageKind.text => 'Text',
      MessageKind.file => 'File',
      MessageKind.voice => 'Voice',
    };
    final lines = StringBuffer()
      ..writeln('Type: $typeLabel')
      ..writeln('Sent: ${_timeLabel(message.ts)}')
      ..writeln('Status: $statusLabel');
    if (message.deliveredAt != null) {
      lines.writeln('Delivered: ${_timeLabel(message.deliveredAt!)}');
    }
    if (message.readAt != null) {
      lines.writeln('Read: ${_timeLabel(message.readAt!)}');
    }
    if (message.edited) lines.writeln('Edited: yes');
    if (message.deleted) lines.writeln('Deleted for everyone');
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: CcColors.deepSea,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20)),
        title: Text('Message info',
            style: GoogleFonts.nunito(
                fontWeight: FontWeight.w700,
                color: CcColors.textPrimary)),
        content: Text(
          lines.toString().trim(),
          style: GoogleFonts.dmSans(
              color: CcColors.textSecondary, fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _forwardMessage(ChatMessage message) async {
    final target = await Navigator.of(context).push<ForwardTarget>(
      MaterialPageRoute(builder: (_) => const ForwardScreen()),
    );
    if (target == null || !mounted) return;
    await _forwardTo(message, target);
  }

  /// Sends one forwarded copy of [message] to [target].
  Future<void> _forwardTo(
      ChatMessage message, ForwardTarget target) async {
    if (message.kind != MessageKind.text) {
      // Files/voice forward to 1:1 chats only (group file transfer
      // is not built yet) — and this screen has no file sender.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content:
                Text('Forwarding files from groups isn\'t supported yet.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    final identity = context.read<IdentityStore>();
    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();
    if (target.group != null) {
      final group = target.group!;
      final members = Map<String, String>.from(group.members)
        ..[identity.userId] = identity.displayName;
      final packet = BlePacket.groupMsg(
        from: identity.userId,
        name: identity.displayName,
        text: message.text,
        groupId: group.id,
        groupName: group.name,
        members: members,
        forwarded: true,
        ownerId: group.ownerId,
        permissions: group.permissions,
      );
      await repo.saveOutgoingGroupMsg(group: group, packet: packet);
      for (final memberId in group.members.keys) {
        await ble.sendTo(memberId, packet);
      }
      await repo.markDelivered(packet.id);
    } else {
      final packet = BlePacket.msg(
        from: identity.userId,
        name: identity.displayName,
        text: message.text,
        forwarded: true,
      );
      await repo.saveOutgoing(
        peerUserId: target.peerUserId!,
        peerName: target.peerName ?? 'Chat',
        packet: packet,
      );
      await ble.sendTo(target.peerUserId!, packet);
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Forwarded to ${target.displayName}'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  // ─── Jump to message / search / selection ─────────────────

  GlobalKey _keyFor(String id) =>
      _itemKeys.putIfAbsent(id, () => GlobalKey());

  void _jumpToMessage(String id) {
    final index = _lastMessages.indexWhere((m) => m.id == id);
    if (index == -1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Original message is not available.'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    _jumpGuard = true;
    if (_scroll.hasClients) {
      final target = (index * 92.0)
          .clamp(0.0, _scroll.position.maxScrollExtent);
      _scroll.jumpTo(target);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final keyContext = _itemKeys[id]?.currentContext;
      if (keyContext != null) {
        Scrollable.ensureVisible(
          keyContext,
          alignment: 0.35,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
      Future.delayed(const Duration(milliseconds: 700), () {
        _jumpGuard = false;
      });
    });
  }

  List<ChatMessage> get _searchMatches {
    if (_searchQuery.isEmpty) return const [];
    final q = _searchQuery.toLowerCase();
    return _lastMessages
        .where((m) =>
            !m.deleted && m.text.toLowerCase().contains(q))
        .toList();
  }

  void _jumpToMatch(int delta) {
    final matches = _searchMatches;
    if (matches.isEmpty) return;
    setState(() {
      _searchIndex = (_searchIndex + delta) % matches.length;
      if (_searchIndex < 0) _searchIndex += matches.length;
    });
    _jumpToMessage(matches[_searchIndex].id);
  }

  void _toggleSelected(ChatMessage m) {
    setState(() {
      if (!_selected.remove(m.id)) _selected.add(m.id);
    });
  }

  Future<void> _bulkForward() async {
    final chosen = _lastMessages
        .where((m) =>
            _selected.contains(m.id) &&
            !m.deleted &&
            m.kind == MessageKind.text)
        .toList();
    if (chosen.isEmpty) {
      if (mounted) setState(_selected.clear);
      return;
    }
    final target = await Navigator.of(context).push<ForwardTarget>(
      MaterialPageRoute(builder: (_) => const ForwardScreen()),
    );
    if (target == null || !mounted) return;
    for (final m in chosen) {
      await _forwardTo(m, target);
    }
    if (mounted) setState(_selected.clear);
  }

  Future<void> _bulkDelete() async {
    final repo = context.read<ChatRepository>();
    for (final id in _selected.toList()) {
      await repo.deleteMessageLocal(id);
    }
    if (mounted) setState(_selected.clear);
  }

  Future<void> _bulkStar() async {
    final repo = context.read<ChatRepository>();
    final chosen = _lastMessages
        .where((m) => _selected.contains(m.id))
        .toList();
    final target = chosen.any((m) => !m.starred);
    for (final m in chosen) {
      if (m.starred != target) await repo.toggleStar(m.id);
    }
    if (mounted) setState(_selected.clear);
  }

  /// App bar replacement while multi-select is active.
  Widget _selectionBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 12, 8),
      decoration: BoxDecoration(
        color: CcColors.abyss.withValues(alpha: 0.7),
        border: Border(
          bottom: BorderSide(
            color: CcColors.glassBorder.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: () => setState(_selected.clear),
            icon: const Icon(Icons.close_rounded,
                color: CcColors.textPrimary),
          ),
          Expanded(
            child: Text(
              '${_selected.length} selected',
              style: GoogleFonts.nunito(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: CcColors.textPrimary,
              ),
            ),
          ),
          IconButton(
            onPressed: _bulkStar,
            icon: const Icon(Icons.star_outline_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Star',
          ),
          IconButton(
            onPressed: _bulkForward,
            icon: const Icon(Icons.forward_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Forward',
          ),
          IconButton(
            onPressed: _bulkDelete,
            icon: const Icon(Icons.delete_outline_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Delete for me',
          ),
        ],
      ),
    );
  }

  /// App bar replacement while searching inside this group.
  Widget _searchBar() {
    final matches = _searchMatches;
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 8, 8),
      decoration: BoxDecoration(
        color: CcColors.abyss.withValues(alpha: 0.7),
        border: Border(
          bottom: BorderSide(
            color: CcColors.glassBorder.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: () => setState(() {
              _searching = false;
              _searchQuery = '';
            }),
            icon: const Icon(Icons.arrow_back_rounded,
                color: CcColors.textPrimary),
          ),
          Expanded(
            child: TextField(
              autofocus: true,
              style: GoogleFonts.dmSans(color: CcColors.textPrimary),
              decoration: InputDecoration(
                hintText: 'Search in this group…',
                hintStyle:
                    GoogleFonts.dmSans(color: CcColors.textMuted),
                border: InputBorder.none,
              ),
              onChanged: (v) => setState(() {
                _searchQuery = v.trim();
                _searchIndex = 0;
              }),
              onSubmitted: (_) => _jumpToMatch(0),
            ),
          ),
          if (_searchQuery.isNotEmpty)
            Text(
              matches.isEmpty
                  ? '0 results'
                  : '${_searchIndex + 1}/${matches.length}',
              style: GoogleFonts.dmSans(
                fontSize: 12,
                color: CcColors.textMuted,
              ),
            ),
          IconButton(
            onPressed: matches.isEmpty ? null : () => _jumpToMatch(-1),
            icon: const Icon(Icons.keyboard_arrow_up_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Previous match',
          ),
          IconButton(
            onPressed: matches.isEmpty ? null : () => _jumpToMatch(1),
            icon: const Icon(Icons.keyboard_arrow_down_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Next match',
          ),
        ],
      ),
    );
  }

  /// Slim banner under the app bar showing the pinned message.
  Widget _pinnedBanner(ChatMessage pinned) {
    return GestureDetector(
      onTap: () => _jumpToMessage(pinned.id),
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        decoration: BoxDecoration(
          color: CcColors.abyss.withValues(alpha: 0.7),
          border: Border(
            bottom: BorderSide(
              color: CcColors.glassBorder.withValues(alpha: 0.5),
              width: 1,
            ),
          ),
        ),
        child: Row(
          children: [
            const Icon(Icons.push_pin_rounded,
                size: 16, color: CcColors.aquaCore),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Pinned message',
                    style: GoogleFonts.nunito(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: CcColors.aquaCore,
                    ),
                  ),
                  Text(
                    pinned.deleted
                        ? 'This message was deleted'
                        : _quoteText(pinned),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.dmSans(
                      fontSize: 13,
                      color: CcColors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: () => context
                  .read<ChatRepository>()
                  .setMessagePinned(pinned.id, false),
              icon: const Icon(Icons.close_rounded,
                  color: CcColors.textMuted, size: 18),
              tooltip: 'Unpin',
            ),
          ],
        ),
      ),
    );
  }

  /// "Unread messages" divider above the first unseen message.
  Widget _unreadDivider() {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8),
      padding:
          const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: CcColors.deepSea,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: CcColors.glassBorder.withValues(alpha: 0.5),
        ),
      ),
      child: Text(
        'Unread messages',
        style: GoogleFonts.nunito(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: CcColors.aquaCore,
        ),
      ),
    );
  }

  Widget _replyPreviewBar() {
    final replyingTo = _replyingTo;
    if (replyingTo == null) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      decoration: BoxDecoration(
        color: CcColors.abyss.withValues(alpha: 0.7),
        border: Border(
          top: BorderSide(
            color: CcColors.glassBorder.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 34,
            decoration: BoxDecoration(
              color: CcColors.aquaCore,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Replying to ${_senderNameOf(replyingTo)}',
                  style: GoogleFonts.nunito(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: CcColors.aquaCore,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  _quoteText(replyingTo),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.dmSans(
                    fontSize: 13,
                    color: CcColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () => setState(() => _replyingTo = null),
            icon: const Icon(
              Icons.close_rounded,
              color: CcColors.textMuted,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.watch<ChatRepository>();
    final identity = context.watch<IdentityStore>();
    final group =
        repo.groupById(widget.group.id) ?? widget.group;
    final memberCount = group.members.length + 1;
    final restricted = _isRestricted(group, identity.userId);

    return Scaffold(
      body: Stack(
        children: [
          const AuroraBackground(),
          SafeArea(
            child: Column(
              children: [
                if (_selected.isNotEmpty)
                  _selectionBar()
                else if (_searching)
                  _searchBar()
                else
                  _appBar(group, memberCount),
                Expanded(
                  child: FutureBuilder<List<ChatMessage>>(
                    future: repo.messagesFor(group.id),
                    builder: (context, snapshot) {
                      final messages =
                          snapshot.data ?? const <ChatMessage>[];
                      _lastMessages = messages;
                      if (!_searching &&
                          !_jumpGuard &&
                          _selected.isEmpty) {
                        WidgetsBinding.instance.addPostFrameCallback(
                            (_) => _scrollToBottom());
                      }
                      if (messages.isEmpty) {
                        return Center(
                          child: Padding(
                            padding: const EdgeInsets.all(32),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 72,
                                  height: 72,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: CcColors.aquaGradient,
                                    boxShadow: CcColors.cyanGlow,
                                  ),
                                  child: const Icon(
                                    Icons.group_rounded,
                                    size: 34,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  'Say hi to ${group.name}',
                                  style: GoogleFonts.nunito(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    color: CcColors.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'Messages go to all $memberCount members over Bluetooth. Anyone out of range misses this one.',
                                  textAlign: TextAlign.center,
                                  style: GoogleFonts.dmSans(
                                    fontSize: 13,
                                    color: CcColors.textMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }
                      ChatMessage? pinned;
                      for (final m in messages) {
                        if (m.pinned) {
                          pinned = m;
                          break;
                        }
                      }
                      return Column(
                        children: [
                          if (pinned != null) _pinnedBanner(pinned),
                          Expanded(
                            child: ListView.builder(
                              controller: _scroll,
                              padding: const EdgeInsets.fromLTRB(
                                  12, 8, 12, 12),
                              itemCount: messages.length,
                              itemBuilder: (_, i) {
                                final m = messages[i];
                                final senderName = m.direction ==
                                        MessageDirection.incoming
                                    ? group.members[m.senderId] ??
                                        'Someone'
                                    : null;
                                final bubble = MessageBubble(
                                  key: _keyFor(m.id),
                                  message: m,
                                  senderName: senderName,
                                  progress: repo.fileProgress[m.id],
                                  selecting: _selected.isNotEmpty,
                                  selected: _selected.contains(m.id),
                                  onLongPressStart:
                                      _selected.isNotEmpty
                                          ? null
                                          : (pos) =>
                                              _showActions(m, pos),
                                  onTap: _selected.isNotEmpty
                                      ? () => _toggleSelected(m)
                                      : m.direction ==
                                                  MessageDirection
                                                      .outgoing &&
                                              m.status ==
                                                  MessageStatus.failed
                                          ? () => _resend(m)
                                          : null,
                                  onSwipeReply: _selected.isNotEmpty
                                      ? null
                                      : () => setState(
                                          () => _replyingTo = m),
                                  onReactionTap: (pos) =>
                                      _showActions(m, pos),
                                  onQuoteTap: m.replyToId == null
                                      ? null
                                      : () => _jumpToMessage(
                                          m.replyToId!),
                                );
                                if (m.id == _firstUnreadId) {
                                  return Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      _unreadDivider(),
                                      bubble,
                                    ],
                                  );
                                }
                                return bubble;
                              },
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                if (_replyingTo != null && _selected.isEmpty)
                  _replyPreviewBar(),
                if (restricted && _selected.isEmpty)
                  _restrictedNotice(),
                if (_selected.isEmpty)
                  GlassInputBar(
                    controller: _controller,
                    onSend: _send,
                    isSending: _sending,
                    enabled: !restricted,
                    onAttachImage: () =>
                        _pickAndSendFile(FileType.image),
                    onAttachFile: () =>
                        _pickAndSendFile(FileType.any),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Notice shown above the composer when owner-only messaging is
  /// on and this phone is not the owner.
  Widget _restrictedNotice() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: CcColors.abyss.withValues(alpha: 0.7),
        border: Border(
          top: BorderSide(
            color: CcColors.glassBorder.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.lock_outline_rounded,
              color: CcColors.textMuted, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Only the owner can send messages in this group.',
              style: GoogleFonts.dmSans(
                fontSize: 13,
                color: CcColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ─── File sending ───────────────────────────────────────

  /// Picks an image or a file and fans it out to every member.
  /// Same path-only picker fix as the 1:1 chat (see ChatScreen):
  /// no `withData` (binder risk), failures surface a snackbar.
  Future<void> _pickAndSendFile(FileType type) async {
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: type,
        allowMultiple: false,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not open the file picker: $e'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
      return;
    }
    if (result == null || result.files.isEmpty) return;
    final picked = result.files.single;

    final path = picked.path;
    if (path == null || path.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Could not read that file — try one stored on this phone.'),
            duration: Duration(seconds: 3),
          ),
        );
      }
      return;
    }
    // The file is stat'ed + read inside _sendFileBytes (bytes are
    // only loaded for the 1 MB BLE fallback).
    await _sendFileBytes(
      filePath: path,
      fileName: picked.name,
      mimeType: mimeForFileName(picked.name),
    );
  }

  /// Fans one file transfer out to every member. One outgoing file
  /// message is stored in the group conversation; members who are out
  /// of range simply miss the file (same as group text).
  ///
  /// Each member gets the fast path (Nearby → Wi-Fi Direct → BLE),
  /// same as 1:1 files — see [FastFileTransferService].
  Future<void> _sendFileBytes({
    required String filePath,
    required String fileName,
    required String mimeType,
  }) async {
    final file = File(filePath);
    int fileSize;
    try {
      fileSize = await file.length();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not read that file.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    if (fileSize > FastTransferConfig.fastMaxFileSize) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File too big — 100 MB max.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    // Bytes are only needed for the BLE fallback (1 MB cap).
    Uint8List? bytes;
    if (fileSize <= FileTransferConfig.maxFileSize) {
      try {
        bytes = await file.readAsBytes();
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not read that file.'),
              duration: Duration(seconds: 2),
            ),
          );
        }
        return;
      }
    }

    final repo = context.read<ChatRepository>();
    final fast = context.read<FastFileTransferService>();
    final group = _currentGroup();
    final transferId = const Uuid().v4();

    await repo.saveOutgoingGroupFile(
      group: group,
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      filePath: filePath,
      ts: DateTime.now().millisecondsSinceEpoch,
    );
    var delivered = 0;
    for (final memberId in group.members.keys) {
      try {
        final ok = await fast.sendFile(
          peerUserId: memberId,
          filePath: filePath,
          fileName: fileName,
          mimeType: mimeType,
          transferId: transferId,
          fileSize: fileSize,
          bytes: bytes,
          groupId: group.id,
          onProgress: (p) => repo.updateFileProgress(transferId, p),
        );
        if (ok) delivered++;
      } catch (_) {
        // This member missed the file; the others still get it.
      }
    }
    if (delivered == 0) {
      await repo.markFailed(transferId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File not delivered — no members in range.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } else {
      await repo.markDelivered(transferId);
    }
    if (mounted) _scrollToBottom();
  }

  Widget _appBar(Group group, int memberCount) {
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 12, 8),
      decoration: BoxDecoration(
        color: CcColors.abyss.withValues(alpha: 0.7),
        border: Border(
          bottom: BorderSide(
            color: CcColors.glassBorder.withValues(alpha: 0.5),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.arrow_back_rounded,
                color: CcColors.textPrimary),
          ),
          Expanded(
            child: GestureDetector(
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => GroupInfoScreen(group: group),
                ),
              ),
              child: Row(
                children: [
                  _groupAvatar(group),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          group.name,
                          style: GoogleFonts.nunito(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: CcColors.textPrimary,
                          ),
                        ),
                        Text(
                          '$memberCount members',
                          style: GoogleFonts.dmSans(
                            fontSize: 12,
                            color: CcColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            onPressed: () => setState(() {
              _searching = true;
              _searchQuery = '';
              _searchIndex = 0;
            }),
            icon: const Icon(Icons.search_rounded,
                color: CcColors.textPrimary),
            tooltip: 'Search in chat',
          ),
        ],
      ),
    );
  }

  /// Group avatar: the group photo when one is set, otherwise the
  /// initial. The photo is local-only (see GroupInfoScreen).
  Widget _groupAvatar(Group group) {
    final photoPath = group.photoPath;
    if (photoPath != null && File(photoPath).existsSync()) {
      return Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          image: DecorationImage(
            image: FileImage(File(photoPath)),
            fit: BoxFit.cover,
          ),
        ),
      );
    }
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: CcColors.aquaGradient,
      ),
      child: Center(
        child: Text(
          group.name.isEmpty ? '?' : group.name[0].toUpperCase(),
          style: GoogleFonts.nunito(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}
