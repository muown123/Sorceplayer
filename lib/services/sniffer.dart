/// HTML 嗅探接口预留。
///
/// 方案：webview_flutter 加载播放页，注入 JS 拦截
/// performance.getEntriesByType('resource') 与 fetch/XHR，
/// 匹配 .m3u8 / .mp4 后回传 Dart 侧播放。
/// TODO: 实现 SnifferPage（隐藏 WebView + 超时 + 多候选选择），
/// 当前仅保留接口，界面层对 parse 类地址提示「嗅探二期支持」。
abstract class Sniffer {
  Future<String?> sniff(String pageUrl, {Map<String, String> headers});
}
