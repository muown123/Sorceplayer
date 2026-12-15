import '../models/models.dart';

/// 通用爬虫源接口（JS 源 / py 源 / 猫源统一抽象）。
///
/// 一期：JsSpider 基于 flutter_js（QuickJS / JavaScriptCore）实现骨架，
/// 约定源文件导出 home/category/detail/search/play 五个函数，
/// 返回 TVBox 兼容 JSON 字符串（与 Tanghulu/猫源 spider 协议接近）。
/// TODO(二期)：py 源需要打包 CPython 运行时（iOS 需静态链接 Python.xcframework，
/// 体积 +30MB 起）；猫源需要移植 CatVod 的 JS 运行时与本地代理，二期再做。
abstract class Spider {
  String get name;
  Future<void> init(String? ext);
  Future<(List<Category>, List<Vod>)> home();
  Future<List<Vod>> category(String typeId, int page);
  Future<Vod?> detail(String id);
  Future<List<Vod>> search(String keyword);

  /// 返回可直接播放的地址（m3u8/mp4）；parse=true 时表示需要嗅探。
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id);
}

/// JS 源引擎骨架。
///
/// TODO: 接入 flutter_js：
///   final rt = getJavascriptRuntime();
///   rt.evaluate(jsSource); // 源代码，约定全局 spider 对象
///   再通过 sendMessage 桥接 fetch（Dart http）给 JS 侧，
///   调用 spider.home() 等并解析返回 JSON。
/// 当前版本未接通，调用会抛 UnimplementedError，界面层会提示「JS 源二期支持」。
class JsSpider implements Spider {
  @override
  final String name;
  final String jsUrl;
  JsSpider({required this.name, required this.jsUrl});

  Never _todo() => throw UnimplementedError('JS 源引擎尚未接通（二期）');

  @override
  Future<void> init(String? ext) async => _todo();
  @override
  Future<(List<Category>, List<Vod>)> home() async => _todo();
  @override
  Future<List<Vod>> category(String typeId, int page) async => _todo();
  @override
  Future<Vod?> detail(String id) async => _todo();
  @override
  Future<List<Vod>> search(String keyword) async => _todo();
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
          String flag, String id) async =>
      _todo();
}
