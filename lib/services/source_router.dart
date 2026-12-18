import '../models/models.dart';
import 'drpy_spider.dart';
import 'hg_spider.dart';
import 'idj_spider.dart';
import 'alist_spider.dart';
import 'emby_spider.dart';
import 'rss_spider.dart';
import 'sqlite_spider.dart';
import 'py_spider.dart';
import 'rex_spider.dart';
import 'spider.dart';
import 'webox_spider.dart';

/// 按 Site.type / api 返回对应 Spider：
/// 5=HGhubX 插件，6=WeBox 明文，7=iDuanju 插件，8=Rex JS 模块，
/// 9=Emby/Jellyfin 服务器，10=AList 网盘，11=RSS 订阅，
/// 12=SQLite 本地源库，
/// 3=drpy JS / py 爬虫。
/// type=3 但 api 是 csp_ jar 爬虫：iOS 跑不了 Java jar，
/// 抛明确异常由界面提示（不静默跳过、不闪退）。
/// 其余类型返回 null（走 TvBox CMS）。
Spider? spiderFor(Site site) {
  switch (site.type) {
    case 5:
      return HgSpider.fromExt(site.ext ?? '{}');
    case 6:
      return WeBoxSpider(code: site.ext ?? '');
    case 7:
      return IdjSpider(name: site.name, manifestUrl: site.api);
    case 8:
      return RexSpider(name: site.name, api: site.api, code: site.ext ?? '');
    case 9:
      return EmbySpider(name: site.name, server: site.api);
    case 10:
      return AListSpider(
          name: site.name, server: site.api, configJson: site.ext);
    case 11:
      return RssSpider(name: site.name, url: site.api, xmlText: site.ext);
    case 12:
      return SqliteSpider(name: site.name, api: site.api);
    case 3:
      final api = site.api.trim();
      final lower = api.toLowerCase();
      if (lower.contains('drpy') && lower.endsWith('.js')) {
        return DrpySpider(
            name: site.name, engineUrl: api, ext: site.ext ?? '');
      }
      if (lower.endsWith('.py')) {
        return PySpider(name: site.name, apiUrl: api, ext: site.ext);
      }
      if (lower.startsWith('csp_')) {
        throw Exception(
            '「${site.name}」是 jar 爬虫源（$api），iOS 无法运行 Java jar，'
            '该站跳过；同订阅里的 CMS/drpy/py 站可正常使用');
      }
      throw Exception('「${site.name}」爬虫源类型暂不支持（api=$api）');
    default:
      return null;
  }
}
