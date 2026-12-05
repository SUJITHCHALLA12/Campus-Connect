import 'dart:typed_data';

import 'package:campus_connect/ble/ble_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// Frame codec limits (v0.14 audit): the frame header carries the
/// chunk count in one byte, so a payload needing more than
/// [BleProtocol.maxChunks] frames cannot be sent. The codec used
/// to clamp the count and silently drop the tail — the receiver
/// reassembled a truncated payload, discarded it, and the sender
/// never learned the packet was lost. It now throws, and
/// BleChatService.sendTo turns that into an honest send failure.
void main() {
  group('FrameCodec frame cap', () {
    test('a payload at exactly the cap encodes and reassembles', () {
      const chunkSize = 16;
      final payload = Uint8List(BleProtocol.maxChunks * chunkSize);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = i % 251;
      }
      final frames = FrameCodec.encode(payload, chunkSize: chunkSize);
      expect(frames.length, BleProtocol.maxChunks);

      final reassembler = FrameReassembler();
      ReassembledPayload? result;
      for (final frame in frames) {
        result = reassembler.add(frame) ?? result;
      }
      expect(result, isNotNull);
      expect(result!.bytes, payload);
      expect(result.encrypted, isFalse);
    });

    test('a payload one byte over the cap throws instead of truncating',
        () {
      const chunkSize = 16;
      final payload =
          Uint8List(BleProtocol.maxChunks * chunkSize + 1);
      expect(
        () => FrameCodec.encode(payload, chunkSize: chunkSize),
        throwsArgumentError,
      );
    });

    test('an empty payload still encodes as one frame', () {
      final frames = FrameCodec.encode(Uint8List(0), chunkSize: 64);
      expect(frames.length, 1);
    });
  });
}
