import 'dart:async';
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
import '../ble/peer_gate.dart';
import '../core/constants.dart';
import '../core/identity.dart';
import '../core/payload_limits.dart';
import '../core/theme/chat_theme_store.dart';
import '../core/theme/chat_themes.dart';
import '../data/chat_repository.dart';
import '../data/models.dart';
import '../transfer/fast_file_transfer.dart';
import 'forward_screen.dart';
import 'message_actions.dart';
import 'widgets/aurora_background.dart';
import 'widgets/glass_input_bar.dart';
import 'widgets/message_bubble.dart';

/// 1:1 chat with a nearby phone — glass app bar, bubbles and composer,
/// powered by the BLE transport underneath.
class ChatScreen extends StatefulWidget {
  final String peerUserId;
  final String peerName;

  /// A message to pre-attach as a reply quote (Reply Privately from a
  /// group chat opens the 1:1 chat with the quote already set).
  final ChatMessage? initialReplyTo;

  const ChatScreen({
    super.key,
    required this.peerUserId,
    required this.peerName,
    this.initialReplyTo,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _controller = TextEditingController();
  final _scroll = ScrollController();
  ChatRepository? _repoRef;
  bool _sending = false;
  ChatMessage? _replyingTo;
  double? _distanceM;
  Timer? _distanceTimer;

  /// Multi-select mode: selected message ids (empty = not selecting).
  final Set<String> _selected = {};

  /// Per-message keys for jump-to-message (quote tap, pinned banner,
  /// search results).
  final Map<String, GlobalKey> _itemKeys = {};

  /// Latest list from the repository, cached for callbacks (search,
  /// jump) that live outside the list builder.
  List<ChatMessage> _lastMessages = const [];

  /// First unread incoming message when the chat was opened — the
  /// "Unread messages" divider sits above it.
  String? _firstUnreadId;

  bool _searching = false;
  String _searchQuery = '';
  int _searchIndex = 0;

  /// Suppresses the auto-scroll-to-bottom for one jump-to-message.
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
    _replyingTo = widget.initialReplyTo;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final repo = context.read<ChatRepository>();
      // Capture the unread divider BEFORE markOpen zeroes the count.
      Conversation? convo;
      for (final c in repo.conversations) {
        if (c.peerUserId == widget.peerUserId) {
          convo = c;
          break;
        }
      }
      final unread = convo?.unread ?? 0;
      if (unread > 0) {
        final msgs = await repo.messagesFor(widget.peerUserId);
        final incoming = msgs
            .where((m) => m.direction == MessageDirection.incoming)
            .toList();
        if (incoming.length >= unread && mounted) {
          setState(() {
            _firstUnreadId = incoming[incoming.length - unread].id;
          });
        }
      }
      await repo.markOpen(widget.peerUserId);
      _refreshDistance();
    });
    // Live distance: re-read the smoothed RSSI estimate every 30 s.
    _distanceTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _refreshDistance(),
    );
  }

  @override
  void dispose() {
    _distanceTimer?.cancel();
    _controller.dispose();
    _scroll.dispose();
    _repoRef?.clearOpen();
    super.dispose();
  }

  void _refreshDistance() {
    final d = context
        .read<BleChatService>()
        .distanceToUser(widget.peerUserId);
    if (mounted && d != _distanceM) {
      setState(() => _distanceM = d);
    }
  }

  /// Short text used when quoting a message in a reply.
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
      m.direction == MessageDirection.incoming ? widget.peerName : 'You';

  Future<void> _send() async {
    final text = _controller.text.trim();
    if (text.isEmpty || _sending) return;
    // Issue #9: reject oversized text up front with the limit
    // spelled out, and KEEP the draft so nothing is lost. The
    // old path stored it, failed on the wire, and blamed range.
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
    setState(() => _sending = true);
    _controller.clear();
    final replyingTo = _replyingTo;
    setState(() => _replyingTo = null);

    final identity = context.read<IdentityStore>();
    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();

    final packet = BlePacket.msg(
      from: identity.userId,
      name: identity.displayName,
      text: text,
      replyToId: replyingTo?.id,
      replyToText:
          replyingTo == null ? null : _quoteText(replyingTo),
      replyToSender:
          replyingTo == null ? null : _senderNameOf(replyingTo),
    );
    await repo.saveOutgoing(
      peerUserId: widget.peerUserId,
      peerName: widget.peerName,
      packet: packet,
    );
    final ok = await ble.sendTo(widget.peerUserId, packet);
    if (!ok) {
      await repo.markFailed(packet.id);
      // Issue #8: automatic retry with exponential backoff —
      // a brief disconnect heals itself; after the attempt
      // budget the bubble stays failed for tap-to-retry.
      repo.scheduleOutboxRetry(widget.peerUserId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Not in range — message kept, will retry automatically.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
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

  /// Picks an image or a file and sends it to the peer (fast
  /// transfer: Nearby → Wi-Fi Direct → BLE, 100 MB cap — see
  /// [FastTransferConfig]).
  ///
  /// Path-only picking: the old code passed `withData: true`, which
  /// pushes up to 1 MB of bytes through the Android binder (a
  /// TransactionTooLarge failure for larger picks) for bytes we then
  /// re-read from the path anyway. The profile-photo picker uses the
  /// same path-only pattern. Failures now surface a snackbar instead
  /// of silently doing nothing — the old `if (bytes == null) return`
  /// is why the button looked dead when a pick yielded no usable
  /// bytes/path (e.g. cloud-provider files).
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
      kind: MessageKind.file,
    );
  }

  /// Sends a recorded voice note to the peer, as a voice message
  /// (same file transfer, audio mime type).
  Future<void> _sendVoice(File file) async {
    await _sendFileBytes(
      filePath: file.path,
      fileName: 'voice.m4a',
      mimeType: 'audio/m4a',
      kind: MessageKind.voice,
    );
  }

  /// Shared send path for picked files and voice notes.
  ///
  /// Routes through [FastFileTransferService]: Nearby Connections,
  /// then Wi-Fi Direct, then BLE. Files over the 1 MB BLE cap are
  /// never loaded into memory — the fast paths stream from disk and
  /// the BLE fallback refuses them anyway.
  Future<void> _sendFileBytes({
    required String filePath,
    required String fileName,
    required String mimeType,
    required MessageKind kind,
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
    final transferId = const Uuid().v4();

    await repo.saveOutgoingFile(
      peerUserId: widget.peerUserId,
      peerName: widget.peerName,
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      filePath: filePath,
      ts: DateTime.now().millisecondsSinceEpoch,
      kind: kind,
    );
    try {
      final ok = await fast.sendFile(
        peerUserId: widget.peerUserId,
        filePath: filePath,
        fileName: fileName,
        mimeType: mimeType,
        transferId: transferId,
        fileSize: fileSize,
        bytes: bytes,
        kind: kind,
        onProgress: (p) => repo.updateFileProgress(transferId, p),
      );
      if (!ok) throw StateError('Fast transfer failed');
      await repo.markDelivered(transferId);
    } catch (_) {
      await repo.markFailed(transferId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File not delivered — peer may be out of range.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }
    if (mounted) _scrollToBottom();
  }

  // ─── Resend ─────────────────────────────────────────────

  /// Resends a failed outgoing message (tap on its bubble). The
  /// failed row is removed first and a fresh message is sent with the
  /// same text / file / reply / forwarded fields, so the peer can
  /// never receive a duplicate of the same id.
  Future<void> _resend(ChatMessage message) async {
    final repo = context.read<ChatRepository>();
    final text = message.text;
    final kind = message.kind;
    final fileName = message.fileName;
    final mimeType = message.mimeType;
    final filePath = message.filePath;
    final replyToId = message.replyToId;
    final replyToText = message.replyToText;
    final replyToSender = message.replyToSender;
    final forwarded = message.forwarded;
    await repo.deleteMessageLocal(message.id);

    if (kind == MessageKind.text) {
      final identity = context.read<IdentityStore>();
      final ble = context.read<BleChatService>();
      final packet = BlePacket.msg(
        from: identity.userId,
        name: identity.displayName,
        text: text,
        replyToId: replyToId,
        replyToText: replyToText,
        replyToSender: replyToSender,
        forwarded: forwarded,
      );
      await repo.saveOutgoing(
        peerUserId: widget.peerUserId,
        peerName: widget.peerName,
        packet: packet,
      );
      final ok = await ble.sendTo(widget.peerUserId, packet);
      if (!ok) {
        await repo.markFailed(packet.id);
        repo.cancelOutboxRetry(widget.peerUserId);
        repo.scheduleOutboxRetry(widget.peerUserId);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Still out of range — tap the message to retry.'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
      if (mounted) _scrollToBottom();
      return;
    }

    // File / voice: re-send the same local file.
    if (filePath == null || filePath.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Original file not found — cannot resend.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    try {
      await _sendFileBytes(
        fileName: fileName ?? text,
        mimeType: mimeType ?? 'application/octet-stream',
        filePath: filePath,
        kind: kind,
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Original file not found — cannot resend.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }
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
                final ble = context.read<BleChatService>();
                final packet = BlePacket.deleteMsg(
                  from: identity.userId,
                  name: identity.displayName,
                  deleteId: message.id,
                );
                await ble.sendTo(widget.peerUserId, packet);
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
      ),
    );
  }

  Future<void> _react(ChatMessage message, String emoji) async {
    final identity = context.read<IdentityStore>();
    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();
    await repo.toggleReaction(message.id, identity.userId, emoji);
    final packet = BlePacket.react(
      from: identity.userId,
      name: identity.displayName,
      reactId: message.id,
      emoji: emoji,
    );
    await ble.sendTo(widget.peerUserId, packet);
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
    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();
    await repo.updateMessageText(message.id, newText);
    final packet = BlePacket.edit(
      from: identity.userId,
      name: identity.displayName,
      editId: message.id,
      text: newText,
    );
    await ble.sendTo(widget.peerUserId, packet);
  }

  String _timeLabel(int ts) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ts);
    return '${dt.hour % 12 == 0 ? 12 : dt.hour % 12}:${dt.minute.toString().padLeft(2, '0')} ${dt.hour < 12 ? 'AM' : 'PM'}';
  }

  void _showInfo(ChatMessage message) {
    final sentLabel = _timeLabel(message.ts);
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
      ..writeln('Sent: $sentLabel')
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

  /// Sends one forwarded copy of [message] to [target] (the normal
  /// send path — the copy is a fresh message with forwarded: true).
  Future<void> _forwardTo(ChatMessage message, ForwardTarget target) async {
    final identity = context.read<IdentityStore>();
    final ble = context.read<BleChatService>();
    final repo = context.read<ChatRepository>();

    if (message.kind == MessageKind.text) {
      if (target.group != null) {
        // Forward into a group: fan out a group message.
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
      return;
    }

    // Files and voice notes forward to 1:1 chats only.
    if (target.group != null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Forwarding files to groups isn\'t supported yet.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    final path = message.filePath;
    if (path == null || path.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File is not available to forward.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    final peerUserId = target.peerUserId!;
    final transferId = const Uuid().v4();
    final file = File(path);
    int fileSize;
    try {
      fileSize = await file.length();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('File is not available to forward.'),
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
              content: Text('File is not available to forward.'),
              duration: Duration(seconds: 2),
            ),
          );
        }
        return;
      }
    }
    final fast = context.read<FastFileTransferService>();
    await repo.saveOutgoingFile(
      peerUserId: peerUserId,
      peerName: target.peerName ?? 'Chat',
      transferId: transferId,
      fileName: message.fileName ?? message.text,
      fileSize: fileSize,
      mimeType: message.mimeType ?? 'application/octet-stream',
      filePath: path,
      ts: DateTime.now().millisecondsSinceEpoch,
      kind: message.kind,
    );
    try {
      final ok = await fast.sendFile(
        peerUserId: peerUserId,
        filePath: path,
        fileName: message.fileName ?? message.text,
        mimeType: message.mimeType ?? 'application/octet-stream',
        transferId: transferId,
        fileSize: fileSize,
        bytes: bytes,
        kind: message.kind,
        onProgress: (p) => repo.updateFileProgress(transferId, p),
      );
      if (!ok) throw StateError('Fast transfer failed');
      await repo.markDelivered(transferId);
    } catch (_) {
      await repo.markFailed(transferId);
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

  /// Scrolls so the message [id] is on screen: jump near its index
  /// first (the list only builds visible items), then ensureVisible
  /// on its key for the exact landing.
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
      _searchIndex =
          (_searchIndex + delta) % matches.length;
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
        .where((m) => _selected.contains(m.id) && !m.deleted)
        .toList();
    if (chosen.isEmpty) return;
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
    // Star everything unstarred; if all are starred already, unstar.
    final target = chosen.any((m) => !m.starred);
    for (final m in chosen) {
      if (m.starred != target) await repo.toggleStar(m.id);
    }
    if (mounted) setState(_selected.clear);
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.watch<ChatRepository>();
    final ble = context.watch<BleChatService>();
    final theme = context
        .watch<ChatThemeStore>()
        .themeFor(widget.peerUserId);
    final connected = ble.linkForUser(widget.peerUserId) != null;
    final blocked = repo.isBlocked(widget.peerUserId);

    return Scaffold(
      body: Stack(
        children: [
          const AuroraBackground(),
          // Per-chat theme: a tint wash over the shared background.
          Container(color: theme.backgroundTint),
          SafeArea(
            child: Column(
              children: [
                if (_selected.isNotEmpty)
                  _selectionBar()
                else if (_searching)
                  _searchBar()
                else
                  _appBar(connected, theme, blocked),
                Expanded(
                  child: FutureBuilder<List<ChatMessage>>(
                    future:
                        repo.messagesFor(widget.peerUserId),
                    builder: (context, snapshot) {
                      final messages =
                          snapshot.data ?? const <ChatMessage>[];
                      _lastMessages = messages;
                      if (!_searching &&
                          !_jumpGuard &&
                          _selected.isEmpty) {
                        WidgetsBinding.instance
                            .addPostFrameCallback(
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
                                    gradient:
                                        CcColors.aquaGradient,
                                    boxShadow:
                                        CcColors.cyanGlow,
                                  ),
                                  child: Center(
                                    child: Text(
                                      widget.peerName.isEmpty
                                          ? '?'
                                          : widget.peerName[0]
                                              .toUpperCase(),
                                      style: GoogleFonts.nunito(
                                        fontSize: 30,
                                        fontWeight:
                                            FontWeight.w800,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  'Say hi to ${widget.peerName}',
                                  style: GoogleFonts.nunito(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    color:
                                        CcColors.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'Messages travel straight to their phone over Bluetooth. No internet involved.',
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
                                final bubble = MessageBubble(
                                  key: _keyFor(m.id),
                                  message: m,
                                  progress: repo.fileProgress[m.id],
                                  outgoingGradient:
                                      theme.bubbleGradient,
                                  outgoingBorderColor: theme.accent,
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
                if (_selected.isEmpty)
                  if (blocked)
                    _blockedBanner()
                  else
                    GlassInputBar(
                      controller: _controller,
                      onSend: _send,
                      isSending: _sending,
                      onAttachImage: () =>
                          _pickAndSendFile(FileType.image),
                      onAttachFile: () => _pickAndSendFile(FileType.any),
                      onVoiceMessage: (file) => _sendVoice(file),
                    ),
              ],
            ),
          ),
        ],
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

  /// App bar replacement while searching inside this chat.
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
                hintText: 'Search in this chat…',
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

  /// Slim banner under the app bar showing the pinned message;
  /// tapping it jumps to the message.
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

  /// Manual reconnect from the "Out of range" subtitle.
  Future<void> _reconnect() async {
    final ok = await context
        .read<BleChatService>()
        .reconnectTo(widget.peerUserId);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(ok
              ? 'Reconnected to ${widget.peerName}.'
              : 'Still out of range — move closer and try again.'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  /// Per-chat theme picker: swatches for the six themes. The choice
  /// is stored per peer and changes only this chat's background tint
  /// and own-bubble gradient.
  void _showThemePicker(ChatTheme current) {
    final store = context.read<ChatThemeStore>();
    showModalBottomSheet(
      context: context,
      backgroundColor: CcColors.deepSea,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Chat theme',
                style: GoogleFonts.nunito(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: CcColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Only this chat changes.',
                style: GoogleFonts.dmSans(
                  fontSize: 13,
                  color: CcColors.textMuted,
                ),
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 14,
                runSpacing: 14,
                children: chatThemes.map((t) {
                  final selected = t.id == current.id;
                  return GestureDetector(
                    onTap: () async {
                      await store.setTheme(widget.peerUserId, t.id);
                      if (sheetContext.mounted) {
                        Navigator.of(sheetContext).pop();
                      }
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: t.bubbleGradient,
                            border: Border.all(
                              color: selected
                                  ? Colors.white
                                  : Colors.white.withValues(alpha: 0.2),
                              width: selected ? 2.5 : 1,
                            ),
                          ),
                          child: selected
                              ? const Icon(Icons.check_rounded,
                                  color: Colors.white)
                              : null,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          t.name,
                          style: GoogleFonts.dmSans(
                            fontSize: 12,
                            color: selected
                                ? CcColors.textPrimary
                                : CcColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _appBar(bool connected, ChatTheme theme, bool blocked) {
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
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: CcColors.aquaGradient,
            ),
            child: Center(
              child: Text(
                widget.peerName.isEmpty
                    ? '?'
                    : widget.peerName[0].toUpperCase(),
                style: GoogleFonts.nunito(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: GestureDetector(
              onTap: _showPeerInfo,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.peerName,
                    style: GoogleFonts.nunito(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: CcColors.textPrimary,
                    ),
                  ),
                  GestureDetector(
                    onTap: connected ? null : _reconnect,
                    child: Text(
                      blocked
                          ? 'Blocked'
                          : connected
                              ? _distanceM != null
                                  ? 'Nearby · ${_distanceM!.toStringAsFixed(3)} m away'
                                  : 'Nearby · connected'
                              : 'Out of range · Tap to reconnect',
                      style: GoogleFonts.dmSans(
                        fontSize: 12,
                        color: blocked
                            ? CcColors.errorRed
                            : connected
                                ? CcColors.onlineGreen
                                : CcColors.textMuted,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (connected)
            Container(
              width: 10,
              height: 10,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: CcColors.onlineGreen,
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
          IconButton(
            onPressed: () => _showThemePicker(theme),
            icon: const Icon(Icons.palette_outlined,
                color: CcColors.textPrimary),
            tooltip: 'Chat theme',
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert_rounded,
                color: CcColors.textPrimary),
            color: CcColors.deepSea,
            tooltip: 'More',
            onSelected: (value) {
              if (value == 'block') _confirmBlockPeer();
              if (value == 'unblock') _unblockPeer();
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: blocked ? 'unblock' : 'block',
                child: Text(
                  blocked
                      ? 'Unblock ${widget.peerName}'
                      : 'Block ${widget.peerName}',
                  style: GoogleFonts.dmSans(
                    color: blocked
                        ? CcColors.textPrimary
                        : CcColors.errorRed,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Shown instead of the composer while the peer is blocked:
  /// no sending, and a one-tap way back.
  Widget _blockedBanner() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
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
          const Icon(Icons.block_rounded,
              color: CcColors.errorRed, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'You blocked ${widget.peerName}. Their messages '
              'won\'t reach you.',
              style: GoogleFonts.dmSans(
                fontSize: 13,
                color: CcColors.textSecondary,
              ),
            ),
          ),
          TextButton(
            onPressed: _unblockPeer,
            child: Text('Unblock',
                style: GoogleFonts.nunito(
                    fontWeight: FontWeight.w800,
                    color: CcColors.aquaCyan)),
          ),
        ],
      ),
    );
  }

  /// Peer info sheet (tap the chat header): who this is, whether
  /// they're in range, and the Block / Unblock action.
  void _showPeerInfo() {
    final repo = context.read<ChatRepository>();
    final ble = context.read<BleChatService>();
    final blocked = repo.isBlocked(widget.peerUserId);
    final connected = ble.linkForUser(widget.peerUserId) != null;
    showModalBottomSheet(
      context: context,
      backgroundColor: CcColors.deepSea,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 16),
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: CcColors.aquaGradient,
                ),
                child: Center(
                  child: Text(
                    widget.peerName.isEmpty
                        ? '?'
                        : widget.peerName[0].toUpperCase(),
                    style: GoogleFonts.nunito(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                widget.peerName,
                style: GoogleFonts.nunito(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: CcColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                blocked
                    ? 'Blocked · ID ${PeerGate.shortIdFor(widget.peerUserId)}'
                    : '${connected ? 'Nearby · connected' : 'Out of range'} · ID ${PeerGate.shortIdFor(widget.peerUserId)}',
                style: GoogleFonts.dmSans(
                  fontSize: 12,
                  color: CcColors.textMuted,
                ),
              ),
              const SizedBox(height: 16),
              GestureDetector(
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  if (blocked) {
                    _unblockPeer();
                  } else {
                    _confirmBlockPeer();
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: CcGlass.panel(radius: 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        blocked
                            ? Icons.lock_open_rounded
                            : Icons.block_rounded,
                        color: blocked
                            ? CcColors.aquaCyan
                            : CcColors.errorRed,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        blocked ? 'Unblock' : 'Block',
                        style: GoogleFonts.nunito(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: blocked
                              ? CcColors.textPrimary
                              : CcColors.errorRed,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Confirm-then-block from this chat. Silent for the peer;
  /// history stays; the composer is replaced by the blocked
  /// banner (see build).
  Future<void> _confirmBlockPeer() async {
    final repo = context.read<ChatRepository>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: CcColors.deepSea,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20)),
        title: Text('Block ${widget.peerName}?',
            style: GoogleFonts.nunito(
                fontWeight: FontWeight.w700,
                color: CcColors.textPrimary)),
        content: Text(
          'They won\'t be able to reach you: connection attempts '
          'and messages from them are dropped silently. Your chat '
          'history stays. You can unblock them any time under '
          'Profile → Blocked peers.',
          style: GoogleFonts.dmSans(color: CcColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text('Cancel',
                style: GoogleFonts.nunito(color: CcColors.textMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text('Block',
                style: GoogleFonts.nunito(
                    fontWeight: FontWeight.w800,
                    color: CcColors.errorRed)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await repo.blockPeer(widget.peerUserId, peerName: widget.peerName);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Blocked ${widget.peerName}'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _unblockPeer() async {
    final repo = context.read<ChatRepository>();
    await repo.unblockPeer(widget.peerUserId);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Unblocked ${widget.peerName}'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }
}
