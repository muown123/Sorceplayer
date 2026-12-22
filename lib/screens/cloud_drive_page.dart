import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/cloud_drives.dart';
import '../widgets/cloud_icons.dart';
import '../widgets/clearable_search_field.dart';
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
  int _layout = 1; //0列表 1网格 2大图
  String _sort = 'date'; bool _sortDesc = true;
  String _filter = '全部'; bool _showSearch = true; bool _folderTop = true;
  bool _selecting = false; final Set<String> _selected = {};
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  List<CloudFile> get _visible {
    var list = _files.where((f) {
      if (_query.isNotEmpty && !f.name.toLowerCase().contains(_query.toLowerCase())) return false;
      return switch (_filter) { '视频' => f.isDir || f.isVideo, '音频' => f.isDir || f.isAudio, '图片' => f.isDir || f.isImage, '文件夹' => f.isDir, _ => true };
    }).toList();
    int cmp(CloudFile a, CloudFile b) {
      if (_folderTop && a.isDir != b.isDir) return a.isDir ? -1 : 1;
      var r = switch (_sort) { 'name' => a.name.compareTo(b.name), 'size' => a.size.compareTo(b.size), _ => 0 };
      return _sortDesc ? -r : r;
    }
    if (_sort != 'date' || _folderTop) list.sort(cmp);
    return list;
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

  Widget _folderIcon(double size) => Icon(Icons.folder, size: size, color: const Color(0xFFFFC107));
  Widget _fileIcon(CloudFile f, double size) => f.isDir ? _folderIcon(size) : Icon(f.isVideo ? Icons.movie : f.isAudio ? Icons.music_note : f.isImage ? Icons.image : Icons.insert_drive_file, size: size, color: Theme.of(context).colorScheme.onSurfaceVariant);

  void _menu() {
    showModalBottomSheet(context: context, isScrollControlled: true, backgroundColor: Colors.transparent, builder: (ctx) {
      Widget row(IconData? icon, String label, {bool checked=false, VoidCallback? onTap, bool arrow=false}) => ListTile(
        leading: SizedBox(width: 56, child: Row(mainAxisSize: MainAxisSize.min, children: [SizedBox(width: 24, child: checked ? const Icon(Icons.check, size: 20) : null), if (icon != null) Icon(icon, size: 24)])),
        title: Text(label, style: const TextStyle(fontSize: 17)),
        trailing: arrow ? const Icon(Icons.chevron_right) : null,
        onTap: () { Navigator.pop(ctx); onTap?.call(); });
      return Container(margin: const EdgeInsets.fromLTRB(70, 60, 12, 90), decoration: BoxDecoration(color: Theme.of(ctx).colorScheme.surface.withValues(alpha: .92), borderRadius: BorderRadius.circular(28)), child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        row(Icons.check_circle_outline, '选择', onTap: () => setState(() { _selecting = !_selecting; _selected.clear(); })),
        row(Icons.movie_outlined, '海报刮削', onTap: () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('海报刮削暂未接入')))),
        const Divider(indent: 24, endIndent: 24),
        row(Icons.view_list_outlined, '列表', checked: _layout==0, onTap: () => setState(()=>_layout=0)),
        row(Icons.grid_view_outlined, '网格', checked: _layout==1, onTap: () => setState(()=>_layout=1)),
        row(Icons.crop_landscape_outlined, '大图', checked: _layout==2, onTap: () => setState(()=>_layout=2)),
        const Divider(indent: 24, endIndent: 24),
        row(null, '名称', checked: _sort=='name', onTap: () => setState(() { if(_sort=='name') _sortDesc=!_sortDesc; else {_sort='name'; _sortDesc=false;} })),
        row(null, '大小', checked: _sort=='size', onTap: () => setState(() { if(_sort=='size') _sortDesc=!_sortDesc; else {_sort='size'; _sortDesc=true;} })),
        row(_sortDesc ? Icons.arrow_downward : Icons.arrow_upward, '日期', checked: _sort=='date', onTap: () => setState(() { if(_sort=='date') _sortDesc=!_sortDesc; else {_sort='date'; _sortDesc=true;} })),
        const Divider(indent: 24, endIndent: 24),
        row(null, '类型筛选', arrow: true, onTap: () => showModalBottomSheet(context: context, builder: (c2) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [for (final t in ['全部','视频','音频','图片','文件夹']) ListTile(title: Text(t), trailing: _filter==t ? const Icon(Icons.check) : null, onTap: () { Navigator.pop(c2); setState(()=>_filter=t); })])))),
        row(Icons.search, '显示搜索栏', checked: _showSearch, onTap: () => setState(()=>_showSearch=!_showSearch)),
        row(Icons.vertical_align_top, '文件夹置顶', checked: _folderTop, onTap: () => setState(()=>_folderTop=!_folderTop)),
        const Divider(indent: 24, endIndent: 24),
        row(Icons.refresh, '刷新', onTap: _load),
        row(Icons.logout, '退出登录', onTap: () async {
          final ok = await confirmDelete(context, title: '退出${widget.kind.label}登录？', content: '只清除本机保存的登录凭据，不影响账号和文件。', confirmLabel: '退出');
          if (ok) { await CloudDrives.logout(widget.kind); widget.onLogout(); }
        }),
      ])));
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    // 文件卡/图标框底色：不用 surfaceContainerHighest（浅色 #D1D1D8 中灰太深），
    // 卡片白/深灰浮在页面底上，图标框再浅一档。
    final cardColor = dark ? cs.surfaceContainer : cs.surfaceContainerLowest;
    final iconBoxColor = cs.surfaceContainerLow;
    final files = _visible;
    return PopScope(
      canPop: _stack.length <= 1 && !_selecting,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_selecting) { setState(() { _selecting=false; _selected.clear(); }); return; }
        if (_stack.length > 1) { _stack.removeLast(); await _load(); }
      },
      child: Scaffold(
        appBar: AppBar(
          centerTitle: true,
          title: Text('${_stack.last.$2} (${files.length})', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new), onPressed: () async {
            if (_selecting) { setState(() { _selecting=false; _selected.clear(); }); }
            else if (_stack.length > 1) { _stack.removeLast(); await _load(); }
            else Navigator.maybePop(context);
          }),
          actions: [
            Container(margin: const EdgeInsets.only(right: 12), decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(24)), child: Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(icon: const Icon(Icons.play_circle_outline), onPressed: () { final v = files.where((e)=>e.isVideo||e.isAudio).firstOrNull; if (v!=null) _open(v); }),
              IconButton(icon: const Icon(Icons.more_horiz), onPressed: _menu),
            ])),
          ],
        ),
        body: Column(children: [
          if (_showSearch) Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 8), child: ClearableSearchField(decoration: InputDecoration(hintText: '搜索', prefixIcon: const Icon(Icons.search), filled: true, border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none), contentPadding: EdgeInsets.zero), onChanged: (v)=>setState(()=>_query=v))),
          if (_selecting) Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Row(children: [Text('已选 ${_selected.length}'), const Spacer(), TextButton(onPressed: (){ final v=files.where((e)=>_selected.contains(e.id)&&(e.isVideo||e.isAudio)).firstOrNull; if(v!=null)_open(v); }, child: const Text('播放')), TextButton(onPressed: ()=>setState((){_selecting=false;_selected.clear();}), child: const Text('取消'))])),
          Expanded(child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error.isNotEmpty
                ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                      if (_expired) ...[Icon(Icons.lock_clock_outlined, size: 44, color: cs.error), const SizedBox(height: 10), const Text('登录已过期', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)), const SizedBox(height: 6)],
                      Padding(padding: const EdgeInsets.symmetric(horizontal: 24), child: Text(_expired ? '${widget.kind.label}的登录凭据已失效，重新登录后会自动重新加载文件。' : _error, textAlign: TextAlign.center)),
                      const SizedBox(height: 12),
                      if (_expired) FilledButton.icon(onPressed: widget.onExpired, icon: const Icon(Icons.login), label: const Text('重新登录')) else FilledButton(onPressed: _load, child: const Text('重试')),
                      if (_expired) TextButton(onPressed: _load, child: const Text('先重试一次')),
                    ]))
                : files.isEmpty
                    ? Center(child: Text('这个文件夹是空的', style: TextStyle(color: cs.onSurfaceVariant)))
                    : RefreshIndicator(onRefresh: _load, child: _layout == 0
                        ? ListView.separated(padding: const EdgeInsets.fromLTRB(16, 4, 16, 16), itemCount: files.length, separatorBuilder: (_, __) => const SizedBox(height: 10), itemBuilder: (_, i) { final f = files[i]; return Container(decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(18)), child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            leading: Container(width: 104, height: 60, decoration: BoxDecoration(color: iconBoxColor, borderRadius: BorderRadius.circular(14)), child: Center(child: _fileIcon(f, 44))),
                            title: Text(f.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                            subtitle: f.isDir ? null : Text(_size(f.size)),
                            trailing: _selecting ? Checkbox(value: _selected.contains(f.id), onChanged: (v)=>setState(()=> v==true ? _selected.add(f.id) : _selected.remove(f.id))) : null,
                            onTap: () => _selecting ? setState(()=> _selected.contains(f.id) ? _selected.remove(f.id) : _selected.add(f.id)) : _open(f))); })
                        : GridView.builder(padding: const EdgeInsets.all(16), gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: _layout==2 ? 1 : 2, crossAxisSpacing: 14, mainAxisSpacing: 14, childAspectRatio: _layout==2 ? 1.9 : 1.25), itemCount: files.length, itemBuilder: (_, i) { final f = files[i]; return InkWell(onTap: () => _selecting ? setState(()=> _selected.contains(f.id) ? _selected.remove(f.id) : _selected.add(f.id)) : _open(f), child: Column(children: [
                            Expanded(child: Container(width: double.infinity, decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(20)), child: Stack(children: [Center(child: _fileIcon(f, _layout==2 ? 72 : 64)), if (_selecting) Positioned(top: 6, right: 6, child: Checkbox(value: _selected.contains(f.id), onChanged: (v)=>setState(()=> v==true ? _selected.add(f.id) : _selected.remove(f.id))))]))),
                            const SizedBox(height: 6), Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center),
                          ])); }))),
        ]),
      ),
    );
  }
}
