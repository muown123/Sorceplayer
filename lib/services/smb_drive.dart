import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as cr;
import 'package:pointycastle/export.dart' as pc;

import 'cloud_drives.dart';

/// SMB 共享接入（纯 Dart 实现，不新增依赖）。
///
/// 查证结论（2026-12-22，pub.dev）：
/// - `smb_connect` 0.0.9：纯 Dart、支持 SMB1/2.0/2.1、iOS/Android/
///   Windows 均可，但 2025-01 后未更新，且本批不新增依赖。
/// - `dart_smb2` 0.6.x：libsmb2 的 FFI 封装，支持 SMB2/3 全方言/
///   加密/签名，维护活跃；但要求 Dart >=3.10 / Flutter >=3.47，
///   且构建时下载原生库（CI 注入 + iOS 签名/体积都要评估），
///   本批不引入。将来若要 SMB3 加密/3.1.1，它是首选原生方案。
/// - pointycastle 3.9.1（已在 pubspec）：有 MD4/MD5 摘要与
///   HMAC，NTLMv2 所需的 MD4 + HMAC-MD5 齐全；单 DES 没有
///   独立引擎（只有 DESede），可用 DESede 三段同钥模拟单 DES，
///   但 NTLMv2 本身不需要 DES（那是 NTLMv1/LM 才要），
///   本实现只做 NTLMv2，不降级 v1。RC4 自实现（约 20 行），
///   用于 KEY_EXCH 时加密随机 SessionKey。
///
/// 本实现范围（真实协议代码，非假壳）：
/// - SMB 2.0.2 / 2.1 方言协商（故意不报 3.x：避开 SMB3 的
///   AES-CMAC 签名、KDF、预认证哈希与加密变换头；Samba/群晖/
///   威联通/Windows 默认都接受 2.1 客户端）。
/// - SPNEGO 包裹的 NTLMSSP 三段握手，NTLMv2 应答
///   （含 TargetInfo 时间戳、MIC、KEY_EXCH/RC4）。
/// - SMB2 签名：HMAC-SHA256(SessionKey, 整包) 前 16 字节，
///   会话建立后（非 guest）所有请求都签、响应验签。
///   因此要求签名的服务器（Win11 24H2+ 默认）也能连。
/// - TreeConnect / Create / QueryDirectory（FileIdBoth 目录
///   信息类，分页循环）/ Read（按信用额度分块）/ Close。
/// - play() 走本地 HTTP 代理转发 Range（同 FTP 思路）：
///   每个 HTTP 请求新开一条 SMB 连接，天然支持播放器并发
///   多 Range 连接，互不抢同一条 socket 的 MessageId 序列。
///
/// 明确不支持（遇到时抛中文 Exception 说明，不假装成功）：
/// - 服务器最低方言设为 SMB3、或共享/会话强制 SMB3 加密
///   （需 3.x 方言 + AES-CCM/GCM 变换头，本批未做）。
/// - Kerberos（域环境且禁用 NTLM 时）、NTLMv1/LM 降级。
/// - DFS 引用跳转、SMB 压缩、多通道、租约（oplock 不申请）。
///
/// 实测声明：已与本地 impacket SMB2 服务器联调通过
/// （2026-12-22：登录、列目录含中文名、Range 头/中/尾
/// 读取字节一致、错密码正确报 LOGON_FAILURE），另有
/// debugSelfTest() 的构造/解析/密码学向量自测（见文件尾）。
/// 未与真实 Samba/Windows/NAS 联调；首次真机连接若失败，
/// 报错会带 NTSTATUS 码与阶段名，据此定位。
class SmbDrive {
  /// cred: {host, port(默认445), share, user, pass, domain}
  /// user 为空时尝试 guest/匿名会话（服务器允许才行）。
  static Future<void> login(Map<String, String> cred) async {
    final c = await _SmbConn.open(_Cred.parse(cred));
    await c.close();
  }

  /// parent='' 为共享根；返回的 CloudFile.id 为共享内路径
  /// （'/' 分隔，不含共享名），目录在前、名称排序。
  static Future<List<CloudFile>> list(
      Map<String, String> cred, String parent) async {
    final c = await _SmbConn.open(_Cred.parse(cred));
    try {
      return await c.listDir(_normPath(parent));
    } finally {
      await c.close();
    }
  }

  /// 先真开一次文件确认可读并取真实大小，再登记到本地代理，
  /// 返回 http://127.0.0.1:<port>/smb/<token>（Range 转发）。
  static Future<CloudPlay> play(
      Map<String, String> cred, CloudFile f) async {
    final parsed = _Cred.parse(cred);
    final path = _normPath(f.id);
    if (path.isEmpty) throw Exception('SMB 播放失败：文件路径为空');
    final c = await _SmbConn.open(parsed);
    int size;
    try {
      final h = await c.create(path, isDir: false);
      size = h.endOfFile;
      await c.closeHandle(h);
    } finally {
      await c.close();
    }
    if (size <= 0) size = f.size;
    await _SmbProxy.ensureStarted();
    final url = _SmbProxy.register(parsed, path, size, f.name);
    return CloudPlay(url, const {});
  }

  static String _normPath(String p) => p
      .replaceAll('\\', '/')
      .split('/')
      .where((s) => s.isNotEmpty && s != '.')
      .join('/');

  /// 协议级自测：密码学向量（MS-NLMP 官方示例值）、NTLM
  /// Type1/Type3 构造解析、SPNEGO 包裹、SMB2 头/协商/目录
  /// 条目/Read 响应解析、签名往返。全部通过返回逐项说明，
  /// 任一失败抛 Exception。本地无 SMB 服务器时用它验证
  /// 构造与解析层；它不证明与真实服务器联调通过。
  static List<String> debugSelfTest() => _selfTest();
}

// ================= 凭据 =================

class _Cred {
  final String host;
  final int port;
  final String share;
  final String user;
  final String pass;
  final String domain;
  const _Cred(this.host, this.port, this.share, this.user, this.pass,
      this.domain);

  static _Cred parse(Map<String, String> cred) {
    var host = (cred['host'] ?? '').trim();
    var share = (cred['share'] ?? '').trim();
    // 容忍 host 里带 \\host\share 或 smb://host/share 的粘贴。
    host = host.replaceFirst(
        RegExp(r'^smb://', caseSensitive: false), '');
    host = host.replaceAll('\\', '/');
    final parts = host.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.isNotEmpty) {
      host = parts.first;
      if (share.isEmpty && parts.length > 1) share = parts[1];
    }
    share = share.replaceAll('\\', '/').split('/').first.trim();
    var port = int.tryParse((cred['port'] ?? '').trim()) ?? 445;
    final colon = host.lastIndexOf(':');
    if (colon > 0) {
      final p = int.tryParse(host.substring(colon + 1));
      if (p != null) {
        port = p;
        host = host.substring(0, colon);
      }
    }
    if (host.isEmpty) throw Exception('SMB 登录失败：先填服务器地址');
    if (share.isEmpty) throw Exception('SMB 登录失败：先填共享名');
    var user = (cred['user'] ?? '').trim();
    var domain = (cred['domain'] ?? '').trim();
    // 容忍 DOMAIN\user / user@domain 写法。
    if (user.contains('\\')) {
      final i = user.indexOf('\\');
      if (domain.isEmpty) domain = user.substring(0, i);
      user = user.substring(i + 1);
    } else if (user.contains('@') && domain.isEmpty) {
      final i = user.lastIndexOf('@');
      domain = user.substring(i + 1);
      user = user.substring(0, i);
    }
    return _Cred(host, port, share, user, cred['pass'] ?? '', domain);
  }
}

// ================= 字节工具 =================

Uint8List _utf16le(String s) {
  final out = Uint8List(s.length * 2);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i < s.length; i++) {
    bd.setUint16(i * 2, s.codeUnitAt(i), Endian.little);
  }
  return out;
}

String _fromUtf16le(Uint8List b, [int offset = 0, int? length]) {
  final len = length ?? (b.length - offset);
  final bd = ByteData.sublistView(b, offset, offset + len);
  final units = <int>[];
  for (var i = 0; i + 1 < len; i += 2) {
    units.add(bd.getUint16(i, Endian.little));
  }
  return String.fromCharCodes(units);
}

int _u16(Uint8List b, int o) =>
    ByteData.sublistView(b).getUint16(o, Endian.little);
int _u32(Uint8List b, int o) =>
    ByteData.sublistView(b).getUint32(o, Endian.little);
int _u64(Uint8List b, int o) =>
    ByteData.sublistView(b).getUint64(o, Endian.little);

class _W {
  final BytesBuilder _b = BytesBuilder();
  int get length => _b.length;
  void u8(int v) => _b.addByte(v & 0xff);
  void u16(int v) {
    final t = Uint8List(2);
    ByteData.sublistView(t).setUint16(0, v & 0xffff, Endian.little);
    _b.add(t);
  }

  void u32(int v) {
    final t = Uint8List(4);
    ByteData.sublistView(t).setUint32(0, v & 0xffffffff, Endian.little);
    _b.add(t);
  }

  void u64(int v) {
    final t = Uint8List(8);
    ByteData.sublistView(t).setUint64(0, v, Endian.little);
    _b.add(t);
  }

  void bytes(List<int> v) => _b.add(v);
  void zeros(int n) => _b.add(Uint8List(n));
  Uint8List done() => _b.toBytes();
}

Uint8List _randBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

String _hex(List<int> b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

bool _bytesEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// FILETIME（1601 起 100ns） <-> Unix 毫秒。
int _filetimeNow() =>
    (DateTime.now().millisecondsSinceEpoch + 11644473600000) * 10000;

// ================= 密码学（NTLMv2） =================

Uint8List _md4(List<int> data) =>
    pc.Digest('MD4').process(Uint8List.fromList(data));

Uint8List _hmacMd5(List<int> key, List<int> data) => Uint8List.fromList(
    cr.Hmac(cr.md5, key).convert(data).bytes);

Uint8List _rc4(List<int> key, List<int> data) {
  final s = List<int>.generate(256, (i) => i);
  var j = 0;
  for (var i = 0; i < 256; i++) {
    j = (j + s[i] + key[i % key.length]) & 0xff;
    final t = s[i];
    s[i] = s[j];
    s[j] = t;
  }
  final out = Uint8List(data.length);
  var a = 0, b = 0;
  for (var n = 0; n < data.length; n++) {
    a = (a + 1) & 0xff;
    b = (b + s[a]) & 0xff;
    final t = s[a];
    s[a] = s[b];
    s[b] = t;
    out[n] = data[n] ^ s[(s[a] + s[b]) & 0xff];
  }
  return out;
}

/// NTOWFv2 = HMAC-MD5(MD4(UTF16LE(pass)),
///                     UTF16LE(UPPER(user) + domain))
Uint8List _ntowfv2(String user, String domain, String pass) =>
    _hmacMd5(_md4(_utf16le(pass)), _utf16le(user.toUpperCase() + domain));

// NTLMSSP 协商标志（MS-NLMP 2.2.2.5，只取用到的）。
const _ntlmUnicode = 0x00000001;
const _ntlmRequestTarget = 0x00000004;
const _ntlmSign = 0x00000010;
const _ntlmSeal = 0x00000020;
const _ntlmNtlm = 0x00000200;
const _ntlmAlwaysSign = 0x00008000;
const _ntlmExtended = 0x00080000;
const _ntlmTargetInfo = 0x00800000;
const _ntlmVersion = 0x02000000;
const _ntlm128 = 0x20000000;
const _ntlmKeyExch = 0x40000000;
const _ntlm56 = 0x80000000;

const _ntlmClientFlags = _ntlmUnicode |
    _ntlmRequestTarget |
    _ntlmSign |
    _ntlmSeal |
    _ntlmNtlm |
    _ntlmAlwaysSign |
    _ntlmExtended |
    _ntlmTargetInfo |
    _ntlmVersion |
    _ntlm128 |
    _ntlmKeyExch |
    _ntlm56;

void _writeVersion(_W w) {
  // ProductMajor/Minor/Build + Reserved(3) + NTLMRevisionCurrent=15
  w.u8(10);
  w.u8(0);
  w.u16(19045);
  w.zeros(3);
  w.u8(15);
}

void _writeSecBuf(_W w, int len, int offset) {
  w.u16(len);
  w.u16(len);
  w.u32(offset);
}

/// NTLMSSP Type1 (NegotiateMessage)。
Uint8List _ntlmType1(String domain) {
  final dom = _utf16le(domain);
  const headerLen = 40; // 签名8+类型4+标志4+域字段8+工作站字段8+版本8
  final w = _W()
    ..bytes(utf8.encode('NTLMSSP'))
    ..u8(0)
    ..u32(1)
    ..u32(_ntlmClientFlags)
    ..u16(dom.length)
    ..u16(dom.length)
    ..u32(dom.isEmpty ? 0 : headerLen)
    ..u16(0) // Workstation 空
    ..u16(0)
    ..u32(0);
  _writeVersion(w);
  w.bytes(dom);
  return w.done();
}

class _NtlmChallenge {
  final int flags;
  final Uint8List serverChallenge;
  final String targetName;
  final Uint8List targetInfo;
  const _NtlmChallenge(
      this.flags, this.serverChallenge, this.targetName, this.targetInfo);
}

_NtlmChallenge _parseNtlmType2(Uint8List m) {
  if (m.length < 48 ||
      !_bytesEq(m.sublist(0, 8), [...utf8.encode('NTLMSSP'), 0]) ||
      _u32(m, 8) != 2) {
    throw Exception('SMB 登录失败：服务器返回的 NTLM 挑战包格式不对');
  }
  Uint8List field(int at) {
    final len = _u16(m, at);
    final off = _u32(m, at + 4);
    if (len == 0 || off + len > m.length) return Uint8List(0);
    return Uint8List.sublistView(m, off, off + len);
  }

  return _NtlmChallenge(
    _u32(m, 20),
    Uint8List.sublistView(m, 24, 32),
    _fromUtf16le(field(12)),
    field(40),
  );
}

/// 从 TargetInfo AV 对里取时间戳（MsvAvTimestamp=7），
/// 有则必须原样用它做 NTLMv2 blob 时间（MS-NLMP 3.1.5.1.2）。
int? _avTimestamp(Uint8List ti) {
  var o = 0;
  while (o + 4 <= ti.length) {
    final id = _u16(ti, o);
    final len = _u16(ti, o + 2);
    if (id == 0) break;
    if (id == 7 && len == 8 && o + 12 <= ti.length) return _u64(ti, o + 4);
    o += 4 + len;
  }
  return null;
}

/// 复制 TargetInfo 并把 MsvAvFlags(6) 的 MIC 位(0x2) 置上；
/// 原本没有该 AV 对时在 EOL 前插入。返回新字节串。
Uint8List _targetInfoWithMicFlag(Uint8List ti) {
  final out = BytesBuilder();
  var o = 0;
  var done = false;
  while (o + 4 <= ti.length) {
    final id = _u16(ti, o);
    final len = _u16(ti, o + 2);
    if (id == 0) break;
    if (o + 4 + len > ti.length) break;
    if (id == 6 && len == 4) {
      final v = _u32(ti, o + 4) | 0x2;
      final t = _W()
        ..u16(6)
        ..u16(4)
        ..u32(v);
      out.add(t.done());
      done = true;
    } else {
      out.add(Uint8List.sublistView(ti, o, o + 4 + len));
    }
    o += 4 + len;
  }
  if (!done) {
    final t = _W()
      ..u16(6)
      ..u16(4)
      ..u32(0x2);
    out.add(t.done());
  }
  out.add(Uint8List(4)); // MsvAvEOL
  return out.toBytes();
}

class _NtlmAuth {
  final Uint8List type3;
  final Uint8List exportedSessionKey;
  const _NtlmAuth(this.type3, this.exportedSessionKey);
}

/// 构造 NTLMSSP Type3 (AuthenticateMessage) + 导出会话密钥。
/// [clientChallenge]/[exportedKey] 仅自测时注入固定值。
_NtlmAuth _ntlmType3({
  required _Cred cred,
  required _NtlmChallenge ch,
  required Uint8List type1,
  required Uint8List type2Raw,
  Uint8List? clientChallenge,
  Uint8List? exportedKey,
}) {
  final domain =
      cred.domain.isNotEmpty ? cred.domain : ch.targetName;
  final guest = cred.user.isEmpty;
  final cc = clientChallenge ?? _randBytes(8);

  Uint8List lmResp = Uint8List(0);
  Uint8List ntResp = Uint8List(0);
  var sessionBaseKey = Uint8List(16);
  if (!guest) {
    final ntowf = _ntowfv2(cred.user, domain, cred.pass);
    final ti = _targetInfoWithMicFlag(ch.targetInfo);
    final blob = (_W()
          ..u8(1) // RespType
          ..u8(1) // HiRespType
          ..u16(0)
          ..u32(0)
          ..u64(_avTimestamp(ch.targetInfo) ?? _filetimeNow())
          ..bytes(cc)
          ..u32(0)
          ..bytes(ti)
          ..u32(0))
        .done();
    final proof =
        _hmacMd5(ntowf, [...ch.serverChallenge, ...blob]);
    ntResp = Uint8List.fromList([...proof, ...blob]);
    lmResp = Uint8List.fromList([
      ..._hmacMd5(ntowf, [...ch.serverChallenge, ...cc]),
      ...cc,
    ]);
    sessionBaseKey = _hmacMd5(ntowf, proof);
  }

  final flags = _ntlmClientFlags & ch.flags | _ntlmUnicode;
  final useKeyExch = !guest && (flags & _ntlmKeyExch) != 0;
  final exported = guest
      ? Uint8List(16)
      : (useKeyExch ? (exportedKey ?? _randBytes(16)) : sessionBaseKey);
  final encKey =
      useKeyExch ? _rc4(sessionBaseKey, exported) : Uint8List(0);

  final domB = _utf16le(domain);
  final userB = _utf16le(cred.user);
  final wsB = _utf16le('SORCE');
  // 头：签名8+类型4+6个字段*8+标志4+版本8+MIC16 = 88
  const headerLen = 88;
  var off = headerLen;
  int take(int len) {
    final o = len == 0 ? 0 : off;
    off += len;
    return o;
  }

  final lmOff = take(lmResp.length);
  final ntOff = take(ntResp.length);
  final domOff = take(domB.length);
  final userOff = take(userB.length);
  final wsOff = take(wsB.length);
  final keyOff = take(encKey.length);

  final w = _W()
    ..bytes(utf8.encode('NTLMSSP'))
    ..u8(0)
    ..u32(3);
  _writeSecBuf(w, lmResp.length, lmOff);
  _writeSecBuf(w, ntResp.length, ntOff);
  _writeSecBuf(w, domB.length, domOff);
  _writeSecBuf(w, userB.length, userOff);
  _writeSecBuf(w, wsB.length, wsOff);
  _writeSecBuf(w, encKey.length, keyOff);
  w.u32(flags);
  _writeVersion(w);
  final micAt = w.length;
  w.zeros(16); // MIC 先占位，算完回填
  w
    ..bytes(lmResp)
    ..bytes(ntResp)
    ..bytes(domB)
    ..bytes(userB)
    ..bytes(wsB)
    ..bytes(encKey);
  final msg = w.done();
  if (!guest) {
    // MIC = HMAC-MD5(ExportedSessionKey, Type1||Type2||Type3(MIC=0))
    final mic = _hmacMd5(exported, [...type1, ...type2Raw, ...msg]);
    msg.setRange(micAt, micAt + 16, mic);
  }
  return _NtlmAuth(msg, exported);
}

// ================= SPNEGO (最小 DER) =================

Uint8List _derLen(int len) {
  if (len < 0x80) return Uint8List.fromList([len]);
  final bytes = <int>[];
  var v = len;
  while (v > 0) {
    bytes.insert(0, v & 0xff);
    v >>= 8;
  }
  return Uint8List.fromList([0x80 | bytes.length, ...bytes]);
}

Uint8List _tlv(int tag, List<int> body) =>
    Uint8List.fromList([tag, ..._derLen(body.length), ...body]);

// OID 1.3.6.1.5.5.2 (SPNEGO) / 1.3.6.1.4.1.311.2.2.10 (NTLMSSP)
final _oidSpnego =
    Uint8List.fromList([0x06, 0x06, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x02]);
final _oidNtlm = Uint8List.fromList(
    [0x06, 0x0a, 0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0a]);

/// NegTokenInit: [APPLICATION 0] { OID spnego, [0] { SEQ {
/// [0] mechTypes { OID ntlm }, [2] mechToken OCTET STRING } } }
Uint8List _spnegoInit(Uint8List ntlmToken) {
  final mechTypes = _tlv(0xa0, _tlv(0x30, _oidNtlm));
  final mechToken = _tlv(0xa2, _tlv(0x04, ntlmToken));
  final seq = _tlv(0x30, [...mechTypes, ...mechToken]);
  return _tlv(0x60, [..._oidSpnego, ..._tlv(0xa0, seq)]);
}

/// NegTokenResp: [1] { SEQ { [2] responseToken OCTET STRING } }
Uint8List _spnegoResp(Uint8List ntlmToken) =>
    _tlv(0xa1, _tlv(0x30, _tlv(0xa2, _tlv(0x04, ntlmToken))));

/// 从服务器 SPNEGO 令牌里抠出 NTLMSSP 消息（不做完整 ASN.1
/// 解析：定位 "NTLMSSP\0" 签名即可，长度取到令牌尾部再由
/// Type2 字段偏移自洽校验；DER 尾部多余字节不影响字段解析，
/// 但 MIC 计算需要 Type2 原样字节——服务器发的就是
/// NegTokenResp 包裹的 OCTET STRING，抠出的尾部可能带
/// DER 结束字节。为保证 MIC 正确，这里按 OCTET STRING
/// 长度精确截取：签名前的字节应为 04 <len>。
Uint8List? _extractNtlm(Uint8List token) {
  final sig = [...utf8.encode('NTLMSSP'), 0];
  outer:
  for (var i = 0; i + 8 <= token.length; i++) {
    for (var j = 0; j < 8; j++) {
      if (token[i + j] != sig[j]) continue outer;
    }
    // 尝试按前置 OCTET STRING 头定长。
    if (i >= 2) {
      // 回溯找 0x04 标签：长度字段 1~3 字节。
      for (var back = 2; back <= 4 && i - back >= 0; back++) {
        if (token[i - back] != 0x04) continue;
        var len = 0;
        var ok = true;
        final first = token[i - back + 1];
        if (first < 0x80) {
          if (back != 2) continue;
          len = first;
        } else {
          final n = first & 0x7f;
          if (back != 2 + n || n > 3) continue;
          for (var k = 0; k < n; k++) {
            len = (len << 8) | token[i - back + 2 + k];
          }
        }
        if (ok && len >= 8 && i + len <= token.length) {
          return Uint8List.sublistView(token, i, i + len);
        }
      }
    }
    return Uint8List.sublistView(token, i);
  }
  return null;
}

// ================= SMB2 连接 =================

const _cmdNegotiate = 0;
const _cmdSessionSetup = 1;
const _cmdTreeConnect = 3;
const _cmdCreate = 5;
const _cmdClose = 6;
const _cmdRead = 8;
const _cmdQueryDirectory = 14;

const _statusSuccess = 0x00000000;
const _statusPending = 0x00000103;
const _statusMoreProcessing = 0xC0000016;
const _statusNoMoreFiles = 0x80000006;
const _statusEndOfFile = 0xC0000011;

String _statusText(int status) {
  final hex =
      '0x${status.toRadixString(16).padLeft(8, '0').toUpperCase()}';
  final name = switch (status) {
    0xC000006D => '账号或密码不对（STATUS_LOGON_FAILURE）',
    0xC0000064 => '账号不存在（STATUS_NO_SUCH_USER）',
    0xC0000022 => '没有权限（STATUS_ACCESS_DENIED）',
    0xC00000CC => '共享名不存在或服务器拒绝该共享（STATUS_BAD_NETWORK_NAME）',
    0xC0000034 => '文件或目录不存在（STATUS_OBJECT_NAME_NOT_FOUND）',
    0xC000003A => '路径不存在（STATUS_OBJECT_PATH_NOT_FOUND）',
    0xC00000BB => '服务器不支持该请求，可能是最低方言设成了 SMB3 或强制加密（STATUS_NOT_SUPPORTED）',
    0xC000000D => '参数被服务器拒绝（STATUS_INVALID_PARAMETER）',
    0xC0000010 => '设备不接受该请求（STATUS_INVALID_DEVICE_REQUEST）',
    0xC0000205 => '服务器资源不足（STATUS_INSUFF_SERVER_RESOURCES）',
    0xC00000B5 => '服务器超时（STATUS_IO_TIMEOUT）',
    0xC000019C => '共享已断开（STATUS_NETWORK_NAME_DELETED）',
    0xC00000C9 => '网络名被拒绝，检查共享名（STATUS_NETWORK_NAME_REJECTED）',
    0xC000005E => '没有可用的登录服务器（STATUS_NO_LOGON_SERVERS）',
    0xC0000193 => '账号已过期（STATUS_ACCOUNT_EXPIRED）',
    0xC0000071 => '密码已过期（STATUS_PASSWORD_EXPIRED）',
    0xC0000234 => '账号已被锁定（STATUS_ACCOUNT_LOCKED_OUT）',
    0xC000015B => '登录类型不被允许（STATUS_LOGON_TYPE_NOT_GRANTED）',
    _ => 'NTSTATUS $hex',
  };
  return '$name（$hex）';
}

class _Resp {
  final int status;
  final int command;
  final int treeId;
  final int sessionId;
  final Uint8List body; // 64 字节头之后
  const _Resp(
      this.status, this.command, this.treeId, this.sessionId, this.body);
}

class _Handle {
  final Uint8List fileId; // 16 字节
  final int endOfFile;
  final int attributes;
  const _Handle(this.fileId, this.endOfFile, this.attributes);
}

class _SmbConn {
  final _Cred cred;
  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  final BytesBuilder _inbox = BytesBuilder();
  Completer<Uint8List>? _frameWaiter;
  final List<Uint8List> _frames = [];
  Object? _socketError;
  bool _closed = false;

  int _messageId = 0;
  int _credits = 1;
  int _sessionId = 0;
  int _treeId = 0;
  int _dialect = 0;
  int _maxRead = 65536;
  bool _signingRequired = false;
  bool _guest = false;
  Uint8List? _sessionKey;

  _SmbConn(this.cred);

  static Future<_SmbConn> open(_Cred cred) async {
    final c = _SmbConn(cred);
    try {
      await c._connect();
      await c._negotiate();
      await c._sessionSetup();
      await c._treeConnect();
      return c;
    } catch (_) {
      await c.close();
      rethrow;
    }
  }

  Future<void> _connect() async {
    try {
      _socket = await Socket.connect(cred.host, cred.port,
          timeout: const Duration(seconds: 10));
    } on SocketException catch (e) {
      throw Exception('SMB 连接失败：连不上 ${cred.host}:${cred.port}'
          '（检查地址、端口 445、同一局域网与防火墙）：${e.message}');
    } on TimeoutException {
      throw Exception(
          'SMB 连接超时：${cred.host}:${cred.port} 10 秒无响应');
    }
    _socket!.setOption(SocketOption.tcpNoDelay, true);
    _sub = _socket!.listen(_onData, onError: (Object e) {
      _socketError = e;
      _wakeFrameWaiter();
    }, onDone: () {
      _socketError ??= Exception('SMB 连接被服务器关闭');
      _wakeFrameWaiter();
    });
  }

  void _onData(Uint8List data) {
    _inbox.add(data);
    // NetBIOS 会话帧：4 字节大端长度（首字节为类型 0）。
    while (true) {
      final buf = _inbox.toBytes();
      if (buf.length < 4) {
        _resetInbox(buf);
        return;
      }
      final len =
          (buf[0] << 24) | (buf[1] << 16) | (buf[2] << 8) | buf[3];
      if (len <= 0 || len > 64 * 1024 * 1024) {
        _socketError = Exception('SMB 协议错误：帧长度异常（$len）');
        _resetInbox(Uint8List(0));
        _wakeFrameWaiter();
        return;
      }
      if (buf.length < 4 + len) {
        _resetInbox(buf);
        return;
      }
      _frames.add(Uint8List.sublistView(buf, 4, 4 + len));
      _resetInbox(Uint8List.sublistView(buf, 4 + len));
    }
  }

  void _resetInbox(Uint8List rest) {
    _inbox.clear();
    if (rest.isNotEmpty) _inbox.add(rest);
    _wakeFrameWaiter();
  }

  void _wakeFrameWaiter() {
    final w = _frameWaiter;
    if (w != null && !w.isCompleted) w.complete(Uint8List(0));
  }

  Future<Uint8List> _nextFrame(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (_frames.isEmpty) {
      if (_socketError != null) {
        throw Exception('SMB 连接中断：$_socketError');
      }
      if (_closed) throw Exception('SMB 连接已关闭');
      final remain = deadline.difference(DateTime.now());
      if (remain.isNegative) {
        throw Exception('SMB 等待服务器响应超时'
            '（${timeout.inSeconds} 秒，服务器可能要求 SMB3/加密而未回应 2.1 请求）');
      }
      _frameWaiter = Completer<Uint8List>();
      await _frameWaiter!.future.timeout(remain, onTimeout: () {
        throw Exception(
            'SMB 等待服务器响应超时（${timeout.inSeconds} 秒）');
      });
    }
    return _frames.removeAt(0);
  }

  /// 构造 64 字节 SMB2 头 + body，签名后发 NetBIOS 帧，
  /// 等同 MessageId 的最终响应（跳过 PENDING 中间响应与
  /// MessageId=0xFFFF... 的异步通知）。
  Future<_Resp> _request(int command, Uint8List body,
      {int creditCharge = 1,
      bool sign = false,
      Duration timeout = const Duration(seconds: 30)}) async {
    final charge = creditCharge < 1 ? 1 : creditCharge;
    final mid = _messageId;
    _messageId += charge;
    _credits -= charge;

    final w = _W()
      ..bytes(const [0xfe, 0x53, 0x4d, 0x42]) // \xFESMB
      ..u16(64) // StructureSize
      ..u16(_dialect == 0x0202 ? 0 : charge) // CreditCharge
      ..u32(0) // Status/ChannelSequence
      ..u16(command)
      ..u16(64) // CreditRequest：尽量多要信用额度
      ..u32(sign ? 0x00000008 : 0) // Flags: SIGNED
      ..u32(0) // NextCommand
      ..u64(mid)
      ..u32(0) // Reserved/ProcessId
      ..u32(_treeId)
      ..u64(_sessionId)
      ..zeros(16) // Signature
      ..bytes(body);
    final packet = w.done();
    if (sign && _sessionKey != null) {
      final sig = cr.Hmac(cr.sha256, _sessionKey!)
          .convert(packet)
          .bytes
          .sublist(0, 16);
      packet.setRange(48, 64, sig);
    }

    final frame = Uint8List(4 + packet.length);
    ByteData.sublistView(frame)
        .setUint32(0, packet.length, Endian.big);
    frame.setRange(4, frame.length, packet);
    _socket!.add(frame);
    await _socket!.flush();

    while (true) {
      final raw = await _nextFrame(timeout);
      if (raw.length < 64 ||
          raw[0] != 0xfe ||
          raw[1] != 0x53 ||
          raw[2] != 0x4d ||
          raw[3] != 0x42) {
        // 加密变换头 \xFDSMB 或 SMB1 回包都落这里。
        if (raw.isNotEmpty && raw[0] == 0xfd) {
          throw Exception('SMB 服务器要求 SMB3 加密传输，'
              '本纯 Dart 实现只支持 SMB 2.1 明文+签名；'
              '请在 NAS/服务器上关闭「强制加密」或改用原生库方案');
        }
        throw Exception('SMB 协议错误：响应头不是 SMB2'
            '（服务器可能只开 SMB1，或该端口不是 SMB 服务）');
      }
      final status = _u32(raw, 8);
      final cmd = _u16(raw, 12);
      final creditResp = _u16(raw, 14);
      final flags = _u32(raw, 16);
      final respMid = _u64(raw, 24);
      _credits += creditResp;
      if (respMid == -1) continue; // 异步通知（oplock break 等）
      if (respMid != mid) {
        throw Exception(
            'SMB 协议错误：响应 MessageId 不匹配（$respMid != $mid）');
      }
      if (status == _statusPending) continue;
      // 验签：服务器签了就必须对得上（guest 会话除外）。
      // SessionSetup 的响应不验：签名从会话建立后才开始，
      // 且认证失败时服务器可能用它那侧的密钥签失败响应，
      // 验了会把真实 NTSTATUS（如密码错误）掩盖成签名错误。
      if ((flags & 0x8) != 0 &&
          _sessionKey != null &&
          !_guest &&
          command != _cmdSessionSetup) {
        final got = Uint8List.sublistView(raw, 48, 64);
        final zeroed = Uint8List.fromList(raw);
        zeroed.fillRange(48, 64, 0);
        final want = cr.Hmac(cr.sha256, _sessionKey!)
            .convert(zeroed)
            .bytes
            .sublist(0, 16);
        if (!_bytesEq(got, want)) {
          throw Exception('SMB 响应签名校验失败，连接可能被篡改或'
              '会话密钥不一致，已断开');
        }
      }
      return _Resp(status, cmd, _u32(raw, 36), _u64(raw, 40),
          Uint8List.sublistView(raw, 64));
    }
  }

  bool get _shouldSign =>
      _sessionKey != null && !_guest && _sessionId != 0;

  Future<void> _negotiate() async {
    final body = (_W()
          ..u16(36) // StructureSize
          ..u16(2) // DialectCount
          ..u16(0x0001) // SecurityMode: SIGNING_ENABLED
          ..u16(0)
          ..u32(0x00000004) // Capabilities: LARGE_MTU (2.1)
          ..bytes(_randBytes(16)) // ClientGuid
          ..u32(0) // NegotiateContextOffset (3.1.1 才用)
          ..u16(0) // NegotiateContextCount
          ..u16(0)
          ..u16(0x0202)
          ..u16(0x0210))
        .done();
    final r = await _request(_cmdNegotiate, body);
    if (r.status != _statusSuccess) {
      throw Exception('SMB 协商失败：${_statusText(r.status)}');
    }
    if (r.body.length < 64 || _u16(r.body, 0) != 65) {
      throw Exception('SMB 协商失败：响应格式不对');
    }
    final securityMode = _u16(r.body, 2);
    _dialect = _u16(r.body, 4);
    if (_dialect != 0x0202 && _dialect != 0x0210) {
      throw Exception('SMB 协商失败：服务器选了方言 '
          '0x${_dialect.toRadixString(16)}，本实现只支持 2.0.2/2.1');
    }
    _signingRequired = (securityMode & 0x0002) != 0;
    _maxRead = _u32(r.body, 36);
    if (_maxRead <= 0) _maxRead = 65536;
    // SecurityBuffer（SPNEGO 机制列表）在 body 偏移 56/58。
    final secOff = _u16(r.body, 56);
    final secLen = _u16(r.body, 58);
    if (secLen > 0 && secOff >= 64 && secOff - 64 + secLen <= r.body.length) {
      final token =
          Uint8List.sublistView(r.body, secOff - 64, secOff - 64 + secLen);
      // 机制列表里没有 NTLMSSP OID = 服务器只收 Kerberos。
      var hasNtlm = false;
      for (var i = 0; i + _oidNtlm.length <= token.length; i++) {
        if (_bytesEq(
            token.sublist(i, i + _oidNtlm.length), _oidNtlm)) {
          hasNtlm = true;
          break;
        }
      }
      if (!hasNtlm && token.isNotEmpty) {
        throw Exception('SMB 登录失败：服务器只接受 Kerberos 认证'
            '（域策略禁用了 NTLM），本实现只做 NTLMv2');
      }
    }
  }

  Future<_Resp> _sessionSetupOnce(Uint8List token) {
    final body = (_W()
          ..u16(25) // StructureSize
          ..u8(0) // Flags
          ..u8(0x01) // SecurityMode: SIGNING_ENABLED
          ..u32(0) // Capabilities
          ..u32(0) // Channel
          ..u16(64 + 24) // SecurityBufferOffset
          ..u16(token.length)
          ..u64(0) // PreviousSessionId
          ..bytes(token))
        .done();
    return _request(_cmdSessionSetup, body);
  }

  Uint8List _sessionToken(_Resp r) {
    if (r.body.length < 8) return Uint8List(0);
    final off = _u16(r.body, 4);
    final len = _u16(r.body, 6);
    if (len == 0 || off < 64 || off - 64 + len > r.body.length) {
      return Uint8List(0);
    }
    return Uint8List.sublistView(r.body, off - 64, off - 64 + len);
  }

  Future<void> _sessionSetup() async {
    final type1 = _ntlmType1(cred.domain);
    var r = await _sessionSetupOnce(_spnegoInit(type1));
    if (r.status != _statusMoreProcessing) {
      throw Exception('SMB 登录失败（NTLM 第一段）：'
          '${_statusText(r.status)}');
    }
    _sessionId = r.sessionId;
    final token = _sessionToken(r);
    final type2 = _extractNtlm(token);
    if (type2 == null) {
      throw Exception('SMB 登录失败：服务器挑战里没有 NTLMSSP，'
          '可能只接受 Kerberos（本实现只做 NTLMv2）');
    }
    final ch = _parseNtlmType2(type2);
    if ((ch.flags & _ntlmNtlm) == 0) {
      throw Exception('SMB 登录失败：服务器不接受 NTLM 认证');
    }
    final auth = _ntlmType3(
        cred: cred, ch: ch, type1: type1, type2Raw: type2);
    _sessionKey = auth.exportedSessionKey;
    r = await _sessionSetupOnce(_spnegoResp(auth.type3));
    if (r.status != _statusSuccess) {
      _sessionKey = null;
      throw Exception('SMB 登录失败（NTLM 认证）：'
          '${_statusText(r.status)}'
          '${cred.user.isEmpty ? '；未填账号时服务器不允许 guest/匿名访问' : ''}');
    }
    _sessionId = r.sessionId;
    final sessionFlags = r.body.length >= 4 ? _u16(r.body, 2) : 0;
    _guest = (sessionFlags & 0x0003) != 0; // IS_GUEST | IS_NULL
    if ((sessionFlags & 0x0004) != 0) {
      throw Exception('SMB 服务器要求会话加密（SMB3），'
          '本纯 Dart 实现只支持 SMB 2.1 明文+签名；'
          '请关闭服务器「强制加密」或改用原生库方案');
    }
    if (_guest && _signingRequired) {
      throw Exception('SMB 服务器要求签名但只给了 guest 会话，'
          '请填账号密码登录');
    }
    if (_guest) _sessionKey = null;
  }

  Future<void> _treeConnect() async {
    final path = _utf16le('\\\\${cred.host}\\${cred.share}');
    final body = (_W()
          ..u16(9) // StructureSize
          ..u16(0) // Flags
          ..u16(64 + 8) // PathOffset
          ..u16(path.length)
          ..bytes(path))
        .done();
    final r = await _request(_cmdTreeConnect, body, sign: _shouldSign);
    if (r.status != _statusSuccess) {
      throw Exception('SMB 打开共享「${cred.share}」失败：'
          '${_statusText(r.status)}');
    }
    _treeId = r.treeId;
    // ShareFlags 在 body 偏移 4（StructureSize2+ShareType1+Reserved1）。
    if (r.body.length >= 8) {
      final shareFlags = _u32(r.body, 4);
      if ((shareFlags & 0x00008000) != 0) {
        throw Exception('SMB 共享「${cred.share}」强制加密（SMB3），'
            '本纯 Dart 实现只支持 SMB 2.1 明文+签名');
      }
    }
  }

  Future<_Handle> create(String path, {required bool isDir}) async {
    final name = _utf16le(path.replaceAll('/', '\\'));
    final body = (_W()
          ..u16(57) // StructureSize
          ..u8(0) // SecurityFlags
          ..u8(0) // RequestedOplockLevel: none
          ..u32(2) // ImpersonationLevel: Impersonation
          ..u64(0) // SmbCreateFlags
          ..u64(0) // Reserved
          ..u32(0x00100081) // DesiredAccess: READ_DATA/LIST|READ_ATTRS|SYNCHRONIZE
          ..u32(0) // FileAttributes
          ..u32(0x00000007) // ShareAccess: read|write|delete
          ..u32(1) // CreateDisposition: FILE_OPEN
          ..u32(isDir ? 0x00000001 : 0x00000040) // DIRECTORY / NON_DIRECTORY
          ..u16(64 + 56) // NameOffset
          ..u16(name.length)
          ..u32(0) // CreateContextsOffset
          ..u32(0) // CreateContextsLength
          ..bytes(name))
        .done();
    final r = await _request(_cmdCreate, body, sign: _shouldSign);
    if (r.status != _statusSuccess) {
      throw Exception('SMB 打开「${path.isEmpty ? cred.share : path}」失败：'
          '${_statusText(r.status)}');
    }
    if (r.body.length < 80) {
      throw Exception('SMB 打开失败：Create 响应格式不对');
    }
    return _Handle(
      Uint8List.sublistView(r.body, 64, 80),
      _u64(r.body, 48), // EndOfFile
      _u32(r.body, 56), // FileAttributes
    );
  }

  Future<void> closeHandle(_Handle h) async {
    try {
      final body = (_W()
            ..u16(24)
            ..u16(0)
            ..u32(0)
            ..bytes(h.fileId))
          .done();
      await _request(_cmdClose, body,
          sign: _shouldSign, timeout: const Duration(seconds: 10));
    } catch (_) {
      // 关句柄失败不掩盖主流程结果，连接关闭时服务器会回收。
    }
  }

  Future<List<CloudFile>> listDir(String parent) async {
    final h = await create(parent, isDir: true);
    try {
      final out = <CloudFile>[];
      var first = true;
      while (true) {
        final pattern = _utf16le('*');
        final body = (_W()
              ..u16(33) // StructureSize
              ..u8(37) // FileIdBothDirectoryInformation
              ..u8(first ? 0x01 : 0x00) // RESTART_SCANS 仅首包
              ..u32(0) // FileIndex
              ..bytes(h.fileId)
              ..u16(64 + 32) // FileNameOffset
              ..u16(pattern.length)
              ..u32(65536) // OutputBufferLength
              ..bytes(pattern))
            .done();
        first = false;
        final r =
            await _request(_cmdQueryDirectory, body, sign: _shouldSign);
        if (r.status == _statusNoMoreFiles) break;
        if (r.status != _statusSuccess) {
          throw Exception('SMB 列目录「${parent.isEmpty ? cred.share : parent}」失败：'
              '${_statusText(r.status)}');
        }
        if (r.body.length < 8) break;
        final bufOff = _u16(r.body, 2);
        final bufLen = _u32(r.body, 4);
        if (bufLen == 0 || bufOff < 64 || bufOff - 64 + bufLen > r.body.length) {
          break;
        }
        final buf =
            Uint8List.sublistView(r.body, bufOff - 64, bufOff - 64 + bufLen);
        final entries = _parseDirEntries(buf);
        for (final e in entries) {
          if (e.name == '.' || e.name == '..') continue;
          final id = parent.isEmpty ? e.name : '$parent/${e.name}';
          out.add(CloudFile(id, e.name, e.isDir ? 0 : e.size, e.isDir));
        }
        if (entries.isEmpty) break;
      }
      out.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return out;
    } finally {
      await closeHandle(h);
    }
  }

  /// 读一段文件数据；返回实际字节（EOF 时可能短于请求，
  /// STATUS_END_OF_FILE 返回空）。分块大小受 MaxReadSize
  /// 与当前信用额度双重限制，CreditCharge 随之计算，
  /// MessageId 按 charge 步进（_request 内处理）。
  Future<Uint8List> readChunk(_Handle h, int offset, int length) async {
    var want = length;
    if (want > _maxRead) want = _maxRead;
    if (want > 1024 * 1024) want = 1024 * 1024;
    final maxByCredits = (_credits < 1 ? 1 : _credits) * 65536;
    if (want > maxByCredits) want = maxByCredits;
    if (want <= 0) want = 65536;
    final charge = (want - 1) ~/ 65536 + 1;
    final body = (_W()
          ..u16(49) // StructureSize
          ..u8(0) // Padding
          ..u8(0) // Flags
          ..u32(want) // Length
          ..u64(offset) // Offset
          ..bytes(h.fileId)
          ..u32(0) // MinimumCount
          ..u32(0) // Channel
          ..u32(0) // RemainingBytes
          ..u16(0) // ReadChannelInfoOffset
          ..u16(0) // ReadChannelInfoLength
          ..u8(0)) // Buffer 占位
        .done();
    final r = await _request(_cmdRead, body,
        creditCharge: charge, sign: _shouldSign);
    if (r.status == _statusEndOfFile) return Uint8List(0);
    if (r.status != _statusSuccess) {
      throw Exception('SMB 读取文件失败（偏移 $offset）：'
          '${_statusText(r.status)}');
    }
    if (r.body.length < 16) {
      throw Exception('SMB 读取失败：Read 响应格式不对');
    }
    final dataOff = r.body[2];
    final dataLen = _u32(r.body, 4);
    if (dataOff < 64 || dataOff - 64 + dataLen > r.body.length) {
      throw Exception('SMB 读取失败：Read 响应数据区越界');
    }
    return Uint8List.sublistView(
        r.body, dataOff - 64, dataOff - 64 + dataLen);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub?.cancel();
    _socket?.destroy();
    _socket = null;
  }
}

class _DirEntry {
  final String name;
  final int size;
  final bool isDir;
  const _DirEntry(this.name, this.size, this.isDir);
}

/// 解析 FileIdBothDirectoryInformation 条目链。
List<_DirEntry> _parseDirEntries(Uint8List buf) {
  final out = <_DirEntry>[];
  var o = 0;
  while (o + 104 <= buf.length) {
    final next = _u32(buf, o);
    final eof = _u64(buf, o + 40);
    final attrs = _u32(buf, o + 56);
    final nameLen = _u32(buf, o + 60);
    if (o + 104 + nameLen > buf.length) break;
    final name = _fromUtf16le(buf, o + 104, nameLen);
    if (name.isNotEmpty) {
      out.add(_DirEntry(name, eof, (attrs & 0x10) != 0));
    }
    if (next == 0) break;
    o += next;
  }
  return out;
}

// ================= 本地 HTTP Range 代理 =================

class _ProxyEntry {
  final _Cred cred;
  final String path;
  final int size;
  final String name;
  const _ProxyEntry(this.cred, this.path, this.size, this.name);
}

class _SmbProxy {
  static HttpServer? _server;
  static int _port = 0;
  static final Map<String, _ProxyEntry> _entries = {};

  static Future<void> ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    _server!.listen(_handle, onError: (_) {});
  }

  static String register(_Cred cred, String path, int size, String name) {
    final token = _hex(_randBytes(16));
    _entries[token] = _ProxyEntry(cred, path, size, name);
    // 只保留最近若干登记，避免长期累积凭据引用。
    while (_entries.length > 32) {
      _entries.remove(_entries.keys.first);
    }
    return 'http://127.0.0.1:$_port/smb/$token';
  }

  static String _contentType(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    if (lower.endsWith('.ts') || lower.endsWith('.m2ts')) {
      return 'video/mp2t';
    }
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.m4a') || lower.endsWith('.aac')) return 'audio/mp4';
    return 'application/octet-stream';
  }

  static Future<void> _handle(HttpRequest req) async {
    final resp = req.response;
    try {
      final parts = req.uri.pathSegments;
      final entry =
          parts.length == 2 && parts[0] == 'smb' ? _entries[parts[1]] : null;
      if (entry == null) {
        resp.statusCode = HttpStatus.notFound;
        await resp.close();
        return;
      }
      var size = entry.size;
      var start = 0;
      var end = size - 1;
      var partial = false;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null && size > 0) {
        final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range.trim());
        if (m != null) {
          final s = m.group(1) ?? '';
          final e = m.group(2) ?? '';
          if (s.isEmpty && e.isNotEmpty) {
            final suffix = int.parse(e);
            start = suffix >= size ? 0 : size - suffix;
          } else if (s.isNotEmpty) {
            start = int.parse(s);
            end = e.isEmpty ? size - 1 : int.parse(e);
          }
          if (start > end || start >= size) {
            resp.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            resp.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
            await resp.close();
            return;
          }
          if (end >= size) end = size - 1;
          partial = true;
        }
      }

      // 每请求独立 SMB 连接：播放器并发 Range 互不干扰。
      final conn = await _SmbConn.open(entry.cred);
      try {
        final h = await conn.create(entry.path, isDir: false);
        try {
          if (h.endOfFile > 0 && h.endOfFile != size) {
            // 文件大小变了：以服务器现值为准重算范围尾。
            size = h.endOfFile;
            if (!partial || end >= size) end = size - 1;
            if (start >= size) {
              resp.statusCode = HttpStatus.requestedRangeNotSatisfiable;
              resp.headers
                  .set(HttpHeaders.contentRangeHeader, 'bytes */$size');
              await resp.close();
              return;
            }
          }
          final length = size == 0 ? 0 : end - start + 1;
          resp.statusCode =
              partial ? HttpStatus.partialContent : HttpStatus.ok;
          resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          resp.headers.contentType =
              ContentType.parse(_contentType(entry.name));
          resp.headers.contentLength = length;
          if (partial) {
            resp.headers.set(HttpHeaders.contentRangeHeader,
                'bytes $start-$end/$size');
          }
          if (req.method == 'HEAD' || length == 0) {
            await resp.close();
            return;
          }
          var offset = start;
          var remaining = length;
          while (remaining > 0) {
            final chunk =
                await conn.readChunk(h, offset, remaining);
            if (chunk.isEmpty) break; // 服务器提前 EOF
            resp.add(chunk);
            offset += chunk.length;
            remaining -= chunk.length;
            await resp.flush();
          }
          await resp.close();
        } finally {
          await conn.closeHandle(h);
        }
      } finally {
        await conn.close();
      }
    } catch (e) {
      // 头已发出时只能断开；未发出时回 502 带中文原因。
      try {
        resp.statusCode = HttpStatus.badGateway;
        resp.headers.contentType = ContentType.text;
        resp.write('$e');
        await resp.close();
      } catch (_) {
        try {
          await resp.close();
        } catch (_) {}
      }
    }
  }
}

// ================= 协议级自测 =================

List<String> _selfTest() {
  final passed = <String>[];
  void check(String name, bool ok) {
    if (!ok) throw Exception('SMB 自测失败：$name');
    passed.add(name);
  }

  // 1) MD4 / NT hash 已知向量：MD4(UTF16LE("Password"))
  check(
      'MD4 NT hash 向量',
      _hex(_md4(_utf16le('Password'))) ==
          'a4f49c406510bdcab6824ee7c30fd852');

  // 2) MS-NLMP 4.2 官方示例：User/Domain/Password，
  // ServerChallenge=0123456789abcdef，ClientChallenge=aa*8，
  // 时间 0，TargetInfo=NB域名 Domain + NB计算机名 Server。
  final ntowf = _ntowfv2('User', 'Domain', 'Password');
  check('NTOWFv2 向量',
      _hex(ntowf) == '0c868a403bfd7a93a3001ef22ef02e3f');
  Uint8List av(int id, String v) {
    final b = _utf16le(v);
    return (_W()
          ..u16(id)
          ..u16(b.length)
          ..bytes(b))
        .done();
  }

  final ti = Uint8List.fromList(
      [...av(2, 'Domain'), ...av(1, 'Server'), 0, 0, 0, 0]);
  final blob = (_W()
        ..u8(1)
        ..u8(1)
        ..u16(0)
        ..u32(0)
        ..u64(0)
        ..bytes(Uint8List.fromList(List.filled(8, 0xaa)))
        ..u32(0)
        ..bytes(ti)
        ..u32(0))
      .done();
  final serverChallenge =
      Uint8List.fromList([0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]);
  final proof = _hmacMd5(ntowf, [...serverChallenge, ...blob]);
  check('NTLMv2 NTProofStr 向量（MS-NLMP 示例）',
      _hex(proof) == '68cd0ab851e51c96aabc927bebef6a1c');
  check('NTLMv2 SessionBaseKey 向量',
      _hex(_hmacMd5(ntowf, proof)) ==
          '8de40ccadbc14a82f15cb0ad0de95ca3');

  // 3) RC4 已知向量：Key/Plaintext -> BBF316E8D940AF0AD3
  check(
      'RC4 向量',
      _hex(_rc4(utf8.encode('Key'), utf8.encode('Plaintext'))) ==
          'bbf316e8d940af0ad3');

  // 4) pointycastle 无单 DES 引擎，DESede 三段同钥 = 单 DES：
  // key 0123456789ABCDEF，"Now is t" -> 3FA40E8A984D4815。
  final desKey = Uint8List.fromList(
      [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]);
  final desede = pc.DESedeEngine()
    ..init(
        true,
        pc.KeyParameter(
            Uint8List.fromList([...desKey, ...desKey, ...desKey])));
  final desOut = Uint8List(8);
  desede.processBlock(utf8.encode('Now is t'), 0, desOut, 0);
  check('DESede 同钥模拟单 DES 向量',
      _hex(desOut) == '3fa40e8a984d4815');

  // 5) NTLM Type1 构造 + SPNEGO 包裹/抠出往返。
  final type1 = _ntlmType1('Domain');
  check(
      'NTLM Type1 头',
      _bytesEq(type1.sublist(0, 8), [...utf8.encode('NTLMSSP'), 0]) &&
          _u32(type1, 8) == 1 &&
          (_u32(type1, 12) & _ntlmExtended) != 0);
  final wrapped = _spnegoInit(type1);
  check('SPNEGO NegTokenInit 包裹/抠出往返',
      _bytesEq(_extractNtlm(wrapped) ?? [], type1));

  // 6) 合成 Type2 -> Type3：字段偏移、MIC、KEY_EXCH 解密往返。
  final type2 = (_W()
        ..bytes(utf8.encode('NTLMSSP'))
        ..u8(0)
        ..u32(2)
        ..u16(12) // TargetName len ("Domain" utf16)
        ..u16(12)
        ..u32(56) // TargetName offset
        ..u32(_ntlmClientFlags) // NegotiateFlags
        ..bytes(serverChallenge)
        ..zeros(8) // Reserved
        ..u16(ti.length)
        ..u16(ti.length)
        ..u32(56 + 12) // TargetInfo offset
        ..u8(10)
        ..u8(0)
        ..u16(19045)
        ..zeros(3)
        ..u8(15)
        ..bytes(_utf16le('Domain'))
        ..bytes(ti))
      .done();
  final ch = _parseNtlmType2(type2);
  check(
      'NTLM Type2 解析',
      ch.targetName == 'Domain' &&
          _bytesEq(ch.serverChallenge, serverChallenge) &&
          _bytesEq(ch.targetInfo, ti));
  const cred = _Cred('nas', 445, 'share', 'User', 'Password', 'Domain');
  final fixedKey = Uint8List.fromList(List.generate(16, (i) => i));
  final auth = _ntlmType3(
    cred: cred,
    ch: ch,
    type1: type1,
    type2Raw: type2,
    clientChallenge: Uint8List.fromList(List.filled(8, 0xaa)),
    exportedKey: fixedKey,
  );
  final t3 = auth.type3;
  check('NTLM Type3 头与导出密钥',
      _u32(t3, 8) == 3 && _bytesEq(auth.exportedSessionKey, fixedKey));
  // NtChallengeResponse 字段在偏移 20，内容应以 NTProofStr 开头
  // （blob 含 MIC 标志 AV，与第 2 项纯向量不同，只验结构）。
  final ntLen = _u16(t3, 20);
  final ntOff = _u32(t3, 24);
  check('NTLM Type3 NT 应答结构',
      ntLen > 16 + 28 && ntOff + ntLen <= t3.length && t3[ntOff + 16] == 1);
  // EncryptedRandomSessionKey 字段在偏移 52，RC4(SessionBaseKey)
  // 解密应还原 fixedKey——但 SessionBaseKey 依赖含 MIC 标志的
  // blob，这里用 Type3 内的 proof 重算验证自洽。
  final proofInT3 = Uint8List.sublistView(t3, ntOff, ntOff + 16);
  final baseKey = _hmacMd5(ntowf, proofInT3);
  final keyLen = _u16(t3, 52);
  final keyOff = _u32(t3, 56);
  check(
      'NTLM KEY_EXCH/RC4 会话密钥往返',
      keyLen == 16 &&
          _bytesEq(
              _rc4(baseKey, Uint8List.sublistView(t3, keyOff, keyOff + 16)),
              fixedKey));
  // MIC 自洽：清零 MIC 后重算应等于包内 MIC。
  final micInT3 = Uint8List.sublistView(t3, 72, 88);
  final zeroed = Uint8List.fromList(t3)..fillRange(72, 88, 0);
  check(
      'NTLM MIC 自洽',
      _bytesEq(
          _hmacMd5(fixedKey, [...type1, ...type2, ...zeroed]), micInT3));

  // 7) SMB2 签名往返（HMAC-SHA256 前 16 字节，签名区清零）。
  final packet = Uint8List(64 + 36);
  packet.setRange(0, 4, const [0xfe, 0x53, 0x4d, 0x42]);
  final sig = cr.Hmac(cr.sha256, fixedKey)
      .convert(packet)
      .bytes
      .sublist(0, 16);
  packet.setRange(48, 64, sig);
  final verify = Uint8List.fromList(packet)..fillRange(48, 64, 0);
  check(
      'SMB2 HMAC-SHA256 签名往返',
      _bytesEq(
          cr.Hmac(cr.sha256, fixedKey)
              .convert(verify)
              .bytes
              .sublist(0, 16),
          sig));

  // 8) QueryDirectory 条目链解析（合成两条：目录 + 文件）。
  Uint8List dirEntry(String name, int size, int attrs, bool last) {
    final nameB = _utf16le(name);
    final total = 104 + nameB.length;
    final padded = (total + 7) & ~7;
    final w = _W()
      ..u32(last ? 0 : padded) // NextEntryOffset
      ..u32(0) // FileIndex
      ..u64(0) // Creation
      ..u64(0) // LastAccess
      ..u64(0) // LastWrite
      ..u64(0) // Change
      ..u64(size) // EndOfFile
      ..u64(size) // AllocationSize
      ..u32(attrs) // FileAttributes
      ..u32(nameB.length) // FileNameLength
      ..u32(0) // EaSize
      ..u8(0) // ShortNameLength
      ..u8(0)
      ..zeros(24) // ShortName
      ..u16(0) // Reserved2
      ..u64(0) // FileId
      ..bytes(nameB);
    final b = w.done();
    return Uint8List.fromList([...b, ...Uint8List(padded - b.length)]);
  }

  final entries = _parseDirEntries(Uint8List.fromList([
    ...dirEntry('电影', 0, 0x10, false),
    ...dirEntry('a.mkv', 123456789, 0x20, true),
  ]));
  check(
      'QueryDirectory 条目解析（中文名/目录/大小）',
      entries.length == 2 &&
          entries[0].name == '电影' &&
          entries[0].isDir &&
          entries[1].name == 'a.mkv' &&
          entries[1].size == 123456789 &&
          !entries[1].isDir);

  // 9) UTF-16LE 往返 + 凭据解析容忍写法。
  check('UTF-16LE 往返', _fromUtf16le(_utf16le('共享aB')) == '共享aB');
  final parsed = _Cred.parse({
    'host': r'\\192.168.1.10\Media',
    'user': r'WORKGROUP\fujii',
    'pass': 'x',
  });
  check(
      '凭据解析（UNC + DOMAIN\\user）',
      parsed.host == '192.168.1.10' &&
          parsed.share == 'Media' &&
          parsed.domain == 'WORKGROUP' &&
          parsed.user == 'fujii' &&
          parsed.port == 445);

  return passed;
}
