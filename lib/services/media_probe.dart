import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// 媒体信息深探测：HLS 单档清单没声明分辨率/编码时，拉首个
/// 分片（TS 解析 PMT+SPS，fMP4 解析 init box）补全；mp4/mov
/// 直链 Range 拉 moov 解析 box。只读头部几百 KB，不下本体。
/// 拿不到的字段保持空/0，界面直接不显示，不编造。
class MediaProbe {
  int width = 0;
  int height = 0;
  int bitrateBps = 0;
  int durationSec = 0;
  int sizeBytes = 0;
  int channels = 0;
  int sampleRate = 0;
  int bitDepth = 0;
  double frameRate = 0;
  String videoCodec = '';
  String audioCodec = '';
  String profile = '';
  String range = '';
  int dvProfile = 0; // 杜比视界 Profile（5/7/8…），0=无/未知
  int dvLevel = 0;
  int dvCompat = -1; // bl_signal_compatibility_id：0 无兼容 1 HDR10 2 SDR 4 HLG

  bool get isDolbyVision => dvProfile > 0 || videoCodec == '杜比视界';

  /// 杜比视界显示名：Profile 8 按兼容层细分为 8.1/8.2/8.4。
  String get dvLabel {
    if (!isDolbyVision) return '';
    final prof = dvProfile == 8
        ? switch (dvCompat) { 1 => '8.1', 2 => '8.2', 4 => '8.4', _ => '8' }
        : '$dvProfile';
    final compat = switch (dvCompat) {
      1 => 'HDR10 兼容',
      2 => 'SDR 兼容',
      4 => 'HLG 兼容',
      _ => '',
    };
    return [
      '杜比视界',
      if (dvProfile > 0) 'Profile $prof',
      if (compat.isNotEmpty) compat,
      // AVPlayer 只认单层 P5/P8；P7 双层（蓝光原盘）明确标注，
      // 免得用户以为能点亮杜比视界。
      if (dvProfile == 7) '双层，iOS 不支持杜比视界、按 HDR10 播放',
    ].join(' · ');
  }

  bool get hasVideo => width > 0 || videoCodec.isNotEmpty;
}

class MediaProbeService {
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
      'Mobile/15E148 Safari/604.1';

  static Map<String, String> _headers(Map<String, String> h) =>
      {'User-Agent': _ua, ...h};

  /// Range 拉一段字节；服务器忽略 Range 时读满上限就断开。
  /// 返回（字节，总大小；总大小拿不到为 0）。
  static Future<(Uint8List, int)> _fetchRange(
      String url, Map<String, String> headers, int start, int end) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(
            {..._headers(headers), 'Range': 'bytes=$start-$end'});
      final resp =
          await client.send(req).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      var total = 0;
      final range = resp.headers['content-range'] ?? '';
      final m = RegExp(r'/(\d+)\s*$').firstMatch(range);
      if (m != null) total = int.tryParse(m.group(1)!) ?? 0;
      if (total == 0 && resp.statusCode == 200 && start == 0) {
        total = int.tryParse(resp.headers['content-length'] ?? '') ?? 0;
      }
      final cap = end - start + 1;
      final bytes = BytesBuilder();
      await for (final chunk
          in resp.stream.timeout(const Duration(seconds: 10))) {
        bytes.add(chunk);
        if (bytes.length >= cap) break;
      }
      var out = bytes.toBytes();
      if (out.length > cap) out = out.sublist(0, cap);
      return (out, total);
    } finally {
      client.close();
    }
  }

  static Future<String> _fetchText(
      String url, Map<String, String> headers) async {
    final (bytes, _) = await _fetchRange(url, headers, 0, 512 * 1024 - 1);
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _resolve(String base, String rel) {
    try {
      return Uri.parse(base).resolve(rel.trim()).toString();
    } catch (_) {
      return rel.trim();
    }
  }

  /// HLS：master 先选最高档 variant 清单，再探首分片。
  /// [playlistText] 是已拉到的清单文本（master 或 media 均可）。
  static Future<MediaProbe> probeHls(String playlistUrl,
      String playlistText, Map<String, String> headers) async {
    final probe = MediaProbe();
    var text = playlistText;
    var baseUrl = playlistUrl;
    // master：找 BANDWIDTH 最高档的 variant 清单
    if (text.contains('#EXT-X-STREAM-INF')) {
      var bestBw = -1;
      String? bestUri;
      final lines = text.split('\n');
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i].trim();
        if (!l.startsWith('#EXT-X-STREAM-INF')) continue;
        final bw = int.tryParse(
                RegExp(r'(?:^|,)BANDWIDTH=(\d+)').firstMatch(l)?.group(1) ??
                    '') ??
            0;
        // CODECS="dvh1.08.06,..."：杜比视界 Profile/Level
        final dv = RegExp(r'dv[he]1\.(\d+)\.(\d+)').firstMatch(l);
        if (dv != null && probe.dvProfile == 0) {
          probe.dvProfile = int.tryParse(dv.group(1)!) ?? 0;
          probe.dvLevel = int.tryParse(dv.group(2)!) ?? 0;
          if (probe.videoCodec.isEmpty) probe.videoCodec = '杜比视界';
        }
        for (var j = i + 1; j < lines.length; j++) {
          final u = lines[j].trim();
          if (u.isEmpty || u.startsWith('#')) continue;
          if (bw >= bestBw) {
            bestBw = bw;
            bestUri = u;
          }
          break;
        }
      }
      if (bestUri != null) {
        if (bestBw > 0) probe.bitrateBps = bestBw;
        baseUrl = _resolve(playlistUrl, bestUri);
        text = await _fetchText(baseUrl, headers);
      }
    }
    // media playlist：时长、分片、init
    var totalSec = 0.0;
    String? firstSeg;
    var firstSegSec = 0.0;
    String? mapUri;
    double? pendingInf;
    for (final raw in text.split('\n')) {
      final l = raw.trim();
      if (l.startsWith('#EXT-X-MAP:')) {
        mapUri = RegExp(r'URI="([^"]*)"').firstMatch(l)?.group(1);
      } else if (l.startsWith('#EXTINF:')) {
        pendingInf =
            double.tryParse(l.substring(8).split(',').first.trim()) ?? 0;
        totalSec += pendingInf;
      } else if (l.isNotEmpty && !l.startsWith('#')) {
        firstSeg ??= l;
        if (firstSegSec == 0 && pendingInf != null) {
          firstSegSec = pendingInf;
        }
        pendingInf = null;
      }
    }
    if (totalSec > 0) probe.durationSec = totalSec.round();
    if (mapUri != null && mapUri.isNotEmpty) {
      // fMP4：init 段 box 里有编码/分辨率/声道
      try {
        final (bytes, _) = await _fetchRange(
            _resolve(baseUrl, mapUri), headers, 0, 512 * 1024 - 1);
        _parseMp4Boxes(bytes, probe);
      } catch (_) {}
    }
    if (firstSeg != null) {
      final segUrl = _resolve(baseUrl, firstSeg);
      try {
        final (bytes, segTotal) =
            await _fetchRange(segUrl, headers, 0, 1024 * 1024 - 1);
        if (bytes.length >= 188 && bytes[0] == 0x47) {
          _parseTs(bytes, probe);
        } else if (!probe.hasVideo) {
          _parseMp4Boxes(bytes, probe);
        }
        // 分片大小/时长估码率（清单没声明时）
        if (probe.bitrateBps == 0 && segTotal > 0 && firstSegSec > 0) {
          probe.bitrateBps = (segTotal * 8 / firstSegSec).round();
        }
      } catch (_) {}
    }
    return probe;
  }

  /// mp4/mov/m4v 直链：拉头部 moov，没有再拉尾部。
  static Future<MediaProbe> probeMp4(
      String url, Map<String, String> headers) async {
    final probe = MediaProbe();
    final (head, total) =
        await _fetchRange(url, headers, 0, 2 * 1024 * 1024 - 1);
    probe.sizeBytes = total;
    _parseMp4Boxes(head, probe);
    if (!probe.hasVideo && total > head.length) {
      final start = total - 2 * 1024 * 1024;
      final (tail, _) = await _fetchRange(
          url, headers, start < 0 ? 0 : start, total - 1);
      _parseMp4Boxes(tail, probe);
    }
    if (probe.bitrateBps == 0 &&
        probe.sizeBytes > 0 &&
        probe.durationSec > 0) {
      probe.bitrateBps =
          (probe.sizeBytes * 8 / probe.durationSec).round();
    }
    return probe;
  }

  // ---------- MP4 box ----------

  static int _u32(Uint8List b, int o) =>
      (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
  static int _u16(Uint8List b, int o) => (b[o] << 8) | b[o + 1];

  static void _parseMp4Boxes(Uint8List b, MediaProbe p) {
    _walkBoxes(b, 0, b.length, p, 0);
  }

  static const _containers = {
    'moov', 'trak', 'mdia', 'minf', 'stbl', 'edts', 'dinf', 'udta',
    'moof', 'traf',
  };

  static void _walkBoxes(
      Uint8List b, int start, int end, MediaProbe p, int depth) {
    if (depth > 8) return;
    var o = start;
    while (o + 8 <= end && o + 8 <= b.length) {
      var size = _u32(b, o);
      final type = String.fromCharCodes(b.sublist(o + 4, o + 8));
      var header = 8;
      if (size == 1 && o + 16 <= b.length) {
        size = (_u32(b, o + 8) << 32) | _u32(b, o + 12);
        header = 16;
      } else if (size == 0) {
        size = end - o;
      }
      if (size < header) break;
      final boxEnd = (o + size).clamp(o, b.length);
      final body = o + header;
      if (_containers.contains(type)) {
        _walkBoxes(b, body, boxEnd, p, depth + 1);
      } else if (type == 'meta') {
        _walkBoxes(b, body + 4, boxEnd, p, depth + 1);
      } else if (type == 'mvhd' && body + 20 <= boxEnd) {
        final version = b[body];
        final tsOff = version == 1 ? body + 20 : body + 12;
        final durOff = version == 1 ? body + 24 : body + 16;
        if (durOff + (version == 1 ? 8 : 4) <= boxEnd) {
          final timescale = _u32(b, tsOff);
          final dur = version == 1
              ? (_u32(b, durOff) << 32) | _u32(b, durOff + 4)
              : _u32(b, durOff);
          if (timescale > 0 && dur > 0) {
            p.durationSec = (dur / timescale).round();
          }
        }
      } else if (type == 'tkhd' && boxEnd - body >= 8) {
        // 末尾 8 字节：width/height 16.16 定点
        final w = _u32(b, boxEnd - 8) >> 16;
        final h = _u32(b, boxEnd - 4) >> 16;
        if (w > 0 && h > 0 && w <= 16384 && h <= 16384) {
          if (w * h > p.width * p.height) {
            p.width = w;
            p.height = h;
          }
        }
      } else if (type == 'stsd' && body + 8 <= boxEnd) {
        _parseStsd(b, body + 8, boxEnd, p);
      }
      if (size == 0) break;
      o += size;
    }
  }

  static void _parseStsd(Uint8List b, int start, int end, MediaProbe p) {
    var o = start;
    while (o + 8 <= end && o + 8 <= b.length) {
      var size = _u32(b, o);
      final type = String.fromCharCodes(b.sublist(o + 4, o + 8));
      if (size < 8) break;
      final boxEnd = (o + size).clamp(o, b.length);
      const videoTypes = {
        'avc1': 'H.264', 'avc3': 'H.264', 'hvc1': 'HEVC',
        'hev1': 'HEVC', 'av01': 'AV1', 'vp09': 'VP9',
        'mp4v': 'MPEG-4', 'dvh1': '杜比视界', 'dvhe': '杜比视界',
      };
      const audioTypes = {
        'mp4a': 'AAC', 'ac-3': 'AC-3', 'ec-3': 'E-AC-3',
        'Opus': 'Opus', 'fLaC': 'FLAC', 'alac': 'ALAC',
      };
      if (videoTypes.containsKey(type)) {
        p.videoCodec = videoTypes[type]!;
        if (o + 36 <= boxEnd) {
          final w = _u16(b, o + 32);
          final h = _u16(b, o + 34);
          if (w > 0 && h > 0) {
            p.width = w;
            p.height = h;
          }
        }
        // 子 box：avcC/hvcC 配置、colr 色彩
        _walkSampleChildren(b, o + 78, boxEnd, p);
      } else if (audioTypes.containsKey(type)) {
        if (p.audioCodec.isEmpty) p.audioCodec = audioTypes[type]!;
        if (o + 36 <= boxEnd) {
          final ch = _u16(b, o + 24);
          final rate = _u32(b, o + 32) >> 16;
          if (ch > 0 && ch <= 32) p.channels = ch;
          if (rate >= 8000 && rate <= 192000) p.sampleRate = rate;
        }
        _walkSampleChildren(b, o + 36, boxEnd, p);
      }
      o += size;
    }
  }

  static void _walkSampleChildren(
      Uint8List b, int start, int end, MediaProbe p) {
    var o = start;
    while (o + 8 <= end && o + 8 <= b.length) {
      final size = _u32(b, o);
      final type = String.fromCharCodes(b.sublist(o + 4, o + 8));
      if (size < 8) break;
      final boxEnd = (o + size).clamp(o, b.length);
      if (type == 'avcC' && o + 12 <= boxEnd) {
        final profileIdc = b[o + 9];
        final levelIdc = b[o + 11];
        p.profile = switch (profileIdc) {
          66 => 'Baseline',
          77 => 'Main',
          88 => 'Extended',
          100 => 'High',
          110 => 'High 10',
          122 => 'High 4:2:2',
          244 => 'High 4:4:4',
          _ => 'Profile $profileIdc',
        };
        if (levelIdc > 0) {
          p.profile =
              '${p.profile} L${(levelIdc / 10).toStringAsFixed(1)}';
        }
        if (profileIdc == 110) p.bitDepth = 10;
      } else if (type == 'hvcC' && o + 21 <= boxEnd) {
        final profileIdc = b[o + 9] & 0x1F;
        p.profile = switch (profileIdc) {
          1 => 'Main',
          2 => 'Main 10',
          3 => 'Main Still Picture',
          _ => 'Profile $profileIdc',
        };
        if (profileIdc == 2) p.bitDepth = 10;
      } else if ((type == 'dvcC' || type == 'dvvC') && o + 13 <= boxEnd) {
        // DOVIDecoderConfigurationRecord：profile 7bit + level 6bit +
        // rpu/el/bl present + bl_signal_compatibility_id 4bit
        final d = o + 8;
        p.dvProfile = b[d + 2] >> 1;
        p.dvLevel = ((b[d + 2] & 1) << 5) | (b[d + 3] >> 3);
        p.dvCompat = b[d + 4] >> 4;
        if (p.videoCodec.isEmpty || p.videoCodec == 'HEVC') {
          p.videoCodec = '杜比视界';
        }
        p.bitDepth = 10;
      } else if (type == 'colr' && o + 12 <= boxEnd) {
        final kind = String.fromCharCodes(b.sublist(o + 8, o + 12));
        if ((kind == 'nclc' || kind == 'nclx') && o + 18 <= boxEnd) {
          final primaries = _u16(b, o + 12);
          final transfer = _u16(b, o + 14);
          p.range = [
            if (primaries == 9) 'BT.2020' else if (primaries == 1) 'BT.709',
            if (transfer == 16)
              'PQ (HDR10)'
            else if (transfer == 18)
              'HLG'
            else if (transfer == 13)
              'sRGB',
          ].join(' / ');
        }
      } else if (type == 'esds' && o + 16 <= boxEnd) {
        // 粗扫 objectTypeIndication：0x40=AAC
        for (var i = o + 12; i + 1 < boxEnd; i++) {
          if (b[i] == 0x04 && b[i + 2] == 0x40) {
            p.audioCodec = 'AAC';
            break;
          }
        }
      }
      o += size;
    }
  }

  // ---------- MPEG-TS ----------

  static void _parseTs(Uint8List b, MediaProbe p) {
    int? pmtPid;
    final streamTypes = <int, int>{}; // pid -> stream_type
    final spsCandidates = <int>[];
    for (var o = 0; o + 188 <= b.length; o += 188) {
      if (b[o] != 0x47) break;
      final pusi = (b[o + 1] & 0x40) != 0;
      final pid = ((b[o + 1] & 0x1F) << 8) | b[o + 2];
      final adaptation = (b[o + 3] >> 4) & 0x3;
      var payload = o + 4;
      if (adaptation == 2) continue;
      if (adaptation == 3) payload += 1 + b[o + 4];
      if (payload >= o + 188) continue;
      if (pid == 0 && pusi) {
        // PAT：pointer_field 后 table
        var t = payload + 1 + b[payload];
        if (t + 12 <= o + 188 && b[t] == 0x00) {
          final sectionLen = ((b[t + 1] & 0x0F) << 8) | b[t + 2];
          final end = (t + 3 + sectionLen - 4).clamp(t, o + 188);
          t += 8;
          while (t + 4 <= end) {
            final program = _u16(b, t);
            final ppid = ((b[t + 2] & 0x1F) << 8) | b[t + 3];
            if (program != 0) pmtPid = ppid;
            t += 4;
          }
        }
      } else if (pmtPid != null && pid == pmtPid && pusi) {
        var t = payload + 1 + b[payload];
        if (t + 12 <= o + 188 && b[t] == 0x02) {
          final sectionLen = ((b[t + 1] & 0x0F) << 8) | b[t + 2];
          final end = (t + 3 + sectionLen - 4).clamp(t, o + 188);
          final programInfoLen = ((b[t + 10] & 0x0F) << 8) | b[t + 11];
          t += 12 + programInfoLen;
          while (t + 5 <= end) {
            final st = b[t];
            final epid = ((b[t + 1] & 0x1F) << 8) | b[t + 2];
            final esInfoLen = ((b[t + 3] & 0x0F) << 8) | b[t + 4];
            streamTypes[epid] = st;
            t += 5 + esInfoLen;
          }
        }
      } else if (streamTypes.containsKey(pid)) {
        final st = streamTypes[pid]!;
        // PES 头后找 NAL 起始码（H.264 SPS=7）
        if (st == 0x1B) {
          for (var i = payload; i + 4 < o + 188; i++) {
            if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
              final nalType = b[i + 3] & 0x1F;
              if (nalType == 7) spsCandidates.add(i + 4);
            }
          }
        }
      }
    }
    for (final st in streamTypes.values) {
      switch (st) {
        case 0x1B:
          p.videoCodec = 'H.264';
        case 0x24:
          p.videoCodec = 'HEVC';
        case 0x10:
          p.videoCodec = 'MPEG-4';
        case 0x02:
          p.videoCodec = 'MPEG-2';
        case 0x42:
          p.videoCodec = 'AVS';
        case 0xD1:
          p.videoCodec = 'AV1';
        case 0x0F:
        case 0x11:
          if (p.audioCodec.isEmpty) p.audioCodec = 'AAC';
        case 0x03:
        case 0x04:
          if (p.audioCodec.isEmpty) p.audioCodec = 'MP3';
        case 0x06:
        case 0x81:
          if (p.audioCodec.isEmpty) p.audioCodec = 'AC-3';
        case 0x87:
          if (p.audioCodec.isEmpty) p.audioCodec = 'E-AC-3';
        case 0x86:
          if (p.audioCodec.isEmpty) p.audioCodec = 'DTS';
      }
    }
    // AAC ADTS 头取声道/采样率（粗扫）
    if (p.audioCodec == 'AAC' && p.channels == 0) {
      const rates = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
        16000, 12000, 11025, 8000, 7350
      ];
      for (var i = 0; i + 7 < b.length; i++) {
        if (b[i] == 0xFF && (b[i + 1] & 0xF6) == 0xF0) {
          final rateIdx = (b[i + 2] >> 2) & 0x0F;
          final ch = ((b[i + 2] & 0x01) << 2) | ((b[i + 3] >> 6) & 0x03);
          if (rateIdx < rates.length && ch > 0 && ch <= 8) {
            p.sampleRate = rates[rateIdx];
            p.channels = ch == 7 ? 8 : ch;
            break;
          }
        }
      }
    }
    for (final off in spsCandidates) {
      if (_parseSps(b, off, p)) break;
    }
  }

  /// H.264 SPS 解析分辨率/帧率（Exp-Golomb）。
  static bool _parseSps(Uint8List raw, int offset, MediaProbe p) {
    try {
      // 去 emulation prevention 0x000003
      final bytes = <int>[];
      for (var i = offset; i < raw.length && bytes.length < 256; i++) {
        if (i + 2 < raw.length &&
            raw[i] == 0 &&
            raw[i + 1] == 0 &&
            raw[i + 2] == 3) {
          bytes.add(0);
          bytes.add(0);
          i += 2;
        } else {
          bytes.add(raw[i]);
        }
      }
      final r = _BitReader(bytes);
      final profileIdc = r.u(8);
      r.u(8); // constraint flags
      final levelIdc = r.u(8);
      r.ue(); // sps id
      var chromaFormat = 1;
      if ({100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135}
          .contains(profileIdc)) {
        chromaFormat = r.ue();
        if (chromaFormat == 3) r.u(1);
        final bitDepthLuma = r.ue() + 8;
        r.ue(); // bit_depth_chroma
        if (bitDepthLuma > 8) p.bitDepth = bitDepthLuma;
        r.u(1); // qpprime
        if (r.u(1) == 1) {
          // seq_scaling_matrix：跳过（粗略，失败放弃）
          final count = chromaFormat != 3 ? 8 : 12;
          for (var i = 0; i < count; i++) {
            if (r.u(1) == 1) {
              final size = i < 6 ? 16 : 64;
              var last = 8, next = 8;
              for (var j = 0; j < size; j++) {
                if (next != 0) {
                  final delta = r.se();
                  next = (last + delta + 256) % 256;
                }
                last = next == 0 ? last : next;
              }
            }
          }
        }
      }
      r.ue(); // log2_max_frame_num
      final pocType = r.ue();
      if (pocType == 0) {
        r.ue();
      } else if (pocType == 1) {
        r.u(1);
        r.se();
        r.se();
        final cycles = r.ue();
        for (var i = 0; i < cycles; i++) {
          r.se();
        }
      }
      r.ue(); // max_num_ref_frames
      r.u(1); // gaps
      final widthMbs = r.ue() + 1;
      final heightMap = r.ue() + 1;
      final frameMbsOnly = r.u(1);
      if (frameMbsOnly == 0) r.u(1); // mb_adaptive
      r.u(1); // direct_8x8
      var cropL = 0, cropR = 0, cropT = 0, cropB = 0;
      if (r.u(1) == 1) {
        cropL = r.ue();
        cropR = r.ue();
        cropT = r.ue();
        cropB = r.ue();
      }
      final subWidth = chromaFormat == 1 || chromaFormat == 2 ? 2 : 1;
      final subHeight = chromaFormat == 1 ? 2 : 1;
      final cropUnitX = chromaFormat == 0 ? 1 : subWidth;
      final cropUnitY = chromaFormat == 0
          ? 2 - frameMbsOnly
          : subHeight * (2 - frameMbsOnly);
      final w = widthMbs * 16 - (cropL + cropR) * cropUnitX;
      final h = (2 - frameMbsOnly) * heightMap * 16 -
          (cropT + cropB) * cropUnitY;
      if (w < 16 || h < 16 || w > 16384 || h > 16384) return false;
      p.width = w;
      p.height = h;
      p.profile = switch (profileIdc) {
        66 => 'Baseline',
        77 => 'Main',
        100 => 'High',
        110 => 'High 10',
        _ => p.profile,
      };
      if (levelIdc > 0 && p.profile.isNotEmpty) {
        p.profile = '${p.profile} L${(levelIdc / 10).toStringAsFixed(1)}';
      }
      // VUI timing -> fps
      if (r.u(1) == 1) {
        if (r.u(1) == 1) {
          r.u(8);
          if (r.u(1) == 1) {
            r.u(16);
            r.u(16);
          }
        }
        if (r.u(1) == 1) r.u(1);
        if (r.u(1) == 1) {
          r.u(3);
          r.u(1);
          if (r.u(1) == 1) {
            r.u(8);
            r.u(8);
            r.u(8);
          }
        }
        if (r.u(1) == 1) {
          r.ue();
          r.ue();
        }
        if (r.u(1) == 1) {
          final numUnits = r.u(32);
          final timeScale = r.u(32);
          final fixed = r.u(1);
          if (numUnits > 0 && timeScale > 0) {
            final fps = timeScale / (2 * numUnits);
            if (fps >= 1 && fps <= 240) p.frameRate = fps;
          }
          if (fixed == 0 && p.frameRate == 0) {
            // 非固定帧率不硬报
          }
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}

class _BitReader {
  _BitReader(this.bytes);
  final List<int> bytes;
  int _pos = 0;

  int u(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final byteIdx = _pos ~/ 8;
      if (byteIdx >= bytes.length) throw StateError('eof');
      final bit = (bytes[byteIdx] >> (7 - (_pos % 8))) & 1;
      v = (v << 1) | bit;
      _pos++;
    }
    return v;
  }

  int ue() {
    var zeros = 0;
    while (u(1) == 0) {
      zeros++;
      if (zeros > 31) throw StateError('bad ue');
    }
    if (zeros == 0) return 0;
    return (1 << zeros) - 1 + u(zeros);
  }

  int se() {
    final codeNum = ue();
    return codeNum.isOdd ? (codeNum + 1) ~/ 2 : -(codeNum ~/ 2);
  }
}
