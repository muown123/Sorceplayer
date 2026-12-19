import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as cr;
import 'package:pointycastle/export.dart';

/// HGhubX / WeBox 宿主 crypto 的 Dart 实现（同步纯计算，供 JS 重放桥调用）。
///
/// 2026-12-19 兼容修复（SWAG 短视频播放 InvalidCipherTextException）：
/// 旧实现 keyB64/nonceB64 只认标准 base64、ciphertext 只认
/// base64url、aad 只认 utf8，任一编码变体（base64url 的 -_、
/// 缺 padding、aad 为 base64、tag 前置、serverPub 为裸 X||Y、
/// salt 为明文串）都会让 GCM 校验失败且裸抛英文异常。现全部
/// 容错解码，解密按变体逐个重试，仍失败抛中文可读错误，
/// 桥层据此清会话重试一次（源站会话过期自愈）。
class CryptoHost {
  final _keys = <String, AsymmetricKeyPair<ECPublicKey, ECPrivateKey>>{};
  int _seq = 0;

  Map<String, dynamic> ecdhCreate() {
    final params = ECKeyGeneratorParameters(ECCurve_prime256v1());
    final rnd = FortunaRandom()
      ..seed(KeyParameter(Uint8List.fromList(
          List.generate(32, (_) => Random.secure().nextInt(256)))));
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
    final pair = _keys[handle];
    if (pair == null) {
      // runtime 复用/桥重建后旧 handle 失效：抛可识别的中文错误，
      // 桥层清会话重试，插件会重新建钥握手。
      throw Exception('插件加密会话已失效，正在重新握手');
    }
    final curve = ECCurve_prime256v1();
    var pubBytes = _b64Decode(serverPubB64Url);
    // 裸 X||Y（64B，无 04 前缀）补前缀；压缩点 33B 原样。
    if (pubBytes.length == 64) {
      pubBytes = Uint8List.fromList([4, ...pubBytes]);
    }
    final serverQ = curve.curve.decodePoint(pubBytes);
    if (serverQ == null) throw Exception('插件加密握手失败（服务器公钥无效）');
    final agreement = ECDHBasicAgreement()..init(pair.privateKey);
    final secretInt =
        agreement.calculateAgreement(ECPublicKey(serverQ, curve));
    final secret = _bigIntTo32(secretInt);
    // salt 多为 base64url；解不出或解出为空时按明文 utf8。
    var saltBytes = _b64Decode(salt, soft: true);
    if (saltBytes.isEmpty && salt.isNotEmpty) saltBytes = utf8.encode(salt);
    return infos
        .map((info) => base64.encode(
            _hkdf(secret, saltBytes, utf8.encode('$info'), 32)))
        .toList();
  }

  Map<String, dynamic> aesGcmEncrypt(Map a) {
    final key = _keyBytes('${a['keyB64'] ?? ''}');
    final nonce = _b64Decode('${a['nonceB64'] ?? ''}');
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
          true,
          AEADParameters(KeyParameter(key), 128,
              nonce.isEmpty ? Uint8List(12) : nonce,
              utf8.encode('${a['aadUtf8'] ?? ''}')));
    final out = cipher.process(utf8.encode('${a['plaintextUtf8'] ?? ''}'));
    return {'ciphertextB64Url': _b64u(out)};
  }

  Map<String, dynamic> aesGcmDecrypt(Map a) {
    final key = _keyBytes('${a['keyB64'] ?? ''}');
    final nonce = _b64Decode('${a['nonceB64'] ?? ''}');
    final ct = _b64Decode('${a['ciphertextB64Url'] ?? a['ciphertextB64'] ?? ''}');
    final aadUtf8 = '${a['aadUtf8'] ?? ''}';
    // aad 变体：utf8 原样 / base64 解码后字节 / 空。
    final aadVariants = <Uint8List>[
      utf8.encode(aadUtf8),
      if (aadUtf8.isNotEmpty) _b64Decode(aadUtf8, soft: true),
      Uint8List(0),
    ];
    // 密文变体：tag 在末尾（标准）/ tag 在开头（部分源站）。
    final ctVariants = <Uint8List>[
      ct,
      if (ct.length > 16)
        Uint8List.fromList([...ct.sublist(16), ...ct.sublist(0, 16)]),
    ];
    Object? lastErr;
    for (final data in ctVariants) {
      for (final aad in aadVariants) {
        try {
          final cipher = GCMBlockCipher(AESEngine())
            ..init(
                false,
                AEADParameters(KeyParameter(key), 128,
                    nonce.isEmpty ? Uint8List(12) : nonce, aad));
          final out = cipher.process(data);
          return {'plaintextUtf8': utf8.decode(out, allowMalformed: true)};
        } catch (e) {
          lastErr = e;
        }
      }
    }
    throw Exception(
        '插件数据解密失败（密钥或校验不匹配，源站会话可能已过期）：$lastErr');
  }

  String md5Hex(String s) => cr.md5.convert(utf8.encode(s)).toString();

  /// WeBox ctx.crypto.aesEncrypt/aesDecrypt：AES-CBC/PKCS7，key/iv 为 utf8 字符串。
  /// key/iv 长度不合规时依次试 base64/hex 解码；解密密文容错
  /// base64，PKCS7 校验失败时退无填充剥零，避免裸抛英文异常。
  String aesCbc(String data, String key, String iv, bool encrypt) {
    final keyBytes = _keyBytes(key, utf8First: true);
    var ivBytes = utf8.encode(iv);
    if (ivBytes.length != 16) {
      final dec = _b64Decode(iv, soft: true);
      if (dec.length == 16) ivBytes = dec;
    }
    if (ivBytes.length != 16) {
      ivBytes = Uint8List(16)
        ..setRange(0, ivBytes.length.clamp(0, 16), ivBytes);
    }
    BlockCipher make(bool padded) => padded
        ? PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
        : CBCBlockCipher(AESEngine());
    if (encrypt) {
      final cipher = make(true)
        ..init(
            true,
            PaddedBlockCipherParameters(
                ParametersWithIV(KeyParameter(keyBytes), ivBytes), null));
      return base64.encode(cipher.process(utf8.encode(data)));
    }
    final ct = _b64Decode(data);
    try {
      final cipher = make(true)
        ..init(
            false,
            PaddedBlockCipherParameters(
                ParametersWithIV(KeyParameter(keyBytes), ivBytes), null));
      return utf8.decode(cipher.process(ct), allowMalformed: true);
    } catch (_) {
      // 无填充密文：逐块解密后剥尾部零字节。
      if (ct.isEmpty || ct.length % 16 != 0) {
        throw Exception('插件数据解密失败（密文长度不正确）');
      }
      final cipher = make(false)
        ..init(false,
            ParametersWithIV(KeyParameter(keyBytes), ivBytes));
      final out = Uint8List(ct.length);
      for (var i = 0; i < ct.length; i += 16) {
        cipher.processBlock(ct, i, out, i);
      }
      var end = out.length;
      while (end > 0 && out[end - 1] == 0) {
        end--;
      }
      return utf8.decode(out.sublist(0, end), allowMalformed: true);
    }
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

  /// 容错 base64：标准/url 字母表混用、缺 padding、含空白都认。
  /// soft 时解不出返回空，不抛错（供变体试探）。
  Uint8List _b64Decode(String s, {bool soft = false}) {
    var t = s.trim().replaceAll(RegExp(r'\s'), '');
    if (t.isEmpty) return Uint8List(0);
    t = t.replaceAll('-', '+').replaceAll('_', '/');
    final rem = t.length % 4;
    if (rem == 1) {
      if (soft) return Uint8List(0);
      throw Exception('插件数据编码不正确（base64 长度异常）');
    }
    if (rem != 0) t = t.padRight(t.length + (4 - rem), '=');
    try {
      return base64.decode(t);
    } catch (_) {
      if (soft) return Uint8List(0);
      throw Exception('插件数据编码不正确（不是有效的 base64）');
    }
  }

  /// key 字节：优先 base64 容错解码（16/24/32B 合规即用），
  /// 其次 hex（32/48/64 字符），再其次 utf8 原样（WeBox）。
  Uint8List _keyBytes(String s, {bool utf8First = false}) {
    bool okLen(int n) => n == 16 || n == 24 || n == 32;
    final raw = utf8.encode(s);
    if (utf8First && okLen(raw.length)) return Uint8List.fromList(raw);
    final dec = _b64Decode(s, soft: true);
    if (okLen(dec.length)) return dec;
    if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(s) && okLen(s.length ~/ 2)) {
      return Uint8List.fromList(List.generate(s.length ~/ 2,
          (i) => int.parse(s.substring(i * 2, i * 2 + 2), radix: 16)));
    }
    if (okLen(raw.length)) return Uint8List.fromList(raw);
    if (dec.isNotEmpty) return dec;
    throw Exception('插件加密密钥不正确（长度异常）');
  }
}
