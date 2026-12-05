import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_connect/ble/ble_protocol.dart';
import 'package:campus_connect/ble/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory [SecureKeyValueStore] so the identity key store runs on
/// the test host without platform channels.
class _MemoryStore implements SecureKeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }
}

void main() {
  group('M2 conversation keys', () {
    test('both sides derive the identical conversation key', () async {
      final alice = IdentityCrypto(store: _MemoryStore());
      final bob = IdentityCrypto(store: _MemoryStore());
      await alice.loadOrCreate();
      await bob.loadOrCreate();

      final aliceKey = await alice.conversationKey(
        myUserId: 'alice-id',
        peerUserId: 'bob-id',
        peerPublicKeyBase64: bob.publicKeyBase64,
      );
      final bobKey = await bob.conversationKey(
        myUserId: 'bob-id',
        peerUserId: 'alice-id',
        peerPublicKeyBase64: alice.publicKeyBase64,
      );
      expect(aliceKey, isNotNull);
      expect(bobKey, isNotNull);

      final payload = Uint8List.fromList(utf8.encode('{"t":"msg"}'));
      final sealed = await IdentityCrypto.encryptPayload(aliceKey!, payload);
      final opened = await IdentityCrypto.decryptPayload(bobKey!, sealed);
      expect(opened, payload);
    });

    test('identity key pair survives a reload from storage', () async {
      final storage = _MemoryStore();
      final first = IdentityCrypto(store: storage);
      await first.loadOrCreate();
      final second = IdentityCrypto(store: storage);
      await second.loadOrCreate();
      expect(second.publicKeyBase64, first.publicKeyBase64);
    });

    test('tampered payload fails authentication', () async {
      final alice = IdentityCrypto(store: _MemoryStore());
      final bob = IdentityCrypto(store: _MemoryStore());
      await alice.loadOrCreate();
      await bob.loadOrCreate();
      final key = await alice.conversationKey(
        myUserId: 'a',
        peerUserId: 'b',
        peerPublicKeyBase64: bob.publicKeyBase64,
      );
      final sealed =
          await IdentityCrypto.encryptPayload(key!, Uint8List.fromList([1, 2, 3]));
      sealed[sealed.length - 1] ^= 0xFF; // flip a tag bit
      expect(await IdentityCrypto.decryptPayload(key, sealed), isNull);
    });

    test('a third party cannot open a sealed payload', () async {
      final alice = IdentityCrypto(store: _MemoryStore());
      final bob = IdentityCrypto(store: _MemoryStore());
      final eve = IdentityCrypto(store: _MemoryStore());
      await alice.loadOrCreate();
      await bob.loadOrCreate();
      await eve.loadOrCreate();
      final aliceKey = await alice.conversationKey(
        myUserId: 'a',
        peerUserId: 'b',
        peerPublicKeyBase64: bob.publicKeyBase64,
      );
      final eveKey = await eve.conversationKey(
        myUserId: 'e',
        peerUserId: 'b',
        peerPublicKeyBase64: bob.publicKeyBase64,
      );
      final sealed = await IdentityCrypto.encryptPayload(
          aliceKey!, Uint8List.fromList(utf8.encode('secret')));
      expect(await IdentityCrypto.decryptPayload(eveKey!, sealed), isNull);
    });
  });

  group('M2 file cipher', () {
    test('round-trips a multi-chunk file and rejects tampering', () async {
      final alice = IdentityCrypto(store: _MemoryStore());
      final bob = IdentityCrypto(store: _MemoryStore());
      await alice.loadOrCreate();
      await bob.loadOrCreate();
      final key = await alice.conversationKey(
        myUserId: 'a',
        peerUserId: 'b',
        peerPublicKeyBase64: bob.publicKeyBase64,
      );

      final dir = await Directory.systemTemp.createTemp('cc_m2_test');
      try {
        // > 2 chunks (chunk = 1 MiB) to exercise the chunk nonces.
        final data = Uint8List(2 * 1024 * 1024 + 12345);
        for (var i = 0; i < data.length; i++) {
          data[i] = (i * 31) & 0xFF;
        }
        final plain = File('${dir.path}/plain.bin');
        await plain.writeAsBytes(data);
        final sealed = File('${dir.path}/sealed.bin');
        await FileCipher.encryptFile(key: key!, source: plain, dest: sealed);

        final opened = File('${dir.path}/opened.bin');
        expect(
          await FileCipher.decryptFile(key: key, source: sealed, dest: opened),
          isTrue,
        );
        expect(await opened.readAsBytes(), data);

        // Flip one byte in the middle: decryption must fail.
        final bytes = await sealed.readAsBytes();
        bytes[bytes.length ~/ 2] ^= 0xFF;
        final tampered = File('${dir.path}/tampered.bin');
        await tampered.writeAsBytes(bytes);
        expect(
          await FileCipher.decryptFile(
              key: key, source: tampered, dest: File('${dir.path}/x.bin')),
          isFalse,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('frame protocol v2', () {
    test('v2 frames reassemble and report the encrypted version', () {
      final payload = Uint8List.fromList(List.generate(500, (i) => i & 0xFF));
      final frames = FrameCodec.encode(payload,
          chunkSize: 64, version: BleProtocol.frameVersionEncrypted);
      expect(frames.first[1], BleProtocol.frameVersionEncrypted);
      final reassembler = FrameReassembler();
      ReassembledPayload? result;
      for (final frame in frames) {
        result = reassembler.add(frame) ?? result;
      }
      expect(result, isNotNull);
      expect(result!.encrypted, isTrue);
      expect(result.bytes, payload);
    });

    test('unknown frame versions are dropped', () {
      final frames = FrameCodec.encode(Uint8List.fromList([1, 2, 3]),
          chunkSize: 64, version: 0x7F);
      final reassembler = FrameReassembler();
      for (final frame in frames) {
        expect(reassembler.add(frame), isNull);
      }
    });

    test('HELLO carries the public key through JSON', () {
      final packet = BlePacket.hello(
        from: 'user-1',
        name: 'Alice',
        shortId: 'abcdef01',
        pubKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      );
      final decoded = BlePacket.decode(packet.encode());
      expect(decoded.pubKey, packet.pubKey);
      expect(decoded.shortId, 'abcdef01');
    });
  });
}
