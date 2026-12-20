import 'package:flutter/material.dart';
import '../widgets/responsive.dart';
import '../widgets/confirm_delete.dart';
import 'package:flutter/services.dart';

import '../services/emby_spider.dart';
import '../services/source_config.dart';

/// 源配置页：按源自身需求显示 Cookie / Worker 中转 / 账号登录 /
/// 调试日志（见 SourceConfigNeeds）。无需配置的源不显示
/// Cookie 与账号登录等输入框，只显示说明。
///
/// configKey 统一用源 URL（订阅链接 / Rex 模块链接 / 服务器地址），
/// 与 RexSpider、EmbySpider 读取的键一致。
/// isServer=true 时显示 Emby/Jellyfin 登录按钮（验证并保存 token）。
class SourceConfigPage extends StatefulWidget {
  final String title;
  final String configKey;
  final bool isServer;
  final SourceConfigNeeds needs;
  const SourceConfigPage({
    super.key,
    required this.title,
    required this.configKey,
    this.isServer = false,
    this.needs = SourceConfigNeeds.entry,
  });

  @override
  State<SourceConfigPage> createState() => _SourceConfigPageState();
}

class _SourceConfigPageState extends State<SourceConfigPage> {
  final _cookie = TextEditingController();
  final _worker = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _debug = false;
  bool _loading = true;
  bool _loggingIn = false;
  String _tokenState = '';

  // 实际显示项：按 needs；已有旧配置的项强制显示，
  // 免得藏起来清不掉（保存时只写显示项，隐藏项原样保留）。
  bool _showCookie = false;
  bool _showWorker = false;
  bool _showAccount = false;
  bool _showDebug = false;
  bool get _showAny =>
      _showCookie || _showWorker || _showAccount || _showDebug;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cfg = await SourceConfigs.load(widget.configKey);
    if (!mounted) return;
    setState(() {
      _cookie.text = cfg.cookie;
      _worker.text = cfg.workerUrl;
      _username.text = cfg.username;
      _password.text = cfg.password;
      _debug = cfg.debug;
      _tokenState = cfg.token.isEmpty ? '未登录' : '已保存登录 token';
      final n = widget.needs;
      _showCookie = n.cookie || cfg.cookie.isNotEmpty;
      _showWorker = n.worker || cfg.workerUrl.isNotEmpty;
      _showAccount =
          n.account || cfg.username.isNotEmpty || cfg.password.isNotEmpty;
      _showDebug = n.debug || cfg.debug;
      _loading = false;
    });
  }

  Future<SourceConfig> _save() async {
    final old = await SourceConfigs.load(widget.configKey);
    final cfg = old.copyWith(
      cookie: _showCookie ? _cookie.text.trim() : null,
      workerUrl: _showWorker ? _worker.text.trim() : null,
      username: _showAccount ? _username.text.trim() : null,
      password: _showAccount ? _password.text : null,
      debug: _showDebug ? _debug : null,
    );
    await SourceConfigs.save(widget.configKey, cfg);
    return cfg;
  }

  Future<void> _login() async {
    setState(() => _loggingIn = true);
    try {
      await _save();
      final serverName = await EmbySpider.login(
        server: widget.configKey,
        username: _username.text.trim(),
        password: _password.text,
      );
      if (!mounted) return;
      setState(() => _tokenState = '已保存登录 token');
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(serverName.isEmpty
              ? '登录成功'
              : '登录成功（$serverName）')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _loggingIn = false);
    }
  }

  @override
  void dispose() {
    _cookie.dispose();
    _worker.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final logs = SourceDebugLog.of(widget.configKey);
    return Scaffold(
      appBar: AppBar(title: Text('源配置 · ${widget.title}')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                Text(widget.configKey,
                    style: Theme.of(context).textTheme.bodySmall),
                if (widget.needs.note.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(widget.needs.note),
                ],
                if (!_showAny) ...[
                  const SizedBox(height: 24),
                  const Icon(Icons.check_circle_outline, size: 40),
                  const SizedBox(height: 8),
                  const Text('无需配置'),
                ],
                if (_showCookie) ...[
                const SizedBox(height: 16),
                Text('Cookie', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                const Text('整串粘贴（如 a=1; b=2），注入该源的请求头，'
                    '用于需要登录态的源。'),
                const SizedBox(height: 8),
                TextField(
                  controller: _cookie,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    hintText: 'Cookie（可空）',
                  ),
                ),
                ],
                if (_showWorker) ...[
                const SizedBox(height: 20),
                Text('Worker 中转地址',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                const Text('可选。请求改走你的 Cloudflare Worker 中转，'
                    '如 https://xxx.workers.dev/proxy?url= ；'
                    '填裸地址则按 地址/?url=原地址 拼接。'
                    '图片与播放直链不走中转。'),
                const SizedBox(height: 8),
                TextField(
                  controller: _worker,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    hintText: 'https://xxx.workers.dev/proxy?url=（可空）',
                  ),
                ),
                ],
                if (_showAccount) ...[
                const SizedBox(height: 20),
                Text('账号登录', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(widget.isServer
                    ? 'Emby/Jellyfin 账号，登录后保存 token，过期自动重登。$_tokenState。'
                    : '需要账号的源填这里（保存本机，不进订阅导出）。'),
                const SizedBox(height: 8),
                TextField(
                  controller: _username,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    labelText: '用户名',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _password,
                  obscureText: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    labelText: '密码',
                  ),
                ),
                if (widget.isServer) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _loggingIn ? null : _login,
                    icon: _loggingIn
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.login),
                    label: const Text('登录并保存 token'),
                  ),
                ],
                ],
                if (_showDebug) ...[
                const SizedBox(height: 20),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('调试日志'),
                  subtitle: const Text('记录该源请求/响应（Cookie/token 打码），'
                      '排查源失效时打开，平时关。'),
                  value: _debug,
                  onChanged: (v) => setState(() => _debug = v),
                ),
                if (logs.isNotEmpty) ...[
                  Row(
                    children: [
                      Text('日志（${logs.length} 条）',
                          style: Theme.of(context).textTheme.titleMedium),
                      const Spacer(),
                      TextButton(
                        onPressed: () async {
                          await Clipboard.setData(
                              ClipboardData(text: logs.join('\n')));
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('日志已复制')));
                        },
                        child: const Text('复制'),
                      ),
                      TextButton(
                        onPressed: () async {
                          final ok = await confirmDelete(context,
                              title: '清空调试日志',
                              content: '清空「${widget.title}」的 ${logs.length} 条调试日志？',
                              confirmLabel: '清空');
                          if (!ok || !mounted) return;
                          setState(
                              () => SourceDebugLog.clear(widget.configKey));
                        },
                        child: const Text('清空'),
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: SelectableText(
                      logs.reversed.join('\n'),
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 12),
                    ),
                  ),
                ],
                ],
                if (_showAny) ...[
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: () async {
                    await _save();
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('源配置已保存')));
                    Navigator.pop(context);
                  },
                  child: const Text('保存'),
                ),
                ],
              ],
            ),
    );
  }
}
