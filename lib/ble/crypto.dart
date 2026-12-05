import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// End-to-end encryption for Campus Connect (M2 — privacy hardening).
///
/// Key model:
///   * Every install owns a long-term **X25519 identity key pair**.
///     The private key (its 32-byte seed) is stored ONLY in the
///     platform keystore, via flutter_secure_storage (on Android:
///     Android Keystore-wrapped encrypted storage). It never leaves
///     the device and is never written to SharedPreferences or the
///     chat database.
///   * The identity **public key** rides in the BLE HELLO packet
///     (field `pub`). When both sides of a link have exchanged public
///     keys, each derives the same per-conversation key:
///     X25519 ECDH → HKDF-SHA256 (salt = the two user ids, sorted, so
///     both sides derive identically) → one AES-256-GCM key per pair
///     of users — i.e. per conversation. Group chats fan out over 1:1
///     links, so every member gets a copy sealed with their own
///     pairwise key.
///   * Peer public keys are remembered (also in keystore storage —
///     they are not secret, but it keeps one storage surface) so the
///     fast file paths can encrypt to a peer whose BLE link is not
///     up at that moment.
///
/// Known limitation: identity keys are static, so there is no
/// forward secrecy — a compromised identity key would expose past
/// conversations with every peer. An ephemeral-key ratchet is the
/// recorded future step (see docs/ARCHITECTURE.md, M2 notes).
abstract final class CryptoConfig {
  /// flutter_secure_storage key holding the base64 X25519 seed.
  static const String identitySeedStorageKey = 'cc_x25519_identity_seed_v1';

  /// Storage key prefix for remembered peer public keys.
  static const String peerPublicKeyPrefix = 'cc_peer_pub_';

  static const int aesKeyLength = 32; // AES-256
  static const int gcmNonceLength = 12;
  static const int gcmTagLength = 16;

  /// File encryption (fast paths) chunk size: 1 MiB plaintext per
  /// AES-GCM box, so a 100 MB file never sits in memory at once.
  static const int fileChunkSize = 1024 * 1024;

  /// Magic header of an encrypted file: 'CCENC1'.
  static const String fileMagic = 'CCENC1';

  /// HKDF info string — domain-separates these keys from any other
  /// use of the same shared secret.
  static const String hkdfInfo = 'campus-connect/conversation-key/v2';
}

/// The minimal key-value surface [IdentityCrypto] needs from secure
/// storage — an interface so tests can substitute an in-memory store.
abstract interface class SecureKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// Production store: flutter_secure_storage — on Android the values
/// sit in storage wrapped by a key in the Android Keystore.
class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  const FlutterSecureKeyValueStore();

  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

/// The local identity key pair + per-conversation key derivation and
/// the AES-GCM payload operations used by the BLE transport.
class IdentityCrypto {
  IdentityCrypto({SecureKeyValueStore? store})
      : _store = store ?? const FlutterSecureKeyValueStore();

  final SecureKeyValueStore _store;
  final X25519 _x25519 = X25519();
  final Hkdf _hkdf =
      Hkdf(hmac: Hmac.sha256(), outputLength: CryptoConfig.aesKeyLength);

  static final AesGcm _aesGcm = AesGcm.with256bits();

  SimpleKeyPair? _identityKeyPair;
  String? _publicKeyBase64;

  /// Derived conversation keys, cached per peer user id.
  final Map<String, SecretKey> _conversationKeys = {};

  bool get isReady => _identityKeyPair != null;

  /// Base64 of the 32-byte X25519 identity public key. Only valid
  /// after [loadOrCreate].
  String get publicKeyBase64 => _publicKeyBase64!;

  /// Loads the identity key pair from the platform keystore, or
  /// creates and stores one on first run. Idempotent.
  Future<void> loadOrCreate() async {
    if (_identityKeyPair != null) return;
    SimpleKeyPair? keyPair;
    final stored = await _store.read(CryptoConfig.identitySeedStorageKey);
    if (stored != null) {
      try {
        keyPair = await _x25519.newKeyPairFromSeed(base64Decode(stored));
      } catch (_) {
        keyPair = null; // corrupt entry → fall through and regenerate
      }
    }
    keyPair ??= await _generateAndStore();
    _identityKeyPair = keyPair;
    final publicKey = await keyPair.extractPublicKey();
    _publicKeyBase64 = base64Encode(publicKey.bytes);
  }

  Future<SimpleKeyPair> _generateAndStore() async {
    final keyPair = await _x25519.newKeyPair();
    final seed = await keyPair.extractPrivateKeyBytes();
    await _store.write(
      CryptoConfig.identitySeedStorageKey,
      base64Encode(seed),
    );
    return keyPair;
  }

  /// Derives (and caches) the per-conversation AES-256 key shared
  /// with the peer whose X25519 public key is [peerPublicKeyBase64].
  /// Returns null when either side has no usable key — the caller
  /// then keeps the link on plaintext v1 (pre-M2 peer).
  Future<SecretKey?> conversationKey({
    required String myUserId,
    required String peerUserId,
    required String peerPublicKeyBase64,
  }) async {
    final cached = _conversationKeys[peerUserId];
    if (cached != null) return cached;
    final mine = _identityKeyPair;
    if (mine == null) return null;
    List<int> peerBytes;
    try {
      peerBytes = base64Decode(peerPublicKeyBase64);
    } catch (_) {
      return null;
    }
    if (peerBytes.length != 32) return null;
    try {
      final shared = await _x25519.sharedSecretKey(
        keyPair: mine,
        remotePublicKey:
            SimplePublicKey(peerBytes, type: KeyPairType.x25519),
      );
      // Both sides must derive the identical key: sort the two user
      // ids so the HKDF salt does not depend on who initiated.
      final ids = [myUserId, peerUserId]..sort();
      final key = await _hkdf.deriveKey(
        secretKey: shared,
        nonce: utf8.encode(ids.join('|')),
        info: utf8.encode(CryptoConfig.hkdfInfo),
      );
      _conversationKeys[peerUserId] = key;
      return key;
    } catch (_) {
      // Includes the all-zero shared secret case (low-order peer key).
      return null;
    }
  }

  /// Remembers a peer's public key (learned from their HELLO) so the
  /// fast file paths can encrypt to them later.
  Future<void> storePeerPublicKey(String peerUserId, String publicKeyBase64) {
    return _store.write(
      '${CryptoConfig.peerPublicKeyPrefix}$peerUserId',
      publicKeyBase64,
    );
  }

  /// The conversation key for [peerUserId] using their remembered
  /// public key, or null when we have never completed a HELLO
  /// exchange with them (or our own key is unavailable).
  Future<SecretKey?> conversationKeyForPeer({
    required String myUserId,
    required String peerUserId,
  }) async {
    final cached = _conversationKeys[peerUserId];
    if (cached != null) return cached;
    if (!isReady) return null;
    final stored = await _store.read(
      '${CryptoConfig.peerPublicKeyPrefix}$peerUserId',
    );
    if (stored == null) return null;
    return conversationKey(
      myUserId: myUserId,
      peerUserId: peerUserId,
      peerPublicKeyBase64: stored,
    );
  }

  /// Encrypts one packet payload. Wire form:
  /// `nonce(12) ‖ ciphertext ‖ GCM tag(16)`.
  static Future<Uint8List> encryptPayload(
      SecretKey key, Uint8List plaintext) async {
    final box = await _aesGcm.encrypt(plaintext, secretKey: key);
    final out = Uint8List(CryptoConfig.gcmNonceLength +
        box.cipherText.length +
        CryptoConfig.gcmTagLength);
    out.setRange(0, CryptoConfig.gcmNonceLength, box.nonce);
    out.setRange(CryptoConfig.gcmNonceLength,
        CryptoConfig.gcmNonceLength + box.cipherText.length, box.cipherText);
    out.setRange(CryptoConfig.gcmNonceLength + box.cipherText.length,
        out.length, box.mac.bytes);
    return out;
  }

  /// Reverses [encryptPayload]. Returns null on any failure —
  /// truncated input, wrong key, tampered bytes (GCM tag mismatch).
  /// Callers drop the packet silently, exactly like a corrupt frame.
  static Future<Uint8List?> decryptPayload(
      SecretKey key, Uint8List payload) async {
    if (payload.length <
        CryptoConfig.gcmNonceLength + CryptoConfig.gcmTagLength) {
      return null;
    }
    final nonce = payload.sublist(0, CryptoConfig.gcmNonceLength);
    final macBytes =
        payload.sublist(payload.length - CryptoConfig.gcmTagLength);
    final cipherText = payload.sublist(
        CryptoConfig.gcmNonceLength, payload.length - CryptoConfig.gcmTagLength);
    try {
      final clear = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: key,
      );
      return Uint8List.fromList(clear);
    } catch (_) {
      return null;
    }
  }
}

/// Streaming AES-256-GCM file encryption for the fast transfer paths
/// (Nearby Connections / Wi-Fi Direct), which move raw files rather
/// than BLE frames.
///
/// Format: `'CCENC1' ‖ baseNonce(12) ‖ per chunk: len(4, big-endian,
/// = ciphertext+tag length) ‖ ciphertext ‖ tag(16)`. Each chunk's
/// nonce is the base nonce with its last 4 bytes XORed with the chunk
/// index, so chunks are independently authenticated and a tampered
/// or truncated file fails decryption instead of saving garbage.
/// Memory use is one chunk (1 MiB) at a time, at any file size.
abstract final class FileCipher {
  FileCipher._();

  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _random = Random.secure();

  static Uint8List _chunkNonce(Uint8List baseNonce, int index) {
    final nonce = Uint8List.fromList(baseNonce);
    final view = ByteData.sublistView(nonce);
    view.setUint32(8, view.getUint32(8) ^ index);
    return nonce;
  }

  /// Encrypts [source] into [dest] under [key].
  static Future<void> encryptFile({
    required SecretKey key,
    required File source,
    required File dest,
  }) async {
    final baseNonce = Uint8List.fromList(
        List.generate(CryptoConfig.gcmNonceLength, (_) => _random.nextInt(256)));
    final input = await source.open();
    final output = dest.openWrite();
    try {
      output.add(utf8.encode(CryptoConfig.fileMagic));
      output.add(baseNonce);
      var index = 0;
      while (true) {
        final chunk = await input.read(CryptoConfig.fileChunkSize);
        if (chunk.isEmpty) break;
        final box = await _aesGcm.encrypt(
          chunk,
          secretKey: key,
          nonce: _chunkNonce(baseNonce, index),
        );
        final header = ByteData(4)
          ..setUint32(0, box.cipherText.length + CryptoConfig.gcmTagLength);
        output.add(header.buffer.asUint8List());
        output.add(box.cipherText);
        output.add(box.mac.bytes);
        index++;
      }
    } finally {
      await input.close();
      await output.flush();
      await output.close();
    }
  }

  /// Decrypts a file written by [encryptFile] into [dest]. Returns
  /// false — and the caller must discard [dest] — when the magic is
  /// wrong, the file is truncated, or any chunk fails authentication.
  static Future<bool> decryptFile({
    required SecretKey key,
    required File source,
    required File dest,
  }) async {
    final input = await source.open();
    IOSink? output;
    try {
      final magic = await _readExact(input, CryptoConfig.fileMagic.length);
      if (magic.length != CryptoConfig.fileMagic.length ||
          utf8.decode(magic) != CryptoConfig.fileMagic) {
        return false;
      }
      final baseNonce = await _readExact(input, CryptoConfig.gcmNonceLength);
      if (baseNonce.length != CryptoConfig.gcmNonceLength) return false;
      output = dest.openWrite();
      var index = 0;
      while (true) {
        final lenBytes = await _readExact(input, 4);
        if (lenBytes.isEmpty) break; // clean EOF at a chunk boundary
        if (lenBytes.length != 4) return false;
        final len = ByteData.sublistView(lenBytes).getUint32(0);
        if (len < CryptoConfig.gcmTagLength ||
            len > CryptoConfig.fileChunkSize + CryptoConfig.gcmTagLength) {
          return false;
        }
        final body = await _readExact(input, len);
        if (body.length != len) return false;
        final cipherText = body.sublist(0, len - CryptoConfig.gcmTagLength);
        final mac = Mac(body.sublist(len - CryptoConfig.gcmTagLength));
        final List<int> clear;
        try {
          clear = await _aesGcm.decrypt(
            SecretBox(cipherText,
                nonce: _chunkNonce(baseNonce, index), mac: mac),
            secretKey: key,
          );
        } catch (_) {
          return false; // tampered chunk / wrong key
        }
        output.add(clear);
        index++;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      await input.close();
      if (output != null) {
        await output.flush();
        await output.close();
      }
    }
  }

  /// Reads up to [count] bytes, looping over short reads; returns
  /// fewer only at end of file.
  static Future<Uint8List> _readExact(RandomAccessFile raf, int count) async {
    final buffer = Uint8List(count);
    var offset = 0;
    while (offset < count) {
      final n = await raf.readInto(buffer, offset, count);
      if (n <= 0) break;
      offset += n;
    }
    return offset == count ? buffer : buffer.sublist(0, offset);
  }
}
