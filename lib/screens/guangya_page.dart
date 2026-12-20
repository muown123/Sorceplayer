import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/guangya.dart';
import '../widgets/cloud_icons.dart';
import '../widgets/confirm_delete.dart';
import 'player_page.dart';

/// 光鸭云盘：短信验证码 / App 扫码登录 + 文件浏览 + 视频播放。
class GuangyaPage extends StatefulWidget {
  const GuangyaPage({super.key});
  @override
  State<GuangyaPage> createState() => _GuangyaPageState();
}

class _GuangyaPageState extends State<GuangyaPage> {
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    Guangya.load().then((_) {
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return Guangya.loggedIn
        ? _GuangyaFilesPage(onLogout: () => setState(() {}))
        : _GuangyaLoginPage(onDone: () => setState(() {}));
  }
}

class _GuangyaLoginPage extends StatefulWidget {
  final VoidCallback onDone;
  const _GuangyaLoginPage({required this.onDone});
  @override
  State<_GuangyaLoginPage> createState() => _GuangyaLoginPageState();
}

class _GuangyaLoginPageState extends State<_GuangyaLoginPage> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  String _verificationId = '';
  bool _busy = false;
  int _countdown = 0;
  Timer? _timer;
  String _qrUri = '';
  String _deviceCode = '';
  Timer? _poll;
  bool _showQr = false;

  @override
  void dispose() {
    _timer?.cancel();
    _poll?.cancel();
    _phone.dispose();
    _code.dispose();
    super.dispose();
  }

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  Future<void> _sendCode() async {
    if (_phone.text.trim().isEmpty) return _toast('先填手机号');
    setState(() => _busy = true);
    try {
      _verificationId = await Guangya.sendSmsCode(_phone.text);
      _toast('验证码已发送');
      setState(() => _countdown = 60);
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || _countdown <= 0) return t.cancel();
        setState(() => _countdown--);
      });
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _login() async {
    if (_verificationId.isEmpty) return _toast('先获取验证码');
    if (_code.text.trim().isEmpty) return _toast('填短信验证码');
    setState(() => _busy = true);
    try {
      await Guangya.loginWithSms(_phone.text, _verificationId, _code.text);
      _toast('光鸭登录成功');
      widget.onDone();
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startQr() async {
    setState(() {
      _showQr = true;
      _busy = true;
      _qrUri = '';
    });
    try {
      final (uri, dc) = await Guangya.qrCode();
      if (!mounted) return;
      setState(() {
        _qrUri = uri;
        _deviceCode = dc;
      });
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
        try {
          if (await Guangya.pollQr(_deviceCode)) {
            _poll?.cancel();
            _toast('光鸭登录成功');
            widget.onDone();
          }
        } catch (e) {
          _poll?.cancel();
          _toast('$e'.replaceFirst('Exception: ', ''));
          if (mounted) setState(() => _qrUri = '');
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
    return Scaffold(
      appBar: AppBar(title: const Text('光鸭云盘登录')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Center(
              child: BrandIcon('guangya',
                  size: 56,
                  fallback: Icon(Icons.wb_sunny,
                      size: 56, color: Colors.amber.shade700))),
          const SizedBox(height: 8),
          const Text('手机号短信验证码登录',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text('光鸭无密码登录；验证码只发到光鸭官方，不保存。',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant)),
          const SizedBox(height: 20),
          TextField(
            controller: _phone,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: '手机号',
              hintText: '13800000000',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _code,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '短信验证码',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              onPressed: (_busy || _countdown > 0) ? null : _sendCode,
              child: Text(_countdown > 0 ? '${_countdown}s' : '获取验证码'),
            ),
          ]),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : _login,
            child: Text(_busy ? '处理中…' : '登录'),
          ),
          const SizedBox(height: 24),
          const Divider(),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _busy ? null : _startQr,
            icon: const Icon(Icons.qr_code_2),
            label: const Text('用光鸭 App 扫码登录'),
          ),
          if (_showQr) ...[
            const SizedBox(height: 16),
            if (_qrUri.isEmpty)
              const Center(child: CircularProgressIndicator())
            else
              Center(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  color: Colors.white,
                  child: QrImageView(data: _qrUri, size: 220),
                ),
              ),
            const SizedBox(height: 8),
            Text('打开光鸭 App 扫一扫，确认后自动登录；二维码失效点上方按钮刷新。',
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onSurfaceVariant)),
          ],
        ],
      ),
    );
  }
}

class _GuangyaFilesPage extends StatefulWidget {
  final VoidCallback onLogout;
  const _GuangyaFilesPage({required this.onLogout});
  @override
  State<_GuangyaFilesPage> createState() => _GuangyaFilesPageState();
}

class _GuangyaFilesPageState extends State<_GuangyaFilesPage> {
  final List<(String, String)> _stack = [('', '光鸭云盘')];
  List<GuangyaFile> _files = [];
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
      _files = await Guangya.list(_stack.last.$1);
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

  Future<void> _open(GuangyaFile f) async {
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
      final url = await Guangya.directUrl(f.id);
      if (!mounted) return;
      Navigator.pop(context);
      // 同目录视频做选集，方便连播下一集。
      final videos = _files.where((e) => e.isVideo).toList();
      final idx = videos.indexWhere((e) => e.id == f.id);
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            title: f.name,
            url: url,
            sourceName: '光鸭云盘',
            lines: idx >= 0
                ? [
                    (
                      '光鸭云盘',
                      [for (final v in videos) (v.name, 'guangya://${v.id}')]
                    )
                  ]
                : const [],
            episodeIndex: idx >= 0 ? idx : 0,
            resolver: (line, epName, raw) async {
              if (raw.startsWith('guangya://')) {
                return (
                  url: await Guangya.directUrl(raw.substring(10)),
                  headers: <String, String>{}
                );
              }
              return (url: raw, headers: <String, String>{});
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
            IconButton(
                icon: const Icon(Icons.refresh), onPressed: _load),
            PopupMenuButton<String>(
              onSelected: (v) async {
                if (v == 'logout') {
                  final ok = await confirmDelete(context,
                      title: '退出光鸭登录？',
                      content: '只清除本机保存的登录令牌，不影响光鸭账号和文件。',
                      confirmLabel: '退出');
                  if (ok) {
                    await Guangya.logout();
                    widget.onLogout();
                  }
                }
              },
              itemBuilder: (_) => [
                if (Guangya.phoneMasked.isNotEmpty)
                  PopupMenuItem(
                      enabled: false,
                      child: Text('账号 ${Guangya.phoneMasked}')),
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
                      Text(_error, textAlign: TextAlign.center),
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
                              subtitle: f.isDir
                                  ? null
                                  : Text(_size(f.size)),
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
