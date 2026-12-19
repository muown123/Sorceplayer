import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Emby/Jellyfin 添加结果。
typedef EmbyAddResult = ({
  String name,
  String remark,
  String server,
  List<String> backups,
  String username,
  String password,
});

/// 解析服务器地址：完整 URL 或 host[:port][/path] 拆成
/// (https, host, port, path)。解析不了返回 null。
({bool https, String host, int? port, String path})? parseServerAddress(
    String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  // 剪贴板常带说明文字，截取第一个 URL/域名片段
  final m = RegExp(r'(https?://[^\s，。；、]+|[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
          r'(?::\d{1,5})?(?:/[^\s，。；、]*)?)')
      .firstMatch(s);
  if (m != null) s = m.group(0)!;
  final hasScheme = s.contains('://');
  final uri = Uri.tryParse(hasScheme ? s : 'http://$s');
  if (uri == null || uri.host.isEmpty || !uri.host.contains('.') &&
      uri.host != 'localhost' &&
      !RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(uri.host)) {
    return null;
  }
  var path = uri.path.replaceAll(RegExp(r'/+$'), '');
  // 粘贴的是网页入口时去掉 /web 等尾巴，留服务器根/反代路径
  path = path.replaceAll(RegExp(r'/(web|emby/web)(/.*)?$'), '');
  return (
    https: hasScheme ? uri.scheme == 'https' : (uri.hasPort && uri.port == 443),
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: path,
  );
}

/// Emby/Jellyfin 添加页（照参考截图：名称/备注、主机/路径/端口/
/// HTTPS、用户/密码、备用线路）。打开时剪贴板有服务器地址自动填。
class EmbyAddPage extends StatefulWidget {
  /// 服务配置编辑时预填（名称/备注/地址/账号/备用线路），
  /// 为空是添加模式（打开自动读剪贴板地址）。
  final EmbyAddResult? initial;
  const EmbyAddPage({super.key, this.initial});

  @override
  State<EmbyAddPage> createState() => _EmbyAddPageState();
}

class _EmbyAddPageState extends State<EmbyAddPage> {
  final _name = TextEditingController();
  final _remark = TextEditingController();
  final _host = TextEditingController();
  final _path = TextEditingController();
  final _port = TextEditingController(text: '8096');
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final List<TextEditingController> _backups = [];
  bool _https = false;
  bool _showPass = false;
  bool _fromClipboard = false;

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    if (init != null) {
      _name.text = init.name;
      _remark.text = init.remark;
      final parsed = parseServerAddress(init.server);
      if (parsed != null) _apply(parsed);
      _user.text = init.username;
      _pass.text = init.password;
      for (final b in init.backups) {
        _backups.add(TextEditingController(text: b));
      }
    } else {
      _tryClipboard();
    }
  }

  @override
  void dispose() {
    for (final c in [_name, _remark, _host, _path, _port, _user, _pass, ..._backups]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _tryClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty || _host.text.isNotEmpty) return;
      final p = parseServerAddress(text);
      if (p == null || !mounted) return;
      // 只自动填像服务器地址的：带 scheme、端口或路径，或纯域名
      _apply(p);
      setState(() => _fromClipboard = true);
    } catch (_) {}
  }

  void _apply(({bool https, String host, int? port, String path}) p) {
    _host.text = p.host;
    _path.text = p.path;
    _https = p.https;
    _port.text = '${p.port ?? (p.https ? 443 : 8096)}';
  }

  void _onHostChanged(String v) {
    // 粘贴完整 URL 自动拆分到各字段
    if (v.contains('://') || v.contains('/') || v.contains(':')) {
      final p = parseServerAddress(v);
      if (p != null && p.host.isNotEmpty) {
        setState(() => _apply(p));
      }
    }
  }

  String _buildServer(String host, String path, String portText, bool https) {
    final port = int.tryParse(portText.trim());
    final scheme = https ? 'https' : 'http';
    final portPart =
        (port == null || (https && port == 443) || (!https && port == 80))
            ? ''
            : ':$port';
    var p = path.trim();
    if (p.isNotEmpty && !p.startsWith('/')) p = '/$p';
    p = p.replaceAll(RegExp(r'/+$'), '');
    return '$scheme://${host.trim()}$portPart$p';
  }

  void _save() {
    if (_host.text.trim().isEmpty) {
      _toast('请填写主机（服务器域名或 IP）');
      return;
    }
    if (_user.text.trim().isEmpty) {
      _toast('请填写用户名');
      return;
    }
    final backups = <String>[];
    for (final c in _backups) {
      final t = c.text.trim();
      if (t.isEmpty) continue;
      final p = parseServerAddress(t);
      backups.add(p == null
          ? t.replaceAll(RegExp(r'/+$'), '')
          : _buildServer(p.host, p.path, '${p.port ?? ''}', p.https));
    }
    Navigator.pop<EmbyAddResult>(context, (
      name: _name.text.trim(),
      remark: _remark.text.trim(),
      server: _buildServer(_host.text, _path.text, _port.text, _https),
      backups: backups,
      username: _user.text.trim(),
      password: _pass.text,
    ));
  }

  void _toast(String s) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Widget _row(String label, Widget field) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Row(children: [
          SizedBox(width: 72, child: Text(label)),
          Expanded(child: field),
        ]),
      );

  Widget _field(TextEditingController c, String hint,
          {bool obscure = false,
          TextInputType? keyboard,
          ValueChanged<String>? onChanged,
          Widget? suffix}) =>
      TextField(
        controller: c,
        obscureText: obscure,
        keyboardType: keyboard,
        onChanged: onChanged,
        decoration: InputDecoration(
          hintText: hint,
          border: InputBorder.none,
          suffixIcon: suffix,
        ),
      );

  Widget _card(List<Widget> children) => Card(
        margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Column(children: children),
      );

  Widget _section(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(32, 18, 16, 2),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(t,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.initial == null ? 'Emby / Jellyfin' : '服务配置'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.tonal(
                onPressed: _save, child: const Text('保存')),
          ),
        ],
      ),
      body: ListView(children: [
        if (_fromClipboard)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 12, 16, 0),
            child: Text('已从剪贴板自动填入服务器地址，核对后填账号密码',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.primary)),
          ),
        _card([
          _row('名称', _field(_name, '名称（可空）')),
          const Divider(height: 1, indent: 16, endIndent: 16),
          _row('备注', _field(_remark, '备注（可选）')),
        ]),
        _section('服务器地址'),
        _card([
          _row(
              '主机',
              _field(_host, '域名或 IP，可直接粘贴完整地址',
                  keyboard: TextInputType.url, onChanged: _onHostChanged)),
          const Divider(height: 1, indent: 16, endIndent: 16),
          _row('路径', _field(_path, '路径（可选）')),
          const Divider(height: 1, indent: 16, endIndent: 16),
          _row('端口',
              _field(_port, '8096', keyboard: TextInputType.number)),
          const Divider(height: 1, indent: 16, endIndent: 16),
          _row(
              'HTTPS',
              Align(
                alignment: Alignment.centerRight,
                child: Switch(
                  value: _https,
                  onChanged: (v) => setState(() {
                    _https = v;
                    // 端口还是默认时跟随开关
                    if (_port.text == '8096' || _port.text == '443') {
                      _port.text = v ? '443' : '8096';
                    }
                  }),
                ),
              )),
        ]),
        _section('登录信息'),
        _card([
          _row('用户', _field(_user, '用户名')),
          const Divider(height: 1, indent: 16, endIndent: 16),
          _row(
              '密码',
              _field(_pass, '密码',
                  obscure: !_showPass,
                  suffix: IconButton(
                    icon: Icon(_showPass
                        ? Icons.visibility
                        : Icons.visibility_off),
                    onPressed: () =>
                        setState(() => _showPass = !_showPass),
                  ))),
        ]),
        _section('备用线路'),
        _card([
          for (var i = 0; i < _backups.length; i++) ...[
            _row(
                '线路${i + 1}',
                _field(_backups[i], '备用服务器地址',
                    keyboard: TextInputType.url,
                    suffix: IconButton(
                      icon: const Icon(Icons.remove_circle_outline),
                      onPressed: () => setState(() {
                        _backups[i].dispose();
                        _backups.removeAt(i);
                      }),
                    ))),
            const Divider(height: 1, indent: 16, endIndent: 16),
          ],
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('添加备用线路'),
            subtitle: const Text('主线路连不上时自动切换'),
            onTap: () =>
                setState(() => _backups.add(TextEditingController())),
          ),
        ]),
        const SizedBox(height: 32),
      ]),
    );
  }
}
