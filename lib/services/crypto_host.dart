import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as cr;
import 'package:pointycastle/export.dart';

/// HGhubX / WeBox 宿主 crypto 的 Dart 实现（同步纯计算，供 JS 重放桥调用）。
class CryptoHost {
  final _keys = <String, AsymmetricKeyPair<ECPublicKey, ECPrivateKey>>{};
  int _seq = 0;

  Map<String, dynamic> ecdhCreate() {
    final params = ECKeyGeneratorParameters(ECCurve_prime256v1());
    final rnd = FortunaRandom()
      ..seed(KeyParameter(
          Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)))));
    final gen = ECKeyGenerator()..init(ParametersWithRandom(params, rnd));
    final pair = gen.generateKeyPair();
    final handle = 'k${_seq++}';
    _keys[handle] = AsymmetricKeyPair(
        pair.publicKey as ECPublicKey, pair.privateKey as ECPrivateKey);
    final q = (pair.publicKey as ECPublicKey).Q!;
    final pub = q.getEncoded(false); // 65B uncompressed
    return {'handle': handle, 'publicKeyB64Url': _b64u(pub)};
  }

  List<String> ecdhDerive(
      String handle, String serverPubB64Url, String salt, List infos) {
    final pair = _keys[handle]!;
    final curve = ECCurve_prime256v1();
    final serverQ = curve.curve.decodePoint(_b64uDecode(serverPubB64Url))!;
    final agreement = ECDHBasicAgreement()..init(pair.privateKey);
    final secretInt =
        agreement.calculateAgreement(ECPublicKey(serverQ, curve));
    final secret = _bigIntTo32(secretInt);
    final saltBytes = _b64uDecode(salt);
    return infos
        .map((info) => base64.encode(
            _hkdf(secret, saltBytes, utf8.encode('$info'), 32)))
        .toList();
  }

  Map<String, dynamic> aesGcmEncrypt(Map a) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
          true,
          AEADParameters(KeyParameter(base64.decode(a['keyB64'])), 128,
              base64.decode(a['nonceB64']), utf8.encode(a['aadUtf8'] ?? '')));
    final out = cipher.process(utf8.encode(a['plaintextUtf8']));
    return {'ciphertextB64Url': _b64u(out)};
  }

  Map<String, dynamic> aesGcmDecrypt(Map a) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
          false,
          AEADParameters(KeyParameter(base64.decode(a['keyB64'])), 128,
              base64.decode(a['nonceB64']), utf8.encode(a['aadUtf8'] ?? '')));
    final out = cipher.process(_b64uDecode(a['ciphertextB64Url']));
    return {'plaintextUtf8': utf8.decode(out)};
  }

  String md5Hex(String s) => cr.md5.convert(utf8.encode(s)).toString();

  /// WeBox ctx.crypto.aesEncrypt/aesDecrypt：AES-CBC/PKCS7，key/iv 为 utf8 字符串。
  String aesCbc(String data, String key, String iv, bool encrypt) {
    final cipher = PaddedBlockCipherImpl(
        PKCS7Padding(), CBCBlockCipher(AESEngine()))
      ..init(
          encrypt,
          PaddedBlockCipherParameters(
              ParametersWithIV(
                  KeyParameter(utf8.encode(key)), utf8.encode(iv)),
              null));
    if (encrypt) {
      return base64.encode(cipher.process(utf8.encode(data)));
    }
    return utf8.decode(cipher.process(base64.decode(data)));
  }

  List<int> _hkdf(List<int> ikm, List<int> salt, List<int> info, int len) {
    final prk = cr.Hmac(cr.sha256, salt).convert(ikm).bytes;
    final out = <int>[];
    var t = <int>[];
    for (var i = 1; out.length < len; i++) {
      t = cr.Hmac(cr.sha256, prk).convert([...t, ...info, i]).bytes;
      out.addAll(t);
    }
    return out.sublist(0, len);
  }

  Uint8List _bigIntTo32(BigInt v) {
    final hex = v.toRadixString(16).padLeft(64, '0');
    return Uint8List.fromList(List.generate(
        32, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16)));
  }

  String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');
  Uint8List _b64uDecode(String s) =>
      base64Url.decode(base64Url.normalize(s));
}
