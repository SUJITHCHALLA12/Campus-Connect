import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../core/constants.dart';
import '../data/chat_repository.dart';

/// Blocked peers (v0.15): everyone the user has blocked, with an
/// Unblock action per peer. A blocked peer's connection attempts
/// and messages are dropped silently; their chat history is kept
/// and stays readable from the chat list. Unblocking restores
/// normal behaviour — the next link goes straight through when a
/// conversation exists, and asks like any stranger when it
/// doesn't.
class BlockedPeersScreen extends StatelessWidget {
  const BlockedPeersScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final repo = context.watch<ChatRepository>();
    final blocked = repo.blockedPeers;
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
          'Blocked peers',
          style: GoogleFonts.nunito(
            fontWeight: FontWeight.w700,
            color: CcColors.textPrimary,
          ),
        ),
      ),
      body: blocked.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'No blocked peers.\n\nWhen you block someone, their '
                  'connection attempts and messages stop reaching '
                  'you — silently. Your chat history with them '
                  'stays right where it was.',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.dmSans(color: CcColors.textMuted),
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: blocked.map((peer) {
                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: CcGlass.panel(radius: 20),
                  child: Row(
                    children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: CcColors.deepSea,
                        ),
                        child: Center(
                          child: Text(
                            peer.peerName.isEmpty
                                ? '?'
                                : peer.peerName[0].toUpperCase(),
                            style: GoogleFonts.nunito(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              color: CcColors.textMuted,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          peer.peerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.nunito(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: CcColors.textPrimary,
                          ),
                        ),
                      ),
                      GestureDetector(
                        onTap: () async {
                          await repo.unblockPeer(peer.userId);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                    'Unblocked ${peer.peerName}'),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: CcColors.aquaCore
                                .withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: CcColors.aquaCyan, width: 1),
                          ),
                          child: Text(
                            'Unblock',
                            style: GoogleFonts.nunito(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: CcColors.aquaCyan,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }).toList(),
            ),
    );
  }
}
