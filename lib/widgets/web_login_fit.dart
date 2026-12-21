import 'package:webview_flutter/webview_flutter.dart';

/// 网页登录移动适配：桌面版登录页固定宽，手机上溢出。
/// 注入 viewport 按页面实际宽度缩放整页（可双指放大），
/// 保留桌面UA保证扫码/短信流程不变。天翼/移动/抖音共用。
const webLoginFitJs = r'''
(function(){
  try {
    var w = Math.max(document.documentElement.scrollWidth||0,
                     document.body ? document.body.scrollWidth||0 : 0, 1024);
    var m = document.querySelector('meta[name="viewport"]');
    if (!m) { m = document.createElement('meta'); m.name='viewport';
              document.head.appendChild(m); }
    m.content = 'width=' + w + ', user-scalable=yes';
  } catch(e) {}
  return "ok";
})()''';

Future<void> applyWebLoginFit(WebViewController c) async {
  try {
    await c.enableZoom(true);
    await c.runJavaScriptReturningResult(webLoginFitJs);
    Future.delayed(const Duration(milliseconds: 800), () async {
      try {
        await c.runJavaScriptReturningResult(webLoginFitJs);
      } catch (_) {}
    });
  } catch (_) {}
}
