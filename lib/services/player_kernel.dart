import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// 播放内核：系统（AVPlayer/ExoPlayer/Windows 系统框架）、
/// MPV（libmpv，media_kit，跨平台软解全格式）、
/// KSPlayer（iOS 原生，AVPlayer+FFmpeg，仅 iOS）、
/// AetherEngine（iOS 原生，FFmpeg 解复用+VideoToolbox+
/// AVPlayer 呈现，杜比视界/Atmos 完整，仅 iOS 17.4+）。
enum PlayerKernel {
  system('system', '系统内核', 'AVPlayer / ExoPlayer 硬解，省电、杜比视界完整；格式受系统限制'),
  mpv('mpv', 'MPV 内核', 'libmpv 全格式软解（mkv/flv/avi/rmvb/webm、DTS 等），iOS/安卓/Windows 通用，包体增大'),
  ksplayer('ksplayer', 'KSPlayer 内核', 'iOS 专用：AVPlayer+FFmpeg，全格式、HDR/杜比视界/字幕轨；仅 iPhone/iPad'),
  aether('aether', 'AetherEngine 内核', 'iOS 17.4+ 专用：FFmpeg 全格式+VideoToolbox 硬解，杜比视界 P5/P7/P8、Atmos、DTS/TrueHD；仅 iPhone/iPad');

  const PlayerKernel(this.id, this.label, this.desc);
  final String id;
  final String label;
  final String desc;

  bool get available =>
      (this != PlayerKernel.ksplayer && this != PlayerKernel.aether) ||
          Platform.isIOS;

  static PlayerKernel fromId(String? id) => PlayerKernel.values
      .firstWhere((k) => k.id == id, orElse: () => PlayerKernel.system);
}

class PlayerKernelSetting {
  static const _key = 'setting_player_kernel';
  static PlayerKernel _cached = PlayerKernel.system;
  static bool _loaded = false;

  static PlayerKernel get current =>
      _cached.available ? _cached : PlayerKernel.system;

  static Future<PlayerKernel> load() async {
    final prefs = await SharedPreferences.getInstance();
    _cached = PlayerKernel.fromId(prefs.getString(_key));
    _loaded = true;
    return current;
  }

  static Future<void> save(PlayerKernel kernel) async {
    _cached = kernel;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, kernel.id);
  }

  /// 播放页起播前确保已读（冷启动直达播放页时设置页没打开过）。
  static Future<PlayerKernel> ensureLoaded() async {
    if (_loaded) return current;
    return load();
  }
}
