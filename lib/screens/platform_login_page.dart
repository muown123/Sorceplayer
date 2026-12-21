import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:gal/gal.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/platform_login.dart';
import '../widgets/web_login_fit.dart';
import '../services/source_config.dart';
import 'source_config_page.dart';

/// 平台直连源登录页（哔哩 14 / 抖音 15 / 红果 16），
/// 仿截图里的几种登录方式：
/// - 红果：扫码卡片（二维码 + 等待扫码 + 存入照片），
///   走同账号体系番茄 passport，用抖音/番茄/红果 App 扫；
///   登录态保存，但短剧播放仍卡 App 设备签名，如实说明。
/// - 抖音：扫码登录 + 网页登录（内置网页打开 douyin.com，
///   用页面上的「登录」按钮，扫码/验证码/密码都在页内）。
/// - 哔哩：扫码 / 手机号验证码 / 账号密码（后两种先过
///   极验滑块再走官方接口，密码不落盘）。
/// 另保留「手动粘贴 Cookie」入口（源配置页）。
/// 登录成功 pop(true)，站点页据此刷新登录态/关横幅。
class PlatformLoginPage extends StatefulWidget {
  final int type;
  final String name;
  final String configKey;
  const PlatformLoginPage({
    super.key,
    required this.type,
    required this.name,
    required this.configKey,
  });

  @override
  State<PlatformLoginPage> createState() => _PlatformLoginPageState();
}

class _PlatformLoginPageState extends State<PlatformLoginPage> {
  bool _loggedIn = false;
  int _tab = 0; // 哔哩 0扫码 1短信 2密码；抖音 0扫码 1网页
  String _status = '';
  bool _busy = false;

  // 扫码状态
  Timer? _poll;
  String? _biliQrUrl;
  String? _biliQrKey;
  Uint8List? _byteQrPng;
  String? _byteQrToken;
  Map<String, String> _byteCookies = {};
  final _qrKey = GlobalKey();

  // 短信/密码
  final _tel = TextEditingController();
  final _smsCode = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  String? _captchaKey;
  int _smsCountdown = 0;
  Timer? _countdownTimer;

  bool get _isBili => widget.type == 14;
  bool get _isDouyin => widget.type == 15;
  bool get _isHongguo => widget.type == 16;
  bool get _webViewSupported =>
      Platform.isIOS || Platform.isAndroid || Platform.isMacOS;

  // 字节系扫码参数：抖音 aid=6383；红果走番茄 aid=2503。
  String get _byteHost => _isDouyin ? 'www.douyin.com' : 'fanqienovel.com';
  int get _byteAid => _isDouyin ? 6383 : 2503;

  @override
  void initState() {
    super.initState();
    _loadState();
    _startQr();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _countdownTimer?.cancel();
    _tel.dispose();
    _smsCode.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _loadState() async {
    final cfg = await SourceConfigs.load(widget.configKey);
    if (!mounted) return;
    final c = cfg.cookie;
    setState(() => _loggedIn = _isBili
        ? c.contains('SESSDATA')
        : _isDouyin
            ? c.contains('sessionid')
            : c.trim().isNotEmpty);
  }

  void _setStatus(String s) {
    if (mounted) setState(() => _status = s);
  }

  Future<void> _loginDone(Map<String, String> cookies, String msg) async {
    _poll?.cancel();
    await saveLoginCookie(widget.configKey, cookies);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
    Navigator.pop(context, true);
  }

  // ------------------------------------------------------------ 扫码

  Future<void> _startQr() async {
    _poll?.cancel();
    setState(() {
      _busy = true;
      _status = '正在生成二维码…';
      _biliQrUrl = null;
      _byteQrPng = null;
    });
    try {
      if (_isBili) {
        final qr = await PlatformLogin.biliQrGenerate();
        if (!mounted) return;
        setState(() {
          _biliQrUrl = qr.url;
          _biliQrKey = qr.key;
          _status = '等待扫码…';
        });
      } else {
        final qr = await PlatformLogin.byteQrGenerate(
            host: _byteHost, aid: _byteAid);
        if (!mounted) return;
        setState(() {
          _byteQrPng = qr.png;
          _byteQrToken = qr.token;
          _byteCookies = qr.cookies;
          _status = '等待扫码…';
        });
      }
      _poll = Timer.periodic(
          const Duration(seconds: 2), (_) => _pollQr());
    } catch (e) {
      _setStatus('${'$e'.replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pollQr() async {
    try {
      if (_isBili) {
        final key = _biliQrKey;
        if (key == null) return;
        final r = await PlatformLogin.biliQrPoll(key);
        if (!mounted) return;
        switch (r.state) {
          case BiliQrState.waiting:
            _setStatus('等待扫码…');
          case BiliQrState.scanned:
            _setStatus('已扫码，请在哔哩哔哩 App 里确认登录');
          case BiliQrState.expired:
            _poll?.cancel();
            _setStatus('二维码已过期，点刷新重新生成');
          case BiliQrState.success:
            await _loginDone(r.cookies, '哔哩哔哩登录成功');
        }
      } else {
        final token = _byteQrToken;
        if (token == null) return;
        final r = await PlatformLogin.byteQrCheck(
          host: _byteHost,
          aid: _byteAid,
          token: token,
          cookies: _byteCookies,
        );
        if (!mounted) return;
        _byteCookies = r.cookies;
        if (r.status == 'confirmed' ||
            r.cookies.containsKey('sessionid')) {
          await _loginDone(
            r.cookies,
            _isDouyin
                ? '抖音登录成功'
                : '红果账号登录态已保存（短剧播放仍需 App 签名，见下方说明）',
          );
          return;
        }
        if (r.errorCode == 2046) {
          _setStatus('已扫码，还需身份验证：按手机 App 提示完成刷脸/短信验证，'
              '或改用网页登录');
          return;
        }
        switch (r.status) {
          case 'new':
            _setStatus('等待扫码…');
          case 'scanned':
            _setStatus('已扫码，请在手机 App 里确认登录');
          case 'expired':
            _poll?.cancel();
            _setStatus('二维码已过期，点刷新重新生成');
          default:
            if (r.description.isNotEmpty) _setStatus(r.description);
        }
      }
    } catch (e) {
      // 轮询单次失败不打断，下一轮再试；连续失败用户可刷新。
      _setStatus('等待扫码…（${'$e'.replaceFirst('Exception: ', '')}）');
    }
  }

  Future<void> _saveQrToPhotos() async {
    try {
      Uint8List? bytes = _byteQrPng;
      if (bytes == null) {
        final boundary = _qrKey.currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
        if (boundary == null) throw Exception('二维码还没生成');
        final image = await boundary.toImage(pixelRatio: 3.0);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        bytes = data?.buffer.asUint8List();
      }
      if (bytes == null || bytes.isEmpty) throw Exception('二维码图片为空');
      if (!await Gal.hasPermission() && !await Gal.requestPermission()) {
        throw Exception('没有相册权限');
      }
      await Gal.putImageBytes(bytes,
          name: 'sorce_${widget.name}_login_qr');
      _setStatus('二维码已存入照片，去 App 里扫相册里的码，再切回来等确认');
    } catch (e) {
      _setStatus('存照片失败：${'$e'.replaceFirst('Exception: ', '')}');
    }
  }

  Widget _qrCard() {
    final cs = Theme.of(context).colorScheme;
    final title = _isHongguo
        ? '登录红果短剧'
        : _isDouyin
            ? '扫码登录抖音'
            : '扫码登录哔哩哔哩';
    final desc = _isHongguo
        ? '红果常常不为未登录的设备播放。请在手机上打开红果短剧 App'
            '（或抖音/番茄小说 App），扫描此码并确认登录。'
        : _isDouyin
            ? '打开抖音 App，点左上角扫一扫，扫描此码并确认登录。'
                '本机扫不了时先把二维码存入照片，再去抖音扫相册。'
            : '打开哔哩哔哩 App 扫一扫，扫描此码并确认登录。'
                '本机扫不了时先把二维码存入照片，再去哔哩扫相册。';
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: _biliQrUrl != null
                    ? RepaintBoundary(
                        key: _qrKey,
                        child: QrImageView(
                          data: _biliQrUrl!,
                          size: 220,
                          backgroundColor: Colors.white,
                        ),
                      )
                    : _byteQrPng != null
                        ? Image.memory(_byteQrPng!,
                            width: 220, height: 220, fit: BoxFit.contain)
                        : const SizedBox(
                            width: 220,
                            height: 220,
                            child: Center(child: CircularProgressIndicator()),
                          ),
              ),
            ),
            const SizedBox(height: 20),
            Text(title,
                style: const TextStyle(
                    fontSize: 24, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(desc,
                style: TextStyle(color: cs.onSurfaceVariant, height: 1.5)),
            const SizedBox(height: 16),
            Row(
              children: [
                if (_busy || _status.startsWith('等待'))
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                const SizedBox(width: 8),
                Expanded(child: Text(_status)),
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: (_biliQrUrl == null && _byteQrPng == null)
                      ? null
                      : _saveQrToPhotos,
                  icon: const Icon(Icons.download),
                  label: const Text('将二维码存入照片'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _startQr,
                  icon: const Icon(Icons.refresh),
                  label: const Text('刷新二维码'),
                ),
              ],
            ),
            if (_isHongguo) ...[
              const SizedBox(height: 16),
              Text(
                '说明：扫码走同账号体系的番茄 passport，登录态会保存；'
                '但红果短剧的搜索/播放还卡红果 App 设备签名，'
                '登录本身解不了播放，看短剧请走 iDuanju/HG 红果插件源。',
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------- 哔哩短信/密码

  /// 极验滑块：WebView 加载 gt.js，用户滑完回传
  /// validate/seccode；取消返回 null。
  Future<({String validate, String seccode})?> _geetest(
      BiliCaptcha captcha) async {
    if (!_webViewSupported) {
      _setStatus('当前平台不支持内置人机验证页，请改用扫码登录');
      return null;
    }
    return Navigator.push<({String validate, String seccode})>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _GeetestPage(captcha: captcha),
      ),
    );
  }

  Future<void> _sendSms() async {
    final tel = _tel.text.trim();
    if (!RegExp(r'^1\d{10}$').hasMatch(tel)) {
      _setStatus('请输入正确的 11 位手机号');
      return;
    }
    setState(() => _busy = true);
    try {
      final captcha = await PlatformLogin.biliCaptcha();
      final result = await _geetest(captcha);
      if (result == null) {
        _setStatus('已取消人机验证，短信未发送');
        return;
      }
      _captchaKey = await PlatformLogin.biliSmsSend(
        tel: tel,
        captcha: captcha,
        validate: result.validate,
        seccode: result.seccode,
      );
      _setStatus('验证码已发送到 $tel，5 分钟内有效');
      setState(() => _smsCountdown = 60);
      _countdownTimer?.cancel();
      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || _smsCountdown <= 1) {
          t.cancel();
          if (mounted) setState(() => _smsCountdown = 0);
        } else {
          setState(() => _smsCountdown--);
        }
      });
    } catch (e) {
      _setStatus('${'$e'.replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _smsLogin() async {
    final tel = _tel.text.trim();
    final code = _smsCode.text.trim();
    if (_captchaKey == null) {
      _setStatus('先点「获取验证码」发送短信');
      return;
    }
    if (code.isEmpty) {
      _setStatus('请输入短信验证码');
      return;
    }
    setState(() => _busy = true);
    try {
      final cookies = await PlatformLogin.biliSmsLogin(
          tel: tel, code: code, captchaKey: _captchaKey!);
      await _loginDone(cookies, '哔哩哔哩登录成功');
    } catch (e) {
      _setStatus('${'$e'.replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _passwordLogin() async {
    final username = _username.text.trim();
    final password = _password.text;
    if (username.isEmpty || password.isEmpty) {
      _setStatus('请输入账号和密码');
      return;
    }
    setState(() => _busy = true);
    try {
      final captcha = await PlatformLogin.biliCaptcha();
      final result = await _geetest(captcha);
      if (result == null) {
        _setStatus('已取消人机验证，未登录');
        return;
      }
      final cookies = await PlatformLogin.biliPasswordLogin(
        username: username,
        password: password,
        captcha: captcha,
        validate: result.validate,
        seccode: result.seccode,
      );
      _password.clear(); // 密码不落盘，用完即清
      await _loginDone(cookies, '哔哩哔哩登录成功');
    } catch (e) {
      _setStatus('${'$e'.replaceFirst('Exception: ', '')}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _smsForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('手机号登录/注册',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
        const SizedBox(height: 16),
        TextField(
          controller: _tel,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(
            labelText: '手机号码',
            prefixText: '+86  ',
            hintText: '请输入手机号码',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _smsCode,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '验证码',
                  hintText: '请输入验证码',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              onPressed: (_busy || _smsCountdown > 0) ? null : _sendSms,
              child: Text(_smsCountdown > 0
                  ? '${_smsCountdown}s 后重发'
                  : '获取验证码'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy ? null : _smsLogin,
          child: const Text('登录'),
        ),
        const SizedBox(height: 8),
        const Text('获取验证码前会先过极验滑块人机验证（官方流程）。',
            style: TextStyle(fontSize: 12, color: Colors.grey)),
      ],
    );
  }

  Widget _passwordForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('账号密码登录',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
        const SizedBox(height: 16),
        TextField(
          controller: _username,
          decoration: const InputDecoration(
            labelText: '账号',
            hintText: '手机号 / 邮箱',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: '密码',
            hintText: '请输入密码（不保存）',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy ? null : _passwordLogin,
          child: const Text('登录'),
        ),
        const SizedBox(height: 8),
        const Text('登录前会先过极验滑块；密码只加密发给哔哩官方接口，不落盘。'
            '若账号开了二次验证，官方会拦截，请改用扫码/短信登录。',
            style: TextStyle(fontSize: 12, color: Colors.grey)),
      ],
    );
  }

  // ------------------------------------------------------------ 抖音网页

  Future<void> _douyinWebLogin() async {
    if (!_webViewSupported) {
      _setStatus('当前平台不支持内置网页登录，请用扫码登录');
      return;
    }
    final cookies = await Navigator.push<Map<String, String>>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => const _DouyinWebLoginPage(),
      ),
    );
    if (cookies != null && cookies.containsKey('sessionid')) {
      await _loginDone(cookies, '抖音登录成功');
    } else if (cookies != null) {
      _setStatus('网页里已登录，但登录 Cookie 是 HttpOnly 取不出来，'
          '请改用扫码登录（能直接拿到登录态）');
    }
  }

  Widget _douyinWebCard() {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('网页登录抖音',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            const Text('在内置网页打开抖音，用页面右上角的「登录」按钮，'
                '扫码、验证码、密码登录都在页面里完成；登录后点下方'
                '「完成登录」把登录态带回 Sorce。若页面登录态取不出来'
                '（HttpOnly），改用扫码登录。'),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _douyinWebLogin,
              icon: const Icon(Icons.open_in_browser),
              label: const Text('打开抖音网页登录'),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ 页面

  Future<void> _openManualCookie() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SourceConfigPage(
          title: widget.name,
          configKey: widget.configKey,
          needs: SourceConfigNeeds.forSite(widget.type),
        ),
      ),
    );
    await _loadState();
    if (_loggedIn && mounted) Navigator.pop(context, true);
  }

  Future<void> _logout() async {
    await clearLoginCookie(widget.configKey);
    await _loadState();
    _setStatus('已退出登录，登录 Cookie 已清除');
  }

  @override
  Widget build(BuildContext context) {
    final tabs = _isBili
        ? const ['扫码登录', '手机号验证码', '账号密码']
        : _isDouyin
            ? const ['扫码登录', '网页登录']
            : const ['扫码登录'];
    return Scaffold(
      appBar: AppBar(title: Text('登录${widget.name}')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_loggedIn) ...[
            Card(
              margin: EdgeInsets.zero,
              child: ListTile(
                leading: const Icon(Icons.check_circle, color: Colors.green),
                title: const Text('已登录'),
                subtitle: const Text('登录态只存本机，可重新登录或退出'),
                trailing: TextButton(
                    onPressed: _logout, child: const Text('退出登录')),
              ),
            ),
            const SizedBox(height: 16),
          ],
          if (tabs.length > 1) ...[
            Wrap(
              spacing: 8,
              children: [
                for (var i = 0; i < tabs.length; i++)
                  ChoiceChip(
                    label: Text(tabs[i]),
                    selected: _tab == i,
                    onSelected: (_) {
                      setState(() => _tab = i);
                      if (i == 0) {
                        _startQr();
                      } else {
                        _poll?.cancel();
                        _setStatus('');
                      }
                    },
                  ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          if (_tab == 0)
            _qrCard()
          else if (_isBili && _tab == 1)
            _smsForm()
          else if (_isBili && _tab == 2)
            _passwordForm()
          else if (_isDouyin && _tab == 1)
            _douyinWebCard(),
          if (_tab != 0 && _status.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(_status),
          ],
          const SizedBox(height: 24),
          OutlinedButton.icon(
            onPressed: _openManualCookie,
            icon: const Icon(Icons.cookie_outlined),
            label: const Text('手动粘贴 Cookie'),
          ),
        ],
      ),
    );
  }
}

/// 极验滑块页：加载官方 gt.js，用户滑完回传结果。
class _GeetestPage extends StatefulWidget {
  final BiliCaptcha captcha;
  const _GeetestPage({required this.captcha});

  @override
  State<_GeetestPage> createState() => _GeetestPageState();
}

class _GeetestPageState extends State<_GeetestPage> {
  late final WebViewController _controller;
  String _status = '请完成滑块验证';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('Geetest',
          onMessageReceived: (msg) {
        try {
          final j = jsonDecode(msg.message) as Map<String, dynamic>;
          if (j['validate'] != null) {
            Navigator.pop(context, (
              validate: '${j['validate']}',
              seccode: '${j['seccode'] ?? ''}',
            ));
          } else if (mounted) {
            setState(() => _status = '${j['error'] ?? '验证失败，请重试'}');
          }
        } catch (_) {}
      });
    final html = '''
<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<script src="https://static.geetest.com/static/tools/gt.js"></script>
</head><body style="font-family:sans-serif;text-align:center;padding-top:40px">
<div id="captcha"></div>
<script>
initGeetest({
  gt: ${jsonEncode(widget.captcha.gt)},
  challenge: ${jsonEncode(widget.captcha.challenge)},
  offline: false, new_captcha: true, product: 'bind', width: '300px'
}, function (captchaObj) {
  captchaObj.appendTo('#captcha');
  captchaObj.onReady(function () { captchaObj.verify(); });
  captchaObj.onSuccess(function () {
    var r = captchaObj.getValidate();
    Geetest.postMessage(JSON.stringify({
      validate: r.geetest_validate, seccode: r.geetest_seccode
    }));
  });
  captchaObj.onError(function () {
    Geetest.postMessage(JSON.stringify({error: '滑块加载失败，检查网络后重试'}));
  });
  captchaObj.onClose(function () {
    Geetest.postMessage(JSON.stringify({error: '已关闭滑块验证'}));
  });
});
</script></body></html>''';
    _controller.loadHtmlString(html,
        baseUrl: 'https://passport.bilibili.com/');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('人机验证'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_status),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}

/// 抖音网页登录：仿截图，顶部说明 + 内置网页，
/// 登录后取 document.cookie 带回（HttpOnly 的取不到，
/// 那时返回已取到的部分并由上层提示改扫码）。
class _DouyinWebLoginPage extends StatefulWidget {
  const _DouyinWebLoginPage();

  @override
  State<_DouyinWebLoginPage> createState() => _DouyinWebLoginPageState();
}

class _DouyinWebLoginPageState extends State<_DouyinWebLoginPage> {
  late final WebViewController _controller;
  Timer? _poll;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/130.0 Safari/537.36')
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (req) {
          final scheme = Uri.tryParse(req.url)?.scheme ?? '';
          return const {'http', 'https', 'about', 'data', 'blob'}
                  .contains(scheme)
              ? NavigationDecision.navigate
              : NavigationDecision.prevent;
        },
        onPageFinished: (_) => applyWebLoginFit(_controller),
        onUrlChange: (_) => applyWebLoginFit(_controller),
      ))
      ..loadRequest(Uri.parse('https://www.douyin.com/'));
    // 登录成功后 sessionid 若非 HttpOnly 会出现在
    // document.cookie，自动带回，不用用户再点完成。
    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
      final cookies = await _readCookies();
      if (cookies.containsKey('sessionid') && mounted) {
        _poll?.cancel();
        Navigator.pop(context, cookies);
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<Map<String, String>> _readCookies() async {
    try {
      final raw =
          await _controller.runJavaScriptReturningResult('document.cookie');
      var s = '$raw';
      if (s.startsWith('"') && s.endsWith('"')) {
        s = jsonDecode(s) as String;
      }
      return parseCookieString(s);
    } catch (_) {
      return {};
    }
  }

  Future<void> _done() async {
    setState(() => _busy = true);
    final cookies = await _readCookies();
    if (!mounted) return;
    Navigator.pop(context, cookies);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('登录抖音'),
        leading: TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        leadingWidth: 72,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: () => _controller.reload(),
          ),
          TextButton(
            onPressed: _busy ? null : _done,
            child: const Text('完成登录'),
          ),
        ],
      ),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('请使用页面上的抖音「登录」按钮，'
                  '登录成功后点右上「完成登录」。'),
            ),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}
