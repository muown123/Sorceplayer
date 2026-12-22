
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
import 'platform_spiders.dart';
import 'jar_hint.dart';
import 'jar_spider.dart';
import 'encrypted_source.dart';
import 'local_files.dart';
import 'tvbox.dart';
import 'webox_spider.dart';
import 'catvod_js_spider.dart';

/// 按 Site.type / api 返回对应 Spider：
/// 5=HGhubX 插件，6=WeBox 明文，7=iDuanju 插件，8=Rex JS 模块，
/// 9=Emby/Jellyfin 服务器，10=AList 网盘，11=RSS 订阅，
/// 12=SQLite 本地源库，13=HTML 网页，14=哔哩哔哩，
/// 15=抖音，16=红果短剧（平台直连，见 platform_spiders），
/// 17=CatVod/FongMi JS 爬虫（export default __spider），
/// 3=drpy JS / py 爬虫。
/// type=3 但 api 是 csp_ jar 爬虫：iOS 跑不了 Java jar，
/// 抛明确异常由界面提示（不静默跳过、不闪退）。
/// 其余类型返回 null（走 TvBox CMS）。
/// 直连类 spider 实例复用：RSS  feed 缓存、Emby 登录态/
/// 当前线路、AList/SQLite/平台直连的内部状态都挂在实例上，
/// 以前每次点进都新建实例，这些缓存全部作废重拉。
/// 插件类（5/6/7/8）已有静态缓存+runtime 复用且带
/// freshProbe 检测标记，不进实例缓存，避免检测状态串扰。
final _spiderInstances = <String, Spider>{};

Spider? spiderFor(Site site) {
  if (const [9, 10, 11, 12, 14, 15, 16].contains(site.type)) {
    final ext = site.ext ?? '';
    final key =
        '${site.type}|${site.key}|${site.api}|${ext.length}|${ext.hashCode}';
    final hit = _spiderInstances[key];
    if (hit != null) return hit;
    final made = _spiderForFresh(site);
    if (made != null) {
      if (_spiderInstances.length >= 32) {
        _spiderInstances.remove(_spiderInstances.keys.first);
      }
      _spiderInstances[key] = made;
    }
    return made;
  }
  return _spiderForFresh(site);
}

Spider? _spiderForFresh(Site site) {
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
    case 14:
      return BilibiliSpider(name: site.name);
    case 15:
      return DouyinSpider(name: site.name);
    case 16:
      return HongguoSpider(name: site.name);
    case 17:
      return CatvodJsSpider(name: site.name, api: site.api, ext: site.ext);
    case 3:
      final api = site.api.trim();
      final lower = api.toLowerCase();
      // api 带 ?query/#hash 时 endsWith('.js') 失效，JS 站被判
      // 不支持/误路由（CMS 订阅常见 .js?token= 形态）。
      final path = lower.split('?').first.split('#').first;
      final extPath =
          (site.ext ?? '').trim().toLowerCase().split('?').first;
      if ((lower.contains('drpy') && path.endsWith('.js')) ||
          // 引擎名不含 drpy 但 ext 是规则 .js 链接：drpy 形态，
          // 误走 CatVod 会下载引擎后报无 home/加载失败。
          (path.endsWith('.js') && extPath.endsWith('.js'))) {
        return DrpySpider(
            name: site.name, engineUrl: api, ext: site.ext ?? '');
      }
      if (path.endsWith('.py')) {
        return PySpider(name: site.name, apiUrl: api, ext: site.ext);
      }
      if (path.endsWith('.js')) {
        // 订阅里的 CatVod JS 爬虫（api=js 链接，ext=init 配置）
        return CatvodJsSpider(name: site.name, api: api, ext: site.ext);
      }
      if (lower.startsWith('csp_')) {
        // 安卓走原生 jar 引擎（DexClassLoader），iOS/Windows 提示
        if (JarSpider.supported) {
          return JarSpider(
              name: site.name, api: api, ext: site.ext, jar: site.jar);
        }
        throw Exception(JarHint.message(site.name, api));
      }
      if (LocalFiles.isLocalRef(api)) {
        // 同步判定拿不到内容：仅 .webox.enc / .sjs 扩展名
        // 可判加密；文件名带 enc 不猜，按格式无法识别提示。
        throw Exception(EncryptedSource.messageOfNameOnly(api) ??
            '本地源文件「${LocalFiles.fileNameOf(api)}」格式无法识别，'
                '请确认文件完整后重新导入');
      }
      // api 可能带 token 查询参数，提示里只显示路径不泄漏
      throw Exception(
          '「${site.name}」爬虫源类型暂不支持（api=${api.split('?').first.split('#').first}）');
    default:
      return null;
  }
}

/// 统一站点类型判定（打开/详情/健康检测共用）：
/// 旧缓存/收藏快照里本地单插件文件可能仍是 type=3、
/// api=file://…/imported_files/io.dramasq.kr.json（容器
/// UUID 已变）。先把 api 迁移为相对路径，再读当前
/// Documents 里的文件用 TvBox.siteFromText 重新识别为
/// HG(5)/WeBox(6)/iDuanju(7)/Rex(8) 等；文件丢了按缺失、
/// 确凿加密按种类抛明确提示，不判「爬虫类型暂不支持」。
Future<Site> resolveSite(Site site) async {
  final api = site.api.trim();
  if (!LocalFiles.isLocalRef(api)) return site;
  final rel = LocalFiles.storedRef(api);
  final migrated = Site(
      key: site.key,
      name: site.name,
      type: site.type,
      api: rel,
      ext: site.ext,
      searchable: site.searchable,
      quickSearch: site.quickSearch,
      version: site.version);
  final needsHeal = (site.type == 3 &&
          !rel.toLowerCase().endsWith('.py')) ||
      ((site.type == 5 || site.type == 6 || site.type == 8 ||
              site.type == 17) &&
          (site.ext == null || site.ext!.trim().isEmpty ||
              site.ext!.trim() == '{}'));
  if (!needsHeal) return migrated;
  // 缺失/确凿加密在此抛明确说明（检测与打开一致）
  final text = await LocalFiles.readText(rel);
  return TvBox.siteFromText(rel, text) ?? migrated;
}

/// spiderFor 的异步版：先 resolveSite 自愈本地插件类型再分发。
/// 健康检测与打开路径都走这里，避免两套判定不一致。
Future<Spider?> spiderForAsync(Site site) async =>
    spiderFor(await resolveSite(site));
