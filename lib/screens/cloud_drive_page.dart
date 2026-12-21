import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/cloud_drives.dart';
import '../widgets/cloud_icons.dart';
import '../widgets/confirm_delete.dart';
import 'player_page.dart';
import 'tianyi_web_login.dart';
import 'yidong_web_login.dart';

/// 各网盘：扫码 / 账号密码 / Cookie / token 登录 +
/// 文件浏览 + 视频播放。凭据只存本机，不进日志/备份；密码不落盘。
class CloudDrivePage extends StatefulWidget {
  final CloudKind kind;
  const CloudDrivePage({super.key, required this.kind});
  @override
  State<CloudDrivePage> createState() => _CloudDrivePageState();
}

class _CloudDrivePageState extends State<CloudDrivePage> {
  bool _ready = false;

  /// 过期后切到登录页；换新登录成功切回文件页并重载根目录
  /// （文件页是新实例，initState 重新拉列表）。
  bool _showLogin = false;

  /// 用户坚持用旧凭据重试（过期标记可能已不准）时放行文件页。
  bool _retryOld = false;

  @override
  void initState() {
    super.initState();
    CloudDrives.load().then((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final expired = CloudDrives.authExpired(widget.kind);
    if (!CloudDrives.loggedIn(widget.kind) ||
        _showLogin ||
        (expired && !_retryOld)) {
      return _CloudLoginPage(
        kind: widget.kind,
        expired: expired,
        onDone: () => setState(() {
          _showLogin = false;
          _retryOld = false;
        }),
        onRetryOld: expired
            ? () => setState(() {
                  _showLogin = false;
                  _retryOld = true;
                })
            : null,
      );
    }
    return _CloudFilesPage(
      kind: widget.kind,
      onLogout: () => setState(() {
        _showLogin = false;
        _retryOld = false;
      }),
      onExpired: () => setState(() {
        _showLogin = true;
        _retryOld = false;
      }),
    );
  }
}

class _CloudLoginPage extends StatefulWidget {
  final CloudKind kind;
  final VoidCallback onDone;

  /// 旧登录已过期：页顶明示，引导重新登录。
  final bool expired;

  /// 不重新登录、先用旧凭据重试一次（过期标记可能已不准）。
  final VoidCallback? onRetryOld;
  const _CloudLoginPage(
      {required this.kind,
      required this.onDone,
      this.expired = false,
      this.onRetryOld});
  @override
  State<_CloudLoginPage> createState() => _CloudLoginPageState();
}

class _CloudLoginPageState extends State<_CloudLoginPage> {
  final _cookie = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _phone = TextEditingController();
  final _smsCode = TextEditingController();
  String _smsVid = '';
  int _smsCountdown = 0;
  Timer? _smsTimer;
  bool _busy = false;
  String _qrData = '';
  String _qrCred = '';
  Timer? _poll;

  @override
  void dispose() {
    _poll?.cancel();
    _smsTimer?.cancel();
    _cookie.dispose();
    _user.dispose();
    _pass.dispose();
    _phone.dispose();
    _smsCode.dispose();
    super.dispose();
  }

  String _clean(Object e) => '$e'.replaceFirst('Exception: ', '');

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  Future<void> _loginPassword() async {
    if (_user.text.trim().isEmpty || _pass.text.isEmpty) {
      return _toast('先填账号和密码');
    }
    setState(() => _busy = true);
    try {
      await CloudDrives.loginWithPassword(
          widget.kind, _user.text, _pass.text);
      _toast('${widget.kind.label}登录成功');
      widget.onDone();
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendSms() async {
    if (_phone.text.trim().isEmpty) return _toast('先填手机号');
    setState(() => _busy = true);
    try {
      _smsVid = await CloudDrives.sendXunleiSms(_phone.text);
      _toast('验证码已发送');
      setState(() => _smsCountdown = 60);
      _smsTimer?.cancel();
      _smsTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || _smsCountdown <= 0) return t.cancel();
        setState(() => _smsCountdown--);
      });
    } catch (e) {
      _toast(_clean(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loginSms() async {
    if (_smsVid.isEmpty) return _toast('先点「发送验证码」');
    if (_smsCode.text.trim().isEmpty) return _toast('填短信验证码');
    setState(() => _busy = true);
    try {
      await CloudDrives.loginXunleiSms(_phone.text, _smsVid, _smsCode.text);
      _toast('迅雷登录成功');
      widget.onDone();
    } catch (e) {
      _toast(_clean(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _webLogin() async {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      return _toast('桌面端没有内置网页登录，请在下方粘贴凭据');
    }
    final ok = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
          builder: (_) => widget.kind == CloudKind.tianyi
              ? const TianyiWebLoginPage()
              : const YidongWebLoginPage()),
    );
    if (ok == true && mounted) {
      _toast('${widget.kind.label}登录成功');
      widget.onDone();
    }
  }

  Future<void> _loginCookie() async {
    if (_cookie.text.trim().isEmpty) {
      return _toast('先${widget.kind.credentialLabel}');
    }
    setState(() => _busy = true);
    try {
      await CloudDrives.loginWithCookie(widget.kind, _cookie.text);
      _toast('${widget.kind.label}登录成功');
      widget.onDone();
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startQr() async {
    setState(() {
      _busy = true;
      _qrData = '';
    });
    try {
      final (data, cred) = await CloudDrives.qrCode(widget.kind);
      if (!mounted) return;
      setState(() {
        _qrData = data;
        _qrCred = cred;
      });
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
        try {
          if (await CloudDrives.pollQr(widget.kind, _qrCred)) {
            _poll?.cancel();
            _toast('${widget.kind.label}登录成功');
            widget.onDone();
          }
        } catch (e) {
          _poll?.cancel();
          _toast('$e'.replaceFirst('Exception: ', ''));
          if (mounted) setState(() => _qrData = '');
        }
      });
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final k = widget.kind;
    return Scaffold(
      appBar: AppBar(title: Text('${k.label}登录')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Center(
              child: BrandIcon(k.name,
                  size: 56,
                  fallback: Icon(
                      k == CloudKind.xunlei ? Icons.bolt : Icons.cloud,
                      size: 56,
                      color: cs.primary))),
          const SizedBox(height: 8),
          Text(k.label,
              textAlign: TextAlign.center,
              style:
                  const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(k.loginHint,
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant)),
          const SizedBox(height: 4),
          Text('登录凭据只保存在本机，不上传、不进备份。',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
          if (widget.expired) ...[
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                children: [
                  Icon(Icons.lock_clock_outlined,
                      size: 22, color: cs.onErrorContainer),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '登录已过期\n旧登录凭据已被${k.label}拒绝，请重新登录，登录后自动重新加载文件。',
                      style: TextStyle(color: cs.onErrorContainer),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.onRetryOld != null)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: widget.onRetryOld,
                  child: const Text('先用旧登录重试'),
                ),
              ),
          ],
          if (k.supportsSms) ...[
            const SizedBox(height: 20),
            TextField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: '手机号',
                hintText: '迅雷账号绑定的手机号',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            if (_smsVid.isEmpty)
              FilledButton(
                onPressed: _busy ? null : _sendSms,
                child: Text(_busy ? '发送中…' : '发送验证码'),
              )
            else ...[
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _smsCode,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: '短信验证码',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  onPressed: (_busy || _smsCountdown > 0) ? null : _sendSms,
                  child:
                      Text(_smsCountdown > 0 ? '${_smsCountdown}s' : '重新发送'),
                ),
              ]),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy ? null : _loginSms,
                child: Text(_busy ? '登录中…' : '登录'),
              ),
            ],
            const SizedBox(height: 24),
            const Divider(),
          ],
          if (k.supportsWebLogin) ...[
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _busy ? null : _webLogin,
              icon: Icon(
                  k == CloudKind.tianyi ? Icons.language : Icons.sms),
              label: Text(k == CloudKind.tianyi ? '网页登录' : '网页短信登录'),
            ),
            const SizedBox(height: 8),
            Text(
                k == CloudKind.tianyi
                    ? '打开天翼云盘官方登录页，扫码/短信/账号登录，'
                        '登录后自动抓取 Cookie 并保存（只存本机），不用手动复制。'
                    : '打开移动云盘官方登录页，用手机号+验证码登录，'
                        '登录后自动返回并保存授权（只存本机）。',
                style: TextStyle(color: cs.onSurfaceVariant)),
            const SizedBox(height: 24),
            const Divider(),
          ],
          if (k.supportsQr) ...[
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _busy ? null : _startQr,
              icon: const Icon(Icons.qr_code_2),
              label: Text('用${k.label.replaceAll('网盘', '')} App 扫码登录'),
            ),
            if (_qrData.isNotEmpty) ...[
              const SizedBox(height: 16),
              Center(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  color: Colors.white,
                  child: QrImageView(data: _qrData, size: 220),
                ),
              ),
              const SizedBox(height: 8),
              Text('打开 App 扫一扫并确认，确认后自动登录；失效点上方按钮刷新。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant)),
            ],
            const SizedBox(height: 24),
            const Divider(),
          ],
          if (k.supportsPassword) ...[
            const SizedBox(height: 20),
            TextField(
              controller: _user,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: k == CloudKind.pikpak ? '邮箱 / 手机号' : '账号',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pass,
              obscureText: true,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '密码（只用于登录，不保存）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _loginPassword,
              child: Text(_busy ? '登录中…' : '账号密码登录'),
            ),
            const SizedBox(height: 24),
            const Divider(),
          ],
          const SizedBox(height: 16),
          TextField(
            controller: _cookie,
            minLines: k.isTokenKind ? 2 : 3,
            maxLines: 6,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: k.credentialLabel,
              hintText: k.cookieHint,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Text(k.credentialHelp,
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
          const SizedBox(height: 16),
          OutlinedButton(
            onPressed: _busy ? null : _loginCookie,
            child: Text(_busy
                ? '验证中…'
                : k.isTokenKind
                    ? '用 token 登录'
                    : '用 Cookie 登录'),
          ),
        ],
      ),
    );
  }
}

class _CloudFilesPage extends StatefulWidget {
  final CloudKind kind;
  final VoidCallback onLogout;

  /// 列表/播放确认登录过期时切回登录页（换新登录后重载）。
  final VoidCallback onExpired;
  const _CloudFilesPage(
      {required this.kind, required this.onLogout, required this.onExpired});
  @override
  State<_CloudFilesPage> createState() => _CloudFilesPageState();
}

class _CloudFilesPageState extends State<_CloudFilesPage> {
  late final List<(String, String)> _stack = [
    (widget.kind.rootId, widget.kind.label)
  ];
  List<CloudFile> _files = [];
  bool _loading = true;
  String _error = '';
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
      _expired = false;
    });
    try {
      _files = await CloudDrives.list(widget.kind, _stack.last.$1);
    } on CloudAuthExpiredException catch (e) {
      _expired = true;
      _error = '$e';
    } catch (e) {
      _error = '$e'.replaceFirst('Exception: ', '');
    }
    if (mounted) setState(() => _loading = false);
  }

  String _size(int b) {
    if (b <= 0) return '';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  String _raw(CloudFile f) =>
      'cloud://${widget.kind.id}?id=${Uri.encodeQueryComponent(f.id)}'
      '&x=${Uri.encodeQueryComponent(f.extra)}'
      '&name=${Uri.encodeQueryComponent(f.name)}';

  Future<void> _open(CloudFile f) async {
    if (f.isDir) {
      _stack.add((f.id, f.name));
      await _load();
      return;
    }
    if (!f.isVideo && !f.isAudio) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('暂只支持播放视频/音频文件')));
      return;
    }
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final play = await CloudDrives.play(widget.kind, f);
      if (!mounted) return;
      Navigator.pop(context);
      final videos = _files.where((e) => e.isVideo).toList();
      final idx = videos.indexWhere((e) => e.id == f.id);
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            title: f.name,
            url: play.url,
            headers: play.headers,
            sourceName: widget.kind.label,
            lines: idx >= 0
                ? [
                    (
                      widget.kind.label,
                      [for (final v in videos) (v.name, _raw(v))]
                    )
                  ]
                : const [],
            episodeIndex: idx >= 0 ? idx : 0,
            resolver: (line, epName, raw) async {
              final uri = Uri.tryParse(raw);
              final kind = uri == null
                  ? null
                  : cloudKindFromId(uri.host);
              if (kind == null) {
                return (url: raw, headers: <String, String>{});
              }
              final file = CloudFile(
                uri!.queryParameters['id'] ?? '',
                uri.queryParameters['name'] ?? epName,
                0,
                false,
                uri.queryParameters['x'] ?? '',
              );
              final p = await CloudDrives.play(kind, file);
              return (url: p.url, headers: p.headers);
            },
          ),
        ),
      );
    } on CloudAuthExpiredException catch (e) {
      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
        widget.onExpired();
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('$e'.replaceFirst('Exception: ', ''))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: _stack.length <= 1,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && _stack.length > 1) {
          _stack.removeLast();
          await _load();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_stack.last.$2),
          actions: [
            IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
            PopupMenuButton<String>(
              onSelected: (v) async {
                if (v == 'logout') {
                  final ok = await confirmDelete(context,
                      title: '退出${widget.kind.label}登录？',
                      content: '只清除本机保存的登录凭据，不影响账号和文件。',
                      confirmLabel: '退出');
                  if (ok) {
                    await CloudDrives.logout(widget.kind);
                    widget.onLogout();
                  }
                }
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'logout', child: Text('退出登录')),
              ],
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error.isNotEmpty
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      if (_expired) ...[
                        Icon(Icons.lock_clock_outlined,
                            size: 44, color: cs.error),
                        const SizedBox(height: 10),
                        const Text('登录已过期',
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 6),
                      ],
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                            _expired
                                ? '${widget.kind.label}的登录凭据已失效，重新登录后会自动重新加载文件。'
                                : _error,
                            textAlign: TextAlign.center),
                      ),
                      const SizedBox(height: 12),
                      if (_expired)
                        FilledButton.icon(
                          onPressed: widget.onExpired,
                          icon: const Icon(Icons.login),
                          label: const Text('重新登录'),
                        )
                      else
                        FilledButton(
                            onPressed: _load, child: const Text('重试')),
                      if (_expired) ...[
                        const SizedBox(height: 4),
                        TextButton(
                            onPressed: _load, child: const Text('先重试一次')),
                      ],
                    ]),
                  )
                : _files.isEmpty
                    ? Center(
                        child: Text('这个文件夹是空的',
                            style: TextStyle(color: cs.onSurfaceVariant)))
                    : RefreshIndicator(
                        onRefresh: _load,
                        child: ListView.builder(
                          itemCount: _files.length,
                          itemBuilder: (_, i) {
                            final f = _files[i];
                            return ListTile(
                              leading: Icon(
                                f.isDir
                                    ? Icons.folder
                                    : f.isVideo
                                        ? Icons.movie
                                        : f.isAudio
                                            ? Icons.music_note
                                            : f.isImage
                                                ? Icons.image
                                                : Icons.insert_drive_file,
                                color: f.isDir
                                    ? Colors.amber.shade700
                                    : cs.onSurfaceVariant,
                              ),
                              title: Text(f.name,
                                  maxLines: 2, overflow: TextOverflow.ellipsis),
                              subtitle:
                                  f.isDir ? null : Text(_size(f.size)),
                              trailing: f.isDir
                                  ? const Icon(Icons.chevron_right)
                                  : null,
                              onTap: () => _open(f),
                            );
                          },
                        ),
                      ),
      ),
    );
  }
}
