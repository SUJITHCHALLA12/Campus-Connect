import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../core/constants.dart';
import '../core/format.dart';
import '../data/chat_repository.dart';
import 'chat_screen.dart';
import 'group_chat_screen.dart';

/// Archived chats: conversations and groups the user archived from
/// the chat list. Opening one keeps it archived (WhatsApp-style);
/// the button on each row unarchives it.
class ArchivedScreen extends StatelessWidget {
  const ArchivedScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final repo = context.watch<ChatRepository>();
    final convos = repo.conversations.where((c) => c.archived).toList();
    final groups = repo.groups.where((g) => g.archived).toList();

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
          'Archived',
          style: GoogleFonts.nunito(
            fontWeight: FontWeight.w700,
            color: CcColors.textPrimary,
          ),
        ),
      ),
      body: convos.isEmpty && groups.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'No archived chats.\nSwipe a chat in the list, or long-press it, to archive it.',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.dmSans(color: CcColors.textMuted),
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                ...convos.map((c) => _row(
                      context,
                      title: c.peerName,
                      subtitle: c.lastMessage,
                      ts: c.lastTs,
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => ChatScreen(
                            peerUserId: c.peerUserId,
                            peerName: c.peerName,
                          ),
                        ),
                      ),
                      onUnarchive: () => repo.setConversationState(
                        c.peerUserId,
                        archived: false,
                      ),
                    )),
                ...groups.map((g) => _row(
                      context,
                      title: g.name,
                      subtitle: g.lastMessage,
                      ts: g.lastTs,
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => GroupChatScreen(group: g),
                        ),
                      ),
                      onUnarchive: () =>
                          repo.setGroupState(g.id, archived: false),
                    )),
              ],
            ),
    );
  }

  Widget _row(
    BuildContext context, {
    required String title,
    required String? subtitle,
    required int ts,
    required VoidCallback onTap,
    required VoidCallback onUnarchive,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(12),
        decoration: CcGlass.panel(radius: 18),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: CcColors.aquaGradient,
              ),
              child: Center(
                child: Text(
                  title.isEmpty ? '?' : title[0].toUpperCase(),
                  style: GoogleFonts.nunito(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: GoogleFonts.nunito(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: CcColors.textPrimary,
                    ),
                  ),
                  Text(
                    subtitle ?? '',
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
            Text(
              formatListTime(ts),
              style: GoogleFonts.dmSans(
                fontSize: 11,
                color: CcColors.textMuted,
              ),
            ),
            IconButton(
              onPressed: onUnarchive,
              icon: const Icon(Icons.unarchive_outlined,
                  color: CcColors.aquaCyan),
              tooltip: 'Unarchive',
            ),
          ],
        ),
      ),
    );
  }
}
