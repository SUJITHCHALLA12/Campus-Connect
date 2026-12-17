import 'dart:convert';
import 'dart:typed_data';

import 'package:campus_connect/ble/ble_protocol.dart';
import 'package:campus_connect/ble/file_transfer.dart';
import 'package:campus_connect/core/payload_limits.dart';
import 'package:flutter_test/flutter_test.dart';

/// Issue #9: payload size validation at the boundaries.
void main() {
  group('PayloadLimits text', () {
    test('text exactly at the limit fits', () {
      final text = 'a' * PayloadLimits.maxTextBytes;
      expect(PayloadLimits.isTextWithinLimit(text), isTrue);
      expect(PayloadLimits.textTooLongMessage(text), isNull);
    });

    test('one byte over the limit is rejected with a message', () {
      final text = 'a' * (PayloadLimits.maxTextBytes + 1);
      expect(PayloadLimits.isTextWithinLimit(text), isFalse);
      expect(
          PayloadLimits.textTooLongMessage(text), contains('Message too long'));
    });

    test('limit counts UTF-8 bytes, not characters', () {
      // 'é' is 2 bytes in UTF-8: half the character count of
      // the byte limit fits, one more character does not.
      final fits = 'é' * (PayloadLimits.maxTextBytes ~/ 2);
      expect(PayloadLimits.isTextWithinLimit(fits), isTrue);
      expect(PayloadLimits.isTextWithinLimit('$fitsé'), isFalse);
    });

    test('empty text fits', () {
      expect(PayloadLimits.isTextWithinLimit(''), isTrue);
    });
  });

  group('PayloadLimits files', () {
    test('BLE cap boundary', () {
      expect(
          PayloadLimits.isFileWithinLimit(PayloadLimits.maxBleFileBytes,
              fastPath: false),
          isTrue);
      expect(
          PayloadLimits.isFileWithinLimit(PayloadLimits.maxBleFileBytes + 1,
              fastPath: false),
          isFalse);
    });

    test('fast-path cap boundary', () {
      expect(
          PayloadLimits.isFileWithinLimit(PayloadLimits.maxFastFileBytes,
              fastPath: true),
          isTrue);
      expect(
          PayloadLimits.isFileWithinLimit(PayloadLimits.maxFastFileBytes + 1,
              fastPath: true),
          isFalse);
      // A file too big for BLE still fits the fast path.
      expect(
          PayloadLimits.isFileWithinLimit(PayloadLimits.maxBleFileBytes + 1,
              fastPath: true),
          isTrue);
    });

    test('negative sizes are never valid', () {
      expect(PayloadLimits.isFileWithinLimit(-1, fastPath: false), isFalse);
      expect(PayloadLimits.isFileWithinLimit(-1, fastPath: true), isFalse);
    });
  });

  group('BlePacket.withinPayloadLimits', () {
    BlePacket msg(String text) => BlePacket.msg(
          from: 'peer-1',
          name: 'Peer',
          text: text,
        );

    test('normal message passes', () {
      expect(msg('hello').withinPayloadLimits, isTrue);
    });

    test('oversized incoming text is rejected', () {
      expect(msg('a' * (PayloadLimits.maxTextBytes + 1)).withinPayloadLimits,
          isFalse);
    });

    test('oversized display name is rejected', () {
      final packet = BlePacket.msg(
        from: 'peer-1',
        name: 'n' * (PayloadLimits.maxNameChars + 1),
        text: 'hi',
      );
      expect(packet.withinPayloadLimits, isFalse);
    });

    test('declared file size over the BLE cap is rejected', () {
      final packet = BlePacket.fileStart(
        transferId: 't1',
        from: 'peer-1',
        name: 'Peer',
        fileName: 'big.bin',
        fileSize: PayloadLimits.maxBleFileBytes + 1,
        mimeType: 'application/octet-stream',
      );
      expect(packet.withinPayloadLimits, isFalse);
    });

    test('negative declared file size is rejected', () {
      final packet = BlePacket.fileStart(
        transferId: 't1',
        from: 'peer-1',
        name: 'Peer',
        fileName: 'x.bin',
        fileSize: -5,
        mimeType: 'application/octet-stream',
      );
      expect(packet.withinPayloadLimits, isFalse);
    });
  });

  group('FrameReassembler caps', () {
    Uint8List frame(int total, int index, int payloadBytes) {
      final f = Uint8List(BleProtocol.frameHeaderLength + payloadBytes);
      f[0] = BleProtocol.frameMagic;
      f[1] = BleProtocol.frameVersion;
      f[10] = total;
      f[11] = index;
      return f;
    }

    test('oversized frame is dropped', () {
      final r = FrameReassembler();
      expect(r.add(frame(1, 0, 513)), isNull);
    });

    test('pending assemblies are capped', () {
      final r = FrameReassembler();
      // Each frame has a distinct message id (bytes 2..9).
      for (var i = 0; i < FrameReassembler.maxPendingAssemblies; i++) {
        final f = frame(2, 0, 4);
        f[2] = i;
        expect(r.add(f), isNull);
      }
      // One more distinct partial is refused, not buffered.
      final extra = frame(2, 0, 4);
      extra[2] = 200;
      extra[3] = 1;
      expect(r.add(extra), isNull);
      // Completing an existing assembly still works.
      final complete = frame(2, 1, 4);
      complete[2] = 0;
      expect(r.add(complete), isNotNull);
    });
  });

  group('FileReceiver validation', () {
    BlePacket start(String id, int size, {String from = 'peer-1'}) =>
        BlePacket.fileStart(
          transferId: id,
          from: from,
          name: 'Peer',
          fileName: 'f.bin',
          fileSize: size,
          mimeType: 'application/octet-stream',
        );

    test('oversized and negative declarations are refused', () {
      final r = FileReceiver();
      r.handleStart(start('a', PayloadLimits.maxBleFileBytes + 1));
      r.handleStart(start('b', -1));
      expect(r.pendingTransfers, 0);
    });

    test('out-of-range and oversized chunks are not buffered', () {
      final r = FileReceiver();
      r.handleStart(start('a', 10)); // one chunk expected
      r.handleChunk(BlePacket.fileChunk(
        transferId: 'a',
        from: 'peer-1',
        name: 'Peer',
        seq: 5, // out of range
        data: base64Encode([1, 2, 3]),
      ));
      r.handleChunk(BlePacket.fileChunk(
        transferId: 'a',
        from: 'peer-1',
        name: 'Peer',
        seq: 0,
        data: base64Encode(List.filled(FileTransferConfig.chunkBytes + 1, 7)),
      ));
      final end = BlePacket.fileEnd(
        transferId: 'a',
        from: 'peer-1',
        name: 'Peer',
      );
      expect(r.handleEnd(end), isNull); // nothing valid buffered
    });

    test('duplicate start does not reset a transfer', () {
      final r = FileReceiver();
      r.handleStart(start('a', 3));
      r.handleChunk(BlePacket.fileChunk(
        transferId: 'a',
        from: 'peer-1',
        name: 'Peer',
        seq: 0,
        data: base64Encode([1, 2, 3]),
      ));
      r.handleStart(start('a', 3)); // duplicate: ignored
      final done = r.handleEnd(BlePacket.fileEnd(
        transferId: 'a',
        from: 'peer-1',
        name: 'Peer',
      ));
      expect(done, isNotNull);
      expect(done!.bytes, [1, 2, 3]);
    });

    test('disconnect cleanup drops partial transfers', () {
      final r = FileReceiver();
      r.handleStart(start('a', 100));
      r.handleStart(start('b', 100, from: 'peer-2'));
      expect(r.pendingTransfers, 2);
      r.dropTransfersFrom('peer-1');
      expect(r.pendingTransfers, 1);
      r.clear();
      expect(r.pendingTransfers, 0);
    });

    test('concurrent transfers are capped', () {
      final r = FileReceiver();
      for (var i = 0; i < FileReceiver.maxConcurrentTransfers + 3; i++) {
        r.handleStart(start('t$i', 100));
      }
      expect(r.pendingTransfers, FileReceiver.maxConcurrentTransfers);
    });
  });
}
