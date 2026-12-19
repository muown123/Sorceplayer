import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/deep_link.dart';
import 'scan_page.dart';

/// 专用链接生成工具：粘贴源/直链链接，生成 sorce:// 链接。
///
/// 生成的链接发到聊天/网页/二维码里，别人（或自己）点一下
/// 就唤起 Sorce：add 添加源、open 打开订阅、play 直接播放。
/// 做法说明见页面底部与《专用链接注入说明.md》。
class DeepLinkPage extends StatefulWidget {
  const DeepLinkPage({super.key});

  @override
  State<DeepLinkPage> createState() => _DeepLinkPageState();
}

class _DeepLinkPageState extends State<DeepLinkPage> {
  final _urlCtl = TextEditingController();
  final _nameCtl = TextEditingController();
  String _action = 'add';

  @override
  void dispose() {
    _urlCtl.dispose();
    _nameCtl.dispose();
    super.dispose();
  }

  String get _link {
    final url = _urlCtl.text.trim();
    if (url.isEmpty) return '';
    return DeepLink.build(_action,
        url: url,
        name: _action == 'play' ? '' : _nameCtl.text,
        title: _action == 'play' ? _nameCtl.text : '');
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return;
    setState(() => _urlCtl.text = text);
  }

  Future<void> _copy() async {
    if (_link.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _link));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('专用链接已复制')));
  }

  @override
  Widget build(BuildContext context) {
    final link = _link;
    return Scaffold(
      appBar: AppBar(
        title: const Text('专用链接'),
        actions: [
          IconButton(
            tooltip: '扫码添加',
            icon: const Icon(Icons.qr_code_scanner),
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const ScanPage())),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            '把源链接做成 sorce:// 专用链接：点一下就唤起 Sorce '
            '添加源 / 打开订阅 / 直接播放，像 Rex、映匣的专用链接一样。',
          ),
          const SizedBox(height: 16),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'add', label: Text('添加源')),
              ButtonSegment(value: 'open', label: Text('打开订阅')),
              ButtonSegment(value: 'play', label: Text('直接播放')),
            ],
            selected: {_action},
            onSelectionChanged: (s) => setState(() => _action = s.first),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _urlCtl,
            decoration: InputDecoration(
              labelText: _action == 'play'
                  ? '播放直链（m3u8/mp4…）'
                  : '源链接（订阅/直播/漫画/音乐…任意格式）',
              border: const OutlineInputBorder(),
              suffixIcon: TextButton(
                  onPressed: _paste, child: const Text('粘贴')),
            ),
            keyboardType: TextInputType.url,
            maxLines: 2,
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _nameCtl,
            decoration: InputDecoration(
              labelText: _action == 'play' ? '标题（可空）' : '名称（可空，自动取源名）',
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 20),
          if (link.isEmpty)
            const Text('粘贴链接后这里生成专用链接和二维码。',
                style: TextStyle(color: Colors.grey))
          else ...[
            SelectableText(link, style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _copy,
                  icon: const Icon(Icons.copy),
                  label: const Text('复制链接'),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: () => DeepLink.handle(Uri.parse(link)),
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('本机试一下'),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Center(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: QrImageView(
                  data: link,
                  size: 220,
                  backgroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Center(
                child: Text('扫码同样唤起 Sorce（需已安装）',
                    style: TextStyle(color: Colors.grey, fontSize: 12))),
          ],
          const SizedBox(height: 28),
          Text('怎么做链接（手写也可以）',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const SelectableText(
            '格式：sorce://动作?url=编码后的链接&name=名字\n\n'
            '· 添加源：sorce://add?url=…&name=…&group=分组\n'
            '· 打开订阅：sorce://open?url=…&name=…\n'
            '· 直接播放：sorce://play?url=…&title=标题&referer=…\n\n'
            'url 参数必须 URL 编码（链接里的 ? & = 要转成 %3F %26 %3D），'
            '用本页生成最省事，不会串位。\n\n'
            '放到网页里：<a href="sorce://add?url=…">一键添加</a>\n'
            '放到 Markdown 里：[一键添加](sorce://add?url=…)\n\n'
            '注意：带 ticket/token 的订阅链接做成专用链接后，'
            '链接本身就是钥匙，不要公开发。对方没装 Sorce 时点了没反应。',
            style: TextStyle(fontSize: 13, height: 1.5),
          ),
        ],
      ),
    );
  }
}
