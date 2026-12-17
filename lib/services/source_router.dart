import '../models/models.dart';
import 'hg_spider.dart';
import 'spider.dart';
import 'webox_spider.dart';

/// 按 Site.type 返回对应 Spider：5=HGhubX 插件，6=WeBox 明文。
/// 其余类型返回 null（走 TvBox CMS 或二期提示）。
Spider? spiderFor(Site site) {
  switch (site.type) {
    case 5:
      return HgSpider.fromExt(site.ext ?? '{}');
    case 6:
      return WeBoxSpider(code: site.ext ?? '');
    default:
      return null;
  }
}
