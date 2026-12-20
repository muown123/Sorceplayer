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

  /// 本构建真正注入了原生侧、可被自动切换选中的内核。
  /// KSPlayer/AetherEngine 桥已写但 CI 尚未注入：自动切换
  /// 绝不进它们（旧版 available 只看平台，系统→MPV 失败后
  /// 又进 Aether→KS 两个未注入内核，最终报错只剩 KS 未注入，
  /// 把直链/转码的真实失败原因全盖掉）。注入落地后把对应
  /// 内核加回这里即可。手动在播放页选仍可试（失败自动回退）。
  bool get autoAvailable =>
      this == PlayerKernel.system || this == PlayerKernel.mpv;

  /// 切换提示用短名（提示要小、≤3 秒，不用全称长句）。
  String get shortLabel => switch (this) {
        PlayerKernel.system => '系统',
        PlayerKernel.mpv => 'MPV',
        PlayerKernel.ksplayer => 'KSPlayer',
        PlayerKernel.aether => 'Aether',
      };

  static PlayerKernel fromId(String? id) => PlayerKernel.values
      .firstWhere((k) => k.id == id, orElse: () => PlayerKernel.system);
}

class PlayerKernelSetting {
  static const _key = 'setting_player_kernel';
  static PlayerKernel _cached = PlayerKernel.system;
  static bool _loaded = false;

  /// 默认内核：选了未注入的 KS/Aether 时回退 MPV，不让
  /// 起播先撞一次未注入错误再切换；平台不可用回退系统。
  static PlayerKernel get current => !_cached.available
      ? PlayerKernel.system
      : _cached.autoAvailable
          ? _cached
          : PlayerKernel.mpv;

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
