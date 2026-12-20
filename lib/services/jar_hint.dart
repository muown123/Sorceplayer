import 'dart:io' show Platform;

/// Jar 爬虫源（type=3、api=csp_xxx）说明与替代提示。
///
/// 事实边界（不要假装能跑）：
/// - iOS 没有 Java 虚拟机，Sorce 无法运行 jar 爬虫，任何
///   订阅里的 csp_ 站在 iPhone/iPad 上都打不开，这不是
///   订阅失效，也不是网络问题。
/// - Android 已接入 jar 引擎（DexClassLoader 加载 spider
///   dex，见 jar_spider.dart + android-jar/ 原生插件），
///   本提示只在非安卓平台出现。
/// - Windows 同样无 jar 引擎。
/// - 服务端转换：jar 只能在有 JVM 的机器上跑，Cloudflare
///   Workers/Pages 跑不了；只有用户自有服务器/电脑常开
///   跑转换服务再暴露 CMS 接口才可行，Sorce 不代跑。
///
/// 能做的：按常见 csp_ 类名识别它原本是干什么的，给出
/// Sorce 里已有的等价入口（网盘登录/AList/本地文件/
/// 播放链接等），或提示找同站的 CMS/drpy/py 版。
class JarHint {
  static bool isJarApi(String api) =>
      api.trim().toLowerCase().startsWith('csp_');

  /// csp_ 后面的类名（原样保留大小写展示）。
  static String className(String api) {
    final t = api.trim();
    return t.length > 4 ? t.substring(4) : t;
  }

  static String get _platform {
    if (Platform.isIOS) return 'iOS 没有 Java 虚拟机，无法运行 jar 爬虫';
    if (Platform.isAndroid) return 'jar 爬虫加载失败';
    return 'Sorce 未接入 jar 引擎，无法运行';
  }

  /// 已知类名的等价替代；返回 null 表示无直接等价。
  static String? alternative(String api) {
    final c = className(api).toLowerCase();
    bool has(List<String> ks) => ks.any(c.contains);
    if (has(['alist'])) {
      return '这是 AList 网盘源：到「点播源 → 网盘 → AList」'
          '填服务器地址添加，效果相同';
    }
    if (has(['115', 'quark', 'uc', 'baidu', 'tianyi', 'guangya',
        'aliyun', 'xunlei', '123pan', 'pikpak', 'pansou', 'pan'])) {
      return '这是网盘类源：到「点播源 → 网盘」登录对应网盘'
          '（光鸭/115/夸克/UC/百度/天翼/PikPak/阿里/123）直接浏览播放';
    }
    if (has(['local', 'file'])) {
      return '这是本地文件源：到「点播源 → 本地文件」添加'
          '本机/相册文件即可';
    }
    if (has(['push'])) {
      return '这是推送播放源：到「点播源 → 播放链接」'
          '粘贴链接直接播放';
    }
    if (has(['douban'])) {
      return '这是豆瓣榜单源：Sorce 首页/详情已接 TMDB 刮削，'
          '榜单类内容可从其他 CMS 源进入';
    }
    if (has(['bili'])) {
      return '这是哔哩哔哩源：到「点播源 → 账户 → 哔哩哔哩」'
          '直接进入，免登录可看热门/分区/搜索/播放';
    }
    if (has(['xbpq', 'xpath', 'xbpq', 'appys', 'appget', 'appysv2'])) {
      return '这是通用规则爬虫（ext 里是抓取规则）：'
          '找同站的 drpy/py 版或 CMS 版订阅替代，内容通常一致';
    }
    if (has(['emby', 'jellyfin', 'plex'])) {
      return '这是媒体服务器源：到「资源库」添加 Emby/Jellyfin'
          '服务器直接进入';
    }
    if (has(['live', 'iptv'])) {
      return '这是直播源：把直播 m3u/txt 链接到「直播」里添加';
    }
    return null;
  }

  /// 打开 jar 站时的完整提示。
  static String message(String siteName, String api) {
    final alt = alternative(api);
    final base = '「$siteName」是 jar 爬虫源（${api.trim()}），'
        '$_platform，该站跳过；同订阅里的 CMS/drpy/py 站可正常使用。';
    if (alt != null) return '$base\n替代办法：$alt。';
    return '$base\n替代办法：找同站的 CMS/drpy/py 版订阅，'
        '或在安卓 TVBox 类应用里使用该源。';
  }

  /// 列表副标题短标签。
  static String label(String api) {
    final alt = alternative(api);
    if (Platform.isIOS) {
      return alt != null ? 'jar 爬虫源（iOS 不支持，有替代入口）' : 'jar 爬虫源（iOS 不支持）';
    }
    return 'jar 爬虫源（未接入引擎）';
  }

  /// 检测结果短说明。
  static String checkMessage(String api) {
    final alt = alternative(api);
    return alt != null
        ? '不支持 · jar 爬虫源无法运行，可走替代入口'
        : '不支持 · jar 爬虫源无法运行';
  }
}
