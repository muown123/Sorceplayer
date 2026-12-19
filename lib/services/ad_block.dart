import 'package:shared_preferences/shared_preferences.dart';

/// 插件/HLS 广告屏蔽：开关、已知广告域名、广告线路判定。
///
/// 保守原则：只删「明确是广告」的线路/分段；拿不准一律保留，
/// 播放失败仍有原地址直连兜底（见 HlsProxy.prepare）。
class AdBlock {
  static const _key = 'setting_ad_block_enabled';

  /// 内存缓存（默认开）：Vod.episodes 等同步路径直接读，
  /// main() 启动时 load() 一次，设置页切换时 save() 更新。
  static bool enabled = true;
  static bool _loaded = false;

  static Future<bool> load() async {
    if (_loaded) return enabled;
    final prefs = await SharedPreferences.getInstance();
    enabled = prefs.getBool(_key) ?? true;
    _loaded = true;
    return enabled;
  }

  static Future<void> save(bool v) async {
    enabled = v;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, v);
  }

  /// 已知广告/追踪域名后缀（分片或线路地址命中即强广告信号）。
  static const _adHostSuffixes = <String>[
    'doubleclick.net',
    'googlesyndication.com',
    'googleadservices.com',
    'google-analytics.com',
    'adnxs.com',
    'adsrvr.org',
    'rubiconproject.com',
    'pubmatic.com',
    'openx.net',
    'taboola.com',
    'outbrain.com',
    'criteo.com',
    'criteo.net',
    'amazon-adsystem.com',
    'media.net',
    'smartadserver.com',
    'adform.net',
    'teads.tv',
    'spotxchange.com',
    'spotx.tv',
    'liverail.com',
    'freewheel.tv',
    'innovid.com',
    'moatads.com',
    'adsafeprotected.com',
    'scorecardresearch.com',
    'advertising.com',
    'adtech.de',
    'yieldmo.com',
    'sharethrough.com',
    'indexww.com',
    'casalemedia.com',
    'contextweb.com',
    'lijit.com',
    'sovrn.com',
    '33across.com',
    'triplelift.com',
    'gumgum.com',
    'seedtag.com',
    'vidazoo.com',
    'connatix.com',
    'aniview.com',
    'primis.tech',
    'ex.co',
    'playwire.com',
    'brid.tv',
    'springserve.com',
    'adswizz.com',
    'megaphone.fm',
    'art19.com',
    'omny.fm',
    'audioboom.com',
    // 国内常见广告/统计
    'tanx.com',
    'alimama.com',
    'mmstat.com',
    'cnzz.com',
    'umeng.com',
    'umengcloud.com',
    'talkingdata.com',
    'pangle.io',
    'pangolin-sdk-toutiao.com',
    'gdt.qq.com',
    'e.qq.com',
    'adsame.com',
    'miaozhen.com',
    'admaster.com.cn',
    'irs01.com',
    'gridsumdissector.com',
  ];

  /// host 本身带广告语义的标签（ads.example.com / ad-server.*）。
  static bool _hostLooksAd(String host) {
    for (final label in host.split('.')) {
      if (label == 'ad' ||
          label == 'ads' ||
          label == 'advert' ||
          label == 'adserver' ||
          label == 'adservice' ||
          label == 'adx' ||
          label == 'ssp' ||
          label == 'dsp' ||
          label.startsWith('ads-') ||
          label.startsWith('ad-') ||
          label.endsWith('-ads')) {
        return true;
      }
    }
    return false;
  }

  /// URL 是否命中已知广告域名（强信号，可单独判广告）。
  static bool isAdUrl(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return false;
    if (_hostLooksAd(host)) return true;
    for (final suffix in _adHostSuffixes) {
      if (host == suffix || host.endsWith('.$suffix')) return true;
    }
    return false;
  }

  /// URL 路径带广告语义（弱信号，需配合 discontinuity/时长等）。
  static bool urlPathLooksAd(String url) {
    final path = (Uri.tryParse(url)?.path ?? '').toLowerCase();
    return path.contains('/ads/') ||
        path.contains('/ad/') ||
        path.contains('/advert') ||
        path.contains('preroll') ||
        path.contains('midroll') ||
        path.contains('postroll') ||
        path.contains('/vast') ||
        path.contains('vpaid') ||
        path.contains('/sponsor') ||
        path.contains('/promo/') ||
        path.contains('_ad_') ||
        path.contains('/ad_');
  }

  static bool _nameLooksAd(String name) {
    final n = name.toLowerCase();
    return n.contains('广告') ||
        n.contains('推广') ||
        n.contains('赞助') ||
        n == 'ad' ||
        n == 'ads' ||
        n.contains('advert') ||
        n.contains('preroll');
  }

  /// 过滤插件/CMS 返回的广告线路与广告集。
  /// 线路名是广告、或整条线路集地址全命中广告域名 → 删线路；
  /// 单集名是广告或地址命中广告域名 → 删该集。
  /// 保守兜底：过滤后一条不剩时原样返回，绝不把正片删空。
  static List<(String, List<(String, String)>)> filterLines(
      List<(String, List<(String, String)>)> lines) {
    if (!enabled || lines.isEmpty) return lines;
    final kept = <(String, List<(String, String)>)>[];
    for (final (name, eps) in lines) {
      if (_nameLooksAd(name)) continue;
      if (eps.isNotEmpty && eps.every((e) => isAdUrl(e.$2))) continue;
      final keptEps = eps
          .where((e) => !_nameLooksAd(e.$1) && !isAdUrl(e.$2))
          .toList();
      // 集全被判广告但线路名正常：多半误判，保留原集
      kept.add((name, keptEps.isEmpty ? eps : keptEps));
    }
    return kept.isEmpty ? lines : kept;
  }
}
