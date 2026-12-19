import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/cloud_drives.dart';
import '../widgets/confirm_delete.dart';
import 'player_page.dart';

/// 115 / 夸克 / UC / 百度 / 天翼云盘：扫码或 Cookie 登录 +
/// 文件浏览 + 视频播放。凭据只存本机，不进日志/备份。
class CloudDrivePage extends StatefulWidget {
  final CloudKind kind;
  const CloudDrivePage({super.key, required this.kind});
  @override
  State<CloudDrivePage> createState() => _CloudDrivePageState();
}

class _CloudDrivePageState extends State<CloudDrivePage> {
  bool _ready = false;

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
    return CloudDrives.loggedIn(widget.kind)
        ? _CloudFilesPage(
            kind: widget.kind, onLogout: () => setState(() {}))
        : _CloudLoginPage(
            kind: widget.kind, onDone: () => setState(() {}));
  }
}

class _CloudLoginPage extends StatefulWidget {
  final CloudKind kind;
  final VoidCallback onDone;
  const _CloudLoginPage({required this.kind, required this.onDone});
  @override
  State<_CloudLoginPage> createState() => _CloudLoginPageState();
}

class _CloudLoginPageState extends State<_CloudLoginPage> {
  final _cookie = TextEditingController();
  bool _busy = false;
  String _qrData = '';
  String _qrCred = '';
  Timer? _poll;

  @override
  void dispose() {
    _poll?.cancel();
    _cookie.dispose();
    super.dispose();
  }

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  Future<void> _loginCookie() async {
    if (_cookie.text.trim().isEmpty) return _toast('先粘贴 Cookie');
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
          Icon(Icons.cloud, size: 56, color: cs.primary),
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
          const SizedBox(height: 16),
          TextField(
            controller: _cookie,
            minLines: 3,
            maxLines: 6,
            decoration: InputDecoration(
              labelText: '粘贴 Cookie',
              hintText: k.cookieHint,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Text(
              '获取方法：电脑浏览器登录网盘网页版，按 F12 打开开发者工具，'
              '在网络请求或 Application → Cookies 里复制整段 Cookie。'
              'Cookie 等同登录状态，不要发给任何人。',
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
          const SizedBox(height: 16),
          OutlinedButton(
            onPressed: _busy ? null : _loginCookie,
            child: Text(_busy ? '验证中…' : '用 Cookie 登录'),
          ),
        ],
      ),
    );
  }
}

class _CloudFilesPage extends StatefulWidget {
  final CloudKind kind;
  final VoidCallback onLogout;
  const _CloudFilesPage({required this.kind, required this.onLogout});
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

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      _files = await CloudDrives.list(widget.kind, _stack.last.$1);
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
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(_error, textAlign: TextAlign.center),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(onPressed: _load, child: const Text('重试')),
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
