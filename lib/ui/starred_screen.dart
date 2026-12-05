import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../core/constants.dart';
import '../core/format.dart';
import '../data/chat_repository.dart';
import '../data/models.dart';
import 'chat_screen.dart';
import 'group_chat_screen.dart';

/// Starred Messages: every message the user starred, across all
/// chats and groups, newest first. Tapping one opens its chat.
class StarredScreen extends StatelessWidget {
  const StarredScreen({super.key});

  String _label(ChatMessage m) {
    if (m.deleted) return 'This message was deleted';
    switch (m.kind) {
      case MessageKind.voice:
        return '🎤 Voice message';
      case MessageKind.file:
        return '📎 ${m.fileName ?? m.text}';
      case MessageKind.text:
        return m.text;
    }
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.watch<ChatRepository>();
    return Scaffold(
      backgroundColor: CcColors.abyss,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.arrow_back_rounded),
        ),
        title: Text(
          'Starred messages',
          style: GoogleFonts.nunito(
            fontWeight: FontWeight.w700,
            color: CcColors.textPrimary,
          ),
        ),
      ),
      body: FutureBuilder<List<ChatMessage>>(
        future: repo.starredMessages(),
        builder: (context, snapshot) {
          final starred = snapshot.data ?? const <ChatMessage>[];
          if (starred.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'No starred messages yet.\nLong-press a message and tap Star to keep it here.',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.dmSans(color: CcColors.textMuted),
                ),
              ),
            );
          }
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: starred.map((m) {
              final group = repo.groupById(m.conversationId);
              String chatName = group?.name ?? 'Chat';
              if (group == null) {
                for (final c in repo.conversations) {
                  if (c.peerUserId == m.conversationId) {
                    chatName = c.peerName;
                    break;
                  }
                }
              }
              final mine = m.direction == MessageDirection.outgoing;
              return GestureDetector(
                onTap: () {
                  if (group != null) {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => GroupChatScreen(group: group),
                      ),
                    );
                  } else {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => ChatScreen(
                          peerUserId: m.conversationId,
                          peerName: chatName,
                        ),
                      ),
                    );
                  }
                },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: CcGlass.panel(radius: 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.star_rounded,
                              size: 14, color: CcColors.aquaCore),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '$chatName · ${mine ? 'You' : 'Them'}',
                              style: GoogleFonts.nunito(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: CcColors.aquaCore,
                              ),
                            ),
                          ),
                          Text(
                            formatListTime(m.ts),
                            style: GoogleFonts.dmSans(
                              fontSize: 11,
                              color: CcColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _label(m),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: GoogleFonts.dmSans(
                          fontSize: 14,
                          color: CcColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          );
        },
      ),
    );
  }
}
