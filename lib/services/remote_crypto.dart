import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// The cryptography of Remote View v2 (backend docs/remote-view-v2.md,
/// players/remote/remote-view.service.ts), matching the Linux adapter:
/// - RSA-2048 device identity, public key as base64 SPKI DER;
/// - RSA-OAEP with SHA-1 (and MGF1-SHA-1) wraps AES keys;
/// - RSA-SHA256 PKCS#1 v1.5 signatures (backend commands, device frames);
/// - AES-256-GCM, ciphertext followed by the 16-byte tag.
class RemoteCrypto {
  static SecureRandom secureRandom() {
    final random = FortunaRandom();
    final seed = Random.secure();
    random.seed(KeyParameter(
        Uint8List.fromList(List<int>.generate(32, (_) => seed.nextInt(256)))));
    return random;
  }

  static Uint8List randomBytes(int length) {
    final seed = Random.secure();
    return Uint8List.fromList(List<int>.generate(length, (_) => seed.nextInt(256)));
  }

  /// A new RSA-2048 key pair (slow: run it off the UI isolate).
  static RsaIdentity generateIdentity() {
    final generator = RSAKeyGenerator()
      ..init(ParametersWithRandom(
          RSAKeyGeneratorParameters(BigInt.from(65537), 2048, 64),
          secureRandom()));
    final pair = generator.generateKeyPair();
    final private = pair.privateKey as RSAPrivateKey;
    return RsaIdentity(private.modulus!, (pair.publicKey as RSAPublicKey).exponent!,
        private.privateExponent!, private.p!, private.q!);
  }

  // ---- DER (just what SPKI needs) ---------------------------------------

  static List<int> _length(int n) {
    if (n < 0x80) return [n];
    final bytes = <int>[];
    while (n > 0) {
      bytes.insert(0, n & 0xff);
      n >>= 8;
    }
    return [0x80 | bytes.length, ...bytes];
  }

  static List<int> _tlv(int tag, List<int> value) =>
      [tag, ..._length(value.length), ...value];

  static List<int> _unsigned(BigInt value) {
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    final bytes = [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16)
    ];
    // A leading 1 bit would read as negative.
    return bytes.isNotEmpty && bytes.first >= 0x80 ? [0, ...bytes] : bytes;
  }

  static const _rsaAlgorithm = [
    0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01,
    0x01, 0x05, 0x00
  ];

  /// SubjectPublicKeyInfo DER, base64 (what the backend's
  /// createPublicKey({format:'der', type:'spki'}) reads).
  static String spkiBase64(BigInt modulus, BigInt exponent) {
    final rsaKey = _tlv(0x30, [
      ..._tlv(0x02, _unsigned(modulus)),
      ..._tlv(0x02, _unsigned(exponent)),
    ]);
    final spki = _tlv(0x30, [..._rsaAlgorithm, ..._tlv(0x03, [0, ...rsaKey])]);
    return base64.encode(spki);
  }

  /// Reads an RSA public key from base64 SPKI DER.
  static RSAPublicKey publicKeyFromSpki(String b64) {
    final der = base64.decode(b64);
    var i = 0;
    (int tag, int start, int end) read() {
      final tag = der[i++];
      var len = der[i++];
      if (len & 0x80 != 0) {
        final count = len & 0x7f;
        len = 0;
        for (var k = 0; k < count; k++) {
          len = (len << 8) | der[i++];
        }
      }
      final start = i;
      return (tag, start, start + len);
    }

    BigInt integer() {
      final (tag, start, end) = read();
      if (tag != 0x02) throw const FormatException('Expected INTEGER');
      i = end;
      var value = BigInt.zero;
      for (var k = start; k < end; k++) {
        value = (value << 8) | BigInt.from(der[k]);
      }
      return value;
    }

    final outer = read();
    if (outer.$1 != 0x30) throw const FormatException('Expected SPKI');
    final algorithm = read();
    i = algorithm.$3; // skip the algorithm identifier
    final bits = read();
    if (bits.$1 != 0x03 || der[bits.$2] != 0) {
      throw const FormatException('Expected BIT STRING');
    }
    i = bits.$2 + 1;
    final seq = read();
    if (seq.$1 != 0x30) throw const FormatException('Expected RSAPublicKey');
    final modulus = integer();
    final exponent = integer();
    return RSAPublicKey(modulus, exponent);
  }

  // ---- RSA ---------------------------------------------------------------

  static Uint8List oaepDecrypt(RSAPrivateKey key, Uint8List data) {
    final cipher = OAEPEncoding.withSHA1(RSAEngine())
      ..init(false, PrivateKeyParameter<RSAPrivateKey>(key));
    return cipher.process(data);
  }

  static Uint8List oaepEncrypt(RSAPublicKey key, Uint8List data) {
    final cipher = OAEPEncoding.withSHA1(RSAEngine())
      ..init(true,
          ParametersWithRandom(PublicKeyParameter<RSAPublicKey>(key), secureRandom()));
    return cipher.process(data);
  }

  static Uint8List sign(RSAPrivateKey key, Uint8List data) {
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(true, PrivateKeyParameter<RSAPrivateKey>(key));
    return signer.generateSignature(data).bytes;
  }

  static bool verify(RSAPublicKey key, Uint8List data, Uint8List signature) {
    try {
      final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
        ..init(false, PublicKeyParameter<RSAPublicKey>(key));
      return signer.verifySignature(data, RSASignature(signature));
    } catch (_) {
      return false;
    }
  }

  // ---- AES-256-GCM -------------------------------------------------------

  static Uint8List gcmEncrypt(
      Uint8List key, Uint8List iv, Uint8List plain, Uint8List? aad) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(true, AEADParameters(KeyParameter(key), 128, iv, aad ?? Uint8List(0)));
    return cipher.process(plain);
  }

  /// Throws when the tag does not match.
  static Uint8List gcmDecrypt(
      Uint8List key, Uint8List iv, Uint8List data, Uint8List? aad) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(false, AEADParameters(KeyParameter(key), 128, iv, aad ?? Uint8List(0)));
    return cipher.process(data);
  }
}

/// The device's RSA private key, serializable for storage.
class RsaIdentity {
  RsaIdentity(this.modulus, this.publicExponent, this.privateExponent, this.p,
      this.q);

  final BigInt modulus;
  final BigInt publicExponent;
  final BigInt privateExponent;
  final BigInt p;
  final BigInt q;

  RSAPrivateKey get privateKey =>
      RSAPrivateKey(modulus, privateExponent, p, q);
  RSAPublicKey get publicKey => RSAPublicKey(modulus, publicExponent);
  String get publicSpki => RemoteCrypto.spkiBase64(modulus, publicExponent);

  Map<String, String> toJson() => {
        'n': modulus.toRadixString(16),
        'e': publicExponent.toRadixString(16),
        'd': privateExponent.toRadixString(16),
        'p': p.toRadixString(16),
        'q': q.toRadixString(16),
      };

  static RsaIdentity? fromJson(Object? json) {
    if (json is! Map) return null;
    BigInt? n(String k) => BigInt.tryParse('${json[k] ?? ''}', radix: 16);
    final values = [n('n'), n('e'), n('d'), n('p'), n('q')];
    if (values.any((v) => v == null)) return null;
    return RsaIdentity(values[0]!, values[1]!, values[2]!, values[3]!, values[4]!);
  }
}
