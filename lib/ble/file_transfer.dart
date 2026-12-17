import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import '../core/payload_limits.dart';
import 'ble_protocol.dart';

/// File sharing over BLE.
///
/// Files move as a sequence of packets on the existing BLE link:
/// `fileStart` (name/size/mime) → `fileChunk` (base64, 8 KB raw each) →
/// `fileEnd`. The receiver assembles the bytes, saves them to the app's
/// documents directory, and the transport emits a synthetic `file`
/// packet so the chat stores one file message.
///
/// Limits: BLE throughput is low (each frame is a separate GATT write),
/// so files are capped at 1 MB. Anything bigger is refused with a
/// snackbar on the sender side before a single byte goes over the air.
abstract final class FileTransferConfig {
  /// Maximum file size accepted for transfer (1 MB). The value
  /// lives in [PayloadLimits] with every other transport cap.
  static const int maxFileSize = PayloadLimits.maxBleFileBytes;

  /// Raw bytes per `fileChunk` packet.
  /// Max raw bytes per fileChunk packet. 1 KB keeps the base64 JSON
  /// packet (~1.5 KB) under the framing cap of 255 frames even at the
  /// MTU-23 minimum (8 payload bytes/frame → 255 × 8 = 2040 bytes).
  /// Larger chunks would exceed the cap on low-MTU links and the
  /// codec now refuses them outright (the send fails honestly
  /// instead of truncating — see FrameCodec.encode).
  static const int chunkBytes = 1024;
}

/// Sends a packet over the BLE link. Implemented by the chat screen as
/// `(packet) => ble.sendTo(peerUserId, packet)`. Kept as a callback so
/// this file never imports the transport (no import cycle).
typedef PacketSender = Future<bool> Function(BlePacket packet);

abstract final class FileTransferService {
  FileTransferService._();

  /// Sends [bytes] as a chunked file transfer. Throws [StateError] if
  /// the link drops mid-transfer. Reports 0.0–1.0 progress per chunk.
  /// [groupId] set → the file belongs to that group chat; the
  /// receiver stores it in the group conversation, not the 1:1 chat.
  static Future<void> sendFile({
    required PacketSender send,
    required String from,
    required String name,
    required String transferId,
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    void Function(double progress)? onProgress,
    String? groupId,
  }) async {
    final startOk = await send(BlePacket.fileStart(
      transferId: transferId,
      from: from,
      name: name,
      fileName: fileName,
      fileSize: bytes.length,
      mimeType: mimeType,
      groupId: groupId,
    ));
    if (!startOk) throw StateError('No link to peer');

    final totalChunks =
        (bytes.length / FileTransferConfig.chunkBytes).ceil();
    for (var i = 0; i < totalChunks; i++) {
      final start = i * FileTransferConfig.chunkBytes;
      final end = min(start + FileTransferConfig.chunkBytes, bytes.length);
      final chunk = base64Encode(bytes.sublist(start, end));
      final ok = await send(BlePacket.fileChunk(
        transferId: transferId,
        from: from,
        name: name,
        seq: i,
        data: chunk,
        groupId: groupId,
      ));
      if (!ok) throw StateError('Link lost during transfer');
      onProgress?.call((i + 1) / totalChunks);
    }

    final endOk = await send(BlePacket.fileEnd(
      transferId: transferId,
      from: from,
      name: name,
      groupId: groupId,
    ));
    if (!endOk) throw StateError('Link lost finishing transfer');
  }
}

/// One in-progress incoming transfer, held by [FileReceiver].
class _IncomingFile {
  final String fileName;
  final int fileSize;
  final String mimeType;
  final String from;
  final String name;
  final int ts;
  final String? groupId;
  final Map<int, Uint8List> chunks = {};
  final DateTime startedAt = DateTime.now();

  _IncomingFile({
    required this.fileName,
    required this.fileSize,
    required this.mimeType,
    required this.from,
    required this.name,
    required this.ts,
    this.groupId,
  });
}

/// A fully assembled incoming file, ready to save.
class CompletedFile {
  final String fileName;
  final int fileSize;
  final String mimeType;
  final String from;
  final String name;
  final int ts;
  final Uint8List bytes;
  final String? groupId;

  CompletedFile({
    required this.fileName,
    required this.fileSize,
    required this.mimeType,
    required this.from,
    required this.name,
    required this.ts,
    required this.bytes,
    this.groupId,
  });
}

/// Collects `fileStart` / `fileChunk` / `fileEnd` packets and assembles
/// the file. One instance lives in [BleChatService]-adjacent transport
/// code; it holds no transport references itself.
class FileReceiver {
  final Map<String, _IncomingFile> _incoming = {};

  /// In-progress transfers held at once. Each can buffer up to
  /// [FileTransferConfig.maxFileSize], so an unbounded map is a
  /// memory-exhaustion hole for a peer that opens transfers and
  /// never finishes them (issue #9).
  static const int maxConcurrentTransfers = 8;

  /// Transfers with no completion after this long are dropped,
  /// freeing their buffered chunks (issue #5: a peer that walks
  /// out of range mid-transfer must not leak state forever).
  static const Duration staleAfter = Duration(minutes: 5);

  /// Number of in-progress transfers (tests / diagnostics).
  int get pendingTransfers => _incoming.length;

  void _pruneStale() {
    final cutoff = DateTime.now().subtract(staleAfter);
    _incoming.removeWhere((_, f) => f.startedAt.isBefore(cutoff));
  }

  /// Drops every partial transfer from [userId] — called when
  /// that peer's link disconnects, so a half-received file is
  /// cleaned up at once instead of lingering (issue #5). The
  /// sender keeps the failed message and can tap to retry.
  void dropTransfersFrom(String userId) {
    _incoming.removeWhere((_, f) => f.from == userId);
  }

  /// Drops all partial transfers (Bluetooth off / service stop).
  void clear() => _incoming.clear();

  void handleStart(BlePacket packet) {
    _pruneStale();
    if (packet.fileName == null || packet.fileSize == null) return;
    // Negative or oversized declarations are rejected before a
    // single chunk is buffered (issue #9).
    if (!PayloadLimits.isFileWithinLimit(packet.fileSize!,
        fastPath: false)) {
      return;
    }
    // A second start for an id already in flight does not reset
    // the buffered chunks — that would let a peer restart a
    // transfer forever and pin the memory.
    if (_incoming.containsKey(packet.id)) return;
    if (_incoming.length >= maxConcurrentTransfers) return;
    _incoming[packet.id] = _IncomingFile(
      fileName: packet.fileName!,
      fileSize: packet.fileSize!,
      mimeType: packet.mimeType ?? 'application/octet-stream',
      from: packet.from,
      name: packet.name,
      ts: packet.ts,
      groupId: packet.groupId,
    );
  }

  void handleChunk(BlePacket packet) {
    final file = _incoming[packet.id];
    if (file == null || packet.seq == null || packet.data == null) return;
    // Sequence must address a chunk of THIS file, and the chunk
    // itself must fit the per-chunk cap — otherwise a peer could
    // buffer far more than the declared file size by sending
    // out-of-range or oversized chunks (issue #9).
    final totalChunks =
        (file.fileSize / FileTransferConfig.chunkBytes).ceil();
    if (packet.seq! < 0 || packet.seq! >= totalChunks) return;
    try {
      final bytes = base64Decode(packet.data!);
      if (bytes.length > FileTransferConfig.chunkBytes) return;
      file.chunks[packet.seq!] = bytes;
    } catch (_) {
      // Corrupt chunk: drop it; the transfer fails completeness at end.
    }
  }

  /// Returns the assembled file once every chunk has arrived, else null.
  CompletedFile? handleEnd(BlePacket packet) {
    final file = _incoming.remove(packet.id);
    if (file == null) return null;
    final totalChunks =
        (file.fileSize / FileTransferConfig.chunkBytes).ceil();
    if (file.chunks.length != totalChunks) return null;
    final out = <int>[];
    for (var i = 0; i < totalChunks; i++) {
      final chunk = file.chunks[i];
      if (chunk == null) return null;
      out.addAll(chunk);
    }
    final bytes = Uint8List.fromList(out);
    if (bytes.length != file.fileSize) return null;
    return CompletedFile(
      fileName: file.fileName,
      fileSize: file.fileSize,
      mimeType: file.mimeType,
      from: file.from,
      name: file.name,
      ts: file.ts,
      bytes: bytes,
      groupId: file.groupId,
    );
  }
}

/// Persists received files and opens them with the platform viewer.
abstract final class FileStorage {
  FileStorage._();

  /// Saves [bytes] under the app documents `received/` folder, making
  /// the filename unique if one already exists. Returns the full path.
  static Future<String> saveIncoming({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final target = File(await uniqueReceivedPath(fileName));
    await target.writeAsBytes(bytes);
    return target.path;
  }

  /// Returns a non-colliding path under the app documents `received/`
  /// folder for [fileName] (creates the folder if needed). Used by
  /// the fast-transfer paths, which already have the file on disk
  /// and must not load it into memory just to save it.
  static Future<String> uniqueReceivedPath(String fileName) async {
    final dir = await getApplicationDocumentsDirectory();
    final received = Directory('${dir.path}/received');
    if (!await received.exists()) {
      await received.create(recursive: true);
    }
    final safe = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    var target = File('${received.path}/$safe');
    var n = 1;
    while (await target.exists()) {
      final dot = safe.lastIndexOf('.');
      final stem = dot > 0 ? safe.substring(0, dot) : safe;
      final ext = dot > 0 ? safe.substring(dot) : '';
      target = File('${received.path}/${stem}_$n$ext');
      n++;
    }
    return target.path;
  }

  /// Moves the file at [sourcePath] into `received/` under a unique
  /// name (falls back to copy + delete across volumes). Returns the
  /// destination path. Used by the fast-transfer receivers, which
  /// get a file on disk from Nearby / Wi-Fi Direct.
  static Future<String> saveIncomingPath({
    required String sourcePath,
    required String fileName,
  }) async {
    final dest = await uniqueReceivedPath(fileName);
    final src = File(sourcePath);
    try {
      return (await src.rename(dest)).path;
    } catch (_) {
      await src.copy(dest);
      try {
        await src.delete();
      } catch (_) {}
      return dest;
    }
  }

  /// Opens [path] with the platform's default app for its type.
  static Future<void> open(String path) async {
    await OpenFilex.open(path);
  }
}

/// Human-readable file size: `842 B`, `312.5 KB`, `1.0 MB`.
String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// Best-effort MIME type from a file extension.
String mimeForFileName(String name) {
  final ext = name.split('.').last.toLowerCase();
  switch (ext) {
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'png':
      return 'image/png';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'mp4':
      return 'video/mp4';
    case 'pdf':
      return 'application/pdf';
    case 'txt':
      return 'text/plain';
    case 'zip':
      return 'application/zip';
    default:
      return 'application/octet-stream';
  }
}
