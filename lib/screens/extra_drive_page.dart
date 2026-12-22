import 'dart:async';

import 'package:flutter/material.dart';
import '../widgets/clearable_search_field.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/cloud_drives.dart';
import '../services/dav_ftp.dart';
import '../services/library_instances.dart';
import '../services/oauth_drives.dart';
import '../services/plex_nas.dart';
import '../services/smb_drive.dart';
import 'player_page.dart';

/// 资源库新接入 9 类：WebDAV/SMB/FTP/Plex/绿联云/飞牛影视/
/// OneDrive/Dropbox/Google Drive。统一登录表单 + 文件列表 +
/// 播放；凭据 JSON 存实例槽位（cloud_inst_<id>_cred，只存
/// 本机、不进备份）。绿联/飞牛走其 WebDAV 文件层（影视
/// 海报墙是私有协议，登录页明示）；OneDrive/Dropbox/GDrive
/// 用用户自备 OAuth 应用凭据 + 浏览器授权，不硬编码密钥。
class ExtraDrivePage extends StatefulWidget {
  final LibraryInstance inst;
  const ExtraDrivePage({super.key, required this.inst});
  @override
  State<ExtraDrivePage> createState() => _ExtraDrivePageState();
}

class _ExtraDrivePageState extends State<ExtraDrivePage> {
  Map<String, String> _cred = {};
  bool _ready = false;
  bool _busy = false;
  String get _kind => widget.inst.kindId;
  bool get _isOAuth =>
      _kind == 'onedrive' || _kind == 'dropbox' || _kind == 'gdrive';
  bool get _loggedIn => _isOAuth
      ? (_cred['refreshToken'] ?? '').isNotEmpty ||
          (_cred['accessToken'] ?? '').isNotEmpty
      : _cred.isNotEmpty;

  final Map<String, TextEditingController> _ctl = {};
  TextEditingController _c(String k) =>
      _ctl.putIfAbsent(k, () => TextEditingController(text: _cred[k] ?? ''));

  // 文件浏览状态
  final List<(String, String)> _stack = [('', '根目录')];
  List<CloudFile> _files = [];
  bool _loading = false;
  String _error = '';
  String _query = '';
  bool _grid = true;
  String _sort = 'name';

  @override
  void initState() {
    super.initState();
    LibraryInstances.extraCred(widget.inst).then((c) {
      if (!mounted) return;
      setState(() {
        _cred = c;
        _ready = true;
      });
      if (_loggedIn) _load();
    });
  }

  @override
  void dispose() {
    for (final c in _ctl.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  String _clean(Object e) => '$e'.replaceFirst('Exception: ', '');

  Future<void> _saveCred(Map<String, String> cred) async {
    _cred = cred;
    await LibraryInstances.saveExtraCred(widget.inst, cred);
  }

  // ---------- 各协议分发 ----------
  Future<void> _doLogin(Map<String, String> cred) => switch (_kind) {
        'webdav' => DavFtp.loginWebDav(cred),
        'ftp' => DavFtp.loginFtp(cred),
        'smb' => SmbDrive.login(cred),
        'plex' => PlexNas.loginPlex(cred),
        'ugreen' => PlexNas.loginUgreen(cred),
        'fnos' => PlexNas.loginFnos(cred),
        _ => OAuthDrives.login(_kind, cred),
      };

  Future<List<CloudFile>> _doList(String parent) async {
    try {
      return await switch (_kind) {
        'webdav' => DavFtp.listWebDav(_cred, parent),
        'ftp' => DavFtp.listFtp(_cred, parent),
        'smb' => SmbDrive.list(_cred, parent),
        'plex' => PlexNas.listPlex(_cred, parent),
        'ugreen' => PlexNas.listUgreen(_cred, parent),
        'fnos' => PlexNas.listFnos(_cred, parent),
        _ => OAuthDrives.list(_kind, _cred, parent),
      };
    } catch (e) {
      // OAuth 过期：自动刷新一次并回存后重试
      if (_isOAuth && '$e'.contains('登录已过期')) {
        final fresh = await OAuthDrives.refresh(_kind, _cred);
        await _saveCred(fresh);
        return OAuthDrives.list(_kind, _cred, parent);
      }
      rethrow;
    }
  }

  Future<CloudPlay> _doPlay(CloudFile f) async {
    try {
      return await switch (_kind) {
        'webdav' => DavFtp.playWebDav(_cred, f),
        'ftp' => DavFtp.playFtp(_cred, f),
        'smb' => SmbDrive.play(_cred, f),
        'plex' => PlexNas.playPlex(_cred, f),
        'ugreen' => PlexNas.playUgreen(_cred, f),
        'fnos' => PlexNas.playFnos(_cred, f),
        _ => OAuthDrives.play(_kind, _cred, f),
      };
    } catch (e) {
      if (_isOAuth && '$e'.contains('登录已过期')) {
        final fresh = await OAuthDrives.refresh(_kind, _cred);
        await _saveCred(fresh);
        return OAuthDrives.play(_kind, _cred, f);
      }
      rethrow;
    }
  }

  Future<void> _fetchQuota() async {
    try {
      final q = await switch (_kind) {
        'webdav' => DavFtp.quotaWebDav(_cred),
        'ftp' => DavFtp.quotaFtp(_cred),
        'plex' => PlexNas.quotaPlex(_cred),
        _ when _isOAuth => OAuthDrives.quota(_kind, _cred),
        _ => Future<CloudQuota?>.value(null),
      };
      if (q != null && q.total > 0) {
        await LibraryInstances.update(widget.inst
            .copyWith(quotaUsed: q.used, quotaTotal: q.total));
      }
    } catch (_) {}
  }

  // ---------- 登录 ----------
  List<(String, String, String, bool)> get _fields => switch (_kind) {
        'webdav' => [
            ('url', 'WebDAV 地址', 'https://example.com/dav/', false),
            ('user', '账号', '', false),
            ('pass', '密码（只存本机）', '', true),
          ],
        'ftp' => [
            ('host', 'FTP 主机', 'ftp.example.com', false),
            ('port', '端口（默认 21，FTPS 显式也填 21）', '21', false),
            ('user', '账号（空=匿名）', '', false),
            ('pass', '密码（只存本机）', '', true),
            ('tls', 'FTPS 加密填 1，不加密填 0', '0', false),
          ],
        'smb' => [
            ('host', 'SMB 主机', '192.168.1.10', false),
            ('share', '共享名', 'video', false),
            ('user', '账号（空=访客）', '', false),
            ('pass', '密码（只存本机）', '', true),
            ('domain', '域（可空）', '', false),
          ],
        'plex' => [
            ('url', 'Plex 服务器地址', 'http://192.168.1.10:32400', false),
            ('token', 'X-Plex-Token（或点下方 PIN 登录获取）', '', true),
          ],
        'ugreen' => [
            ('url', '绿联 WebDAV 地址', 'http://192.168.1.10:5005/', false),
            ('user', '账号', '', false),
            ('pass', '密码（只存本机）', '', true),
          ],
        'fnos' => [
            ('url', '飞牛 WebDAV 地址', 'http://192.168.1.10:5005/', false),
            ('user', '账号', '', false),
            ('pass', '密码（只存本机）', '', true),
          ],
        _ => [
            ('clientId', 'Client ID（自备应用）', '', false),
            ('clientSecret', 'Client Secret（只存本机）', '', true),
            ('code', '授权后粘贴回调地址或 code', '', false),
          ],
      };

  String get _loginHelp => switch (_kind) {
        'ugreen' =>
          '绿联影视海报墙是私有协议暂未接入；这里走绿联官方 WebDAV 文件层：应用中心安装 WebDAV Server 后填其地址（默认 5005/5006），可浏览文件并播放。',
        'fnos' =>
          '飞牛影视海报墙无公开 API 暂未接入；这里走 fnOS 自带 WebDAV 文件层：系统设置→文件共享协议开启 WebDAV（默认 5005/5006）后填地址，可浏览文件并播放。',
        'plex' =>
          '填服务器地址和 token，或点「PIN 登录」在 plex.tv/link 输入代码授权后自动填 token（服务器地址仍需自己填）。',
        'smb' => '纯 Dart SMB2 接入（NTLMv2）；强制 SMB3 加密的共享暂不支持，报错会明说。',
        'ftp' => '播放走本机代理转发，支持拖进度；FTPS 自签名证书会被拒绝并明说。',
        'onedrive' =>
          '需自备 Microsoft Entra 应用：Web 平台重定向 URI 填 http://localhost:53682/，委托权限 Files.Read.All + offline_access。填好 ID/Secret 后点「打开授权页」，授权后把浏览器地址栏整段粘贴回来。',
        'dropbox' =>
          '需自备 Dropbox 应用（Scoped access + Full Dropbox）：Permissions 勾 files.metadata.read、files.content.read 并 Submit，Redirect URI 填 http://localhost:53682/。填好后点「打开授权页」，授权后粘贴回调地址。',
        'gdrive' =>
          '需自备 Google Cloud 应用：启用 Drive API，OAuth 客户端选 Web，回调填 http://localhost:53682/，scope drive.readonly；Testing 状态需把自己加为测试用户（refresh 7 天过期需重授权）。填好后点「打开授权页」，授权后粘贴回调地址。',
        _ => '凭据只存本机，不进备份。',
      };

  static const _redirect = 'http://localhost:53682/';

  Future<void> _submitLogin() async {
    final cred = <String, String>{
      for (final f in _fields) f.$1: _c(f.$1).text.trim(),
    };
    setState(() => _busy = true);
    try {
      if (_isOAuth) {
        var code = cred.remove('code') ?? '';
        if (code.contains('code=')) {
          code = Uri.tryParse(code)?.queryParameters['code'] ?? code;
        }
        if (code.isEmpty) throw Exception('先点「打开授权页」授权，再粘贴回调地址');
        final merged = await OAuthDrives.exchangeCode(_kind, cred, code, _redirect);
        if ((merged['refreshToken'] ?? '').isEmpty) {
          _toast('没拿到离线授权，检查应用后台权限后重新授权');
        }
        await OAuthDrives.login(_kind, merged);
        await _saveCred(merged);
      } else {
        await _doLogin(cred);
        await _saveCred(cred);
      }
      _toast('${widget.inst.typeLabel}登录成功');
      _stack
        ..clear()
        ..add(('', '根目录'));
      await _load();
      unawaited(_fetchQuota());
    } catch (e) {
      _toast(_clean(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openAuth() async {
    final id = _c('clientId').text.trim();
    if (id.isEmpty) return _toast('先填 Client ID');
    final url = OAuthDrives.authUrl(_kind, id, _redirect);
    if (!await launchUrl(Uri.parse(url),
        mode: LaunchMode.externalApplication)) {
      _toast('打不开浏览器');
    }
  }

  Future<void> _plexPin() async {
    setState(() => _busy = true);
    try {
      final pin = await PlexNas.plexPinStart();
      if (!mounted) return;
      _toast('在 plex.tv/link 输入代码 ${pin['code']}');
      await launchUrl(Uri.parse(pin['url'] ?? 'https://plex.tv/link'),
          mode: LaunchMode.externalApplication);
      for (var i = 0; i < 60; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        final token = await PlexNas.plexPinPoll(pin['id'] ?? '');
        if (token != null && token.isNotEmpty) {
          _c('token').text = token;
          _toast('PIN 授权成功，填服务器地址后点登录');
          return;
        }
      }
      _toast('PIN 授权超时，重新点 PIN 登录');
    } catch (e) {
      _toast(_clean(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _logout() async {
    await _saveCred({});
    for (final c in _ctl.values) {
      c.clear();
    }
    setState(() {
      _files = [];
      _stack
        ..clear()
        ..add(('', '根目录'));
    });
    _toast('已退出登录，凭据已从本机删除');
  }

  // ---------- 文件 ----------
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final files = await _doList(_stack.last.$1);
      if (!mounted) return;
      setState(() => _files = files);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = _clean(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _open(CloudFile f) async {
    if (f.isDir) {
      setState(() => _stack.add((f.id, f.name)));
      await _load();
      return;
    }
    if (!f.isVideo && !f.isAudio) {
      _toast('暂只支持播放视频/音频文件');
      return;
    }
    setState(() => _busy = true);
    try {
      final play = await _doPlay(f);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            title: f.name,
            url: play.url,
            pic: '',
            headers: play.headers,
            sourceName: widget.inst.name,
          ),
        ),
      );
    } catch (e) {
      _toast(_clean(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _fmtSize(int b) {
    if (b <= 0) return '';
    const u = ['B', 'K', 'M', 'G', 'T'];
    var v = b.toDouble();
    var i = 0;
    while (v >= 1024 && i < u.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(i == 0 ? 0 : 1)}${u[i]}';
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!_loggedIn) return _loginPage();
    return _filesPage();
  }

  Widget _loginPage() {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.inst.name} 登录')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        children: [
          Text(_loginHelp,
              style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 16),
          for (final f in _fields) ...[
            TextField(
              controller: _c(f.$1),
              obscureText: f.$4,
              decoration: InputDecoration(
                labelText: f.$2,
                hintText: f.$3,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (_isOAuth)
            OutlinedButton(
              onPressed: _busy ? null : _openAuth,
              child: const Text('打开授权页'),
            ),
          if (_kind == 'plex')
            OutlinedButton(
              onPressed: _busy ? null : _plexPin,
              child: const Text('PIN 登录（plex.tv/link）'),
            ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy ? null : _submitLogin,
            child: Text(_busy ? '登录中…' : '登录'),
          ),
        ],
      ),
    );
  }

  Widget _filesPage() {
    final cs = Theme.of(context).colorScheme;
    var files = _files
        .where((f) =>
            _query.isEmpty || f.name.toLowerCase().contains(_query.toLowerCase()))
        .toList();
    files.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return _sort == 'size'
          ? b.size.compareTo(a.size)
          : a.name.compareTo(b.name);
    });
    return PopScope(
      canPop: _stack.length <= 1,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && _stack.length > 1) {
          setState(() => _stack.removeLast());
          await _load();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('${widget.inst.name}（${files.length}）'),
          actions: [
            IconButton(
              icon: Icon(_grid ? Icons.view_list : Icons.grid_view),
              onPressed: () => setState(() => _grid = !_grid),
            ),
            PopupMenuButton<String>(
              onSelected: (v) async {
                if (v == 'sortName') setState(() => _sort = 'name');
                if (v == 'sortSize') setState(() => _sort = 'size');
                if (v == 'refresh') await _load();
                if (v == 'logout') await _logout();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'sortName', child: Text('按名称排序')),
                PopupMenuItem(value: 'sortSize', child: Text('按大小排序')),
                PopupMenuItem(value: 'refresh', child: Text('刷新')),
                PopupMenuItem(value: 'logout', child: Text('退出登录')),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            if (_stack.length > 1)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () async {
                    setState(() => _stack.removeLast());
                    await _load();
                  },
                  icon: const Icon(Icons.arrow_back, size: 18),
                  label: Text(_stack.map((e) => e.$2).join(' / '),
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: ClearableSearchField(
                decoration: InputDecoration(
                  hintText: '搜索',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                      borderSide: BorderSide.none),
                  contentPadding: EdgeInsets.zero,
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error.isNotEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(_error, textAlign: TextAlign.center),
                                const SizedBox(height: 12),
                                FilledButton(
                                    onPressed: _load, child: const Text('重试')),
                                TextButton(
                                    onPressed: _logout,
                                    child: const Text('退出登录重新登录')),
                              ],
                            ),
                          ),
                        )
                      : files.isEmpty
                          ? const Center(child: Text('这里是空的'))
                          : _grid
                              ? GridView.builder(
                                  padding: const EdgeInsets.all(16),
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                          crossAxisCount: 2,
                                          crossAxisSpacing: 14,
                                          mainAxisSpacing: 14,
                                          childAspectRatio: 1.25),
                                  itemCount: files.length,
                                  itemBuilder: (_, i) => _tile(files[i], cs),
                                )
                              : ListView.separated(
                                  padding:
                                      const EdgeInsets.fromLTRB(16, 4, 16, 16),
                                  itemCount: files.length,
                                  separatorBuilder: (_, __) =>
                                      const SizedBox(height: 10),
                                  itemBuilder: (_, i) => _row(files[i], cs),
                                ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _icon(CloudFile f, ColorScheme cs) => Icon(
        f.isDir
            ? Icons.folder
            : f.isVideo
                ? Icons.movie
                : f.isAudio
                    ? Icons.audiotrack
                    : f.isImage
                        ? Icons.image
                        : Icons.insert_drive_file,
        size: 40,
        color: f.isDir ? Colors.amber : cs.primary,
      );

  Widget _tile(CloudFile f, ColorScheme cs) => InkWell(
        onTap: _busy ? null : () => _open(f),
        borderRadius: BorderRadius.circular(18),
        child: Container(
          decoration: BoxDecoration(
              color: cs.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(18)),
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _icon(f, cs),
              const Spacer(),
              Text(f.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              if (!f.isDir && f.size > 0)
                Text(_fmtSize(f.size),
                    style:
                        TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ],
          ),
        ),
      );

  Widget _row(CloudFile f, ColorScheme cs) => Container(
        decoration: BoxDecoration(
            color: cs.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(18)),
        child: ListTile(
          leading: _icon(f, cs),
          title: Text(f.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: !f.isDir && f.size > 0 ? Text(_fmtSize(f.size)) : null,
          trailing: f.isDir ? const Icon(Icons.chevron_right) : null,
          onTap: _busy ? null : () => _open(f),
        ),
      );
}
