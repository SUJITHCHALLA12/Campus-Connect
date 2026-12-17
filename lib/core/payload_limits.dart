import 'dart:convert';

/// Payload size limits (issue #9).
///
/// Before this, file sizes were capped per transport but text
/// messages had no limit at all: a very long message was stored,
/// handed to the BLE framing layer, and simply failed to send
/// (the frame header caps a packet at 255 frames, so on a
/// minimum-MTU link anything past ~4 KB of JSON cannot travel).
/// The user saw a generic "not in range" failure and the outbox
/// kept retrying a message that could never be delivered.
///
/// The limits here are the single source of truth for every
/// transport. Senders validate before storing/sending and show
/// the returned message; receivers validate again before
/// processing, so a buggy or hostile peer cannot exhaust memory
/// with an oversized packet.
abstract final class PayloadLimits {
  /// Maximum UTF-8 size of one text message (also applies to
  /// group messages and edits). 3 KiB of text plus packet
  /// overhead (ids, reply quote, JSON keys, AES-GCM tag) stays
  /// inside the 255-frame protocol cap even at the smallest
  /// chunk size the transport negotiates (16 bytes/frame →
  /// 4,080 bytes), so a message that passes this check can be
  /// framed on any link.
  static const int maxTextBytes = 3 * 1024;

  /// Maximum file size over the BLE fallback path (1 MiB).
  /// BLE throughput is one GATT write per frame, so anything
  /// bigger belongs on a fast path.
  static const int maxBleFileBytes = 1024 * 1024;

  /// Maximum file size over the fast paths (Nearby Connections
  /// / Wi-Fi Direct), 100 MiB.
  static const int maxFastFileBytes = 100 * 1024 * 1024;

  /// Maximum size of one reassembled BLE packet payload:
  /// 255 frames × 512 bytes, the most the framing layer can
  /// ever legitimately produce. Anything larger is corrupt or
  /// hostile and is dropped before JSON decoding.
  static const int maxPacketBytes = 255 * 512;

  /// Maximum display-name length accepted from a peer. Names
  /// ride in every packet; an unbounded one bloats storage
  /// and breaks layouts.
  static const int maxNameChars = 128;

  /// Maximum group roster size accepted in one packet.
  static const int maxGroupMembers = 256;

  /// UTF-8 byte length of [text] — the unit the wire cares
  /// about. (Character count undercounts emoji and most
  /// non-Latin scripts by 2–4×.)
  static int textBytes(String text) => utf8.encode(text).length;

  static bool isTextWithinLimit(String text) => textBytes(text) <= maxTextBytes;

  /// Returns a user-visible explanation when [text] is too
  /// long to send, or null when it fits. The composer shows
  /// this and keeps the draft, so nothing is silently lost.
  static String? textTooLongMessage(String text) {
    if (isTextWithinLimit(text)) return null;
    return 'Message too long — the limit is about '
        '${maxTextBytes ~/ 1024} KB of text '
        '(roughly 3,000 characters). '
        'Split it into smaller messages.';
  }

  /// True when a file of [fileSize] bytes may travel on the
  /// chosen path. Negative sizes are never valid.
  static bool isFileWithinLimit(int fileSize, {required bool fastPath}) {
    if (fileSize < 0) return false;
    return fileSize <= (fastPath ? maxFastFileBytes : maxBleFileBytes);
  }

  /// User-visible explanation for an oversized file, or null
  /// when it fits.
  static String? fileTooLargeMessage(int fileSize, {required bool fastPath}) {
    if (isFileWithinLimit(fileSize, fastPath: fastPath)) return null;
    return fastPath
        ? 'File too big — 100 MB max.'
        : 'File too big for Bluetooth — 1 MB max on this path.';
  }
}
