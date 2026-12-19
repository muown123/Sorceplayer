import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../services/deep_link.dart';

/// 扫码添加：扫 sorce:// 专用链接二维码、订阅/源链接二维码，
/// 识别后交给 [DeepLink.handleScanned] 分流（添加/打开/播放）。
///
/// 入口：点播源「+」菜单「扫码添加」、专用链接页右上角扫码按钮。
/// 相机权限注入（iOS NSCameraUsageDescription / Android CAMERA）
/// 见《扫码注入说明.md》，workflow 在 flutter create 后注入。
/// Windows 无相机扫码实现：显示说明 + 粘贴链接兜底，不白屏。
class ScanPage extends StatefulWidget {
  const ScanPage({super.key});

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final MobileScannerController _controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.noDuplicates,
    formats: const [BarcodeFormat.qrCode],
  );
  bool _done = false;
  bool _torchOn = false;

  bool get _supported => Platform.isIOS || Platform.isAndroid;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 识别到内容：停相机、退回上一页，再分流处理
  /// （确认弹窗/播放页都走全局 navigator，不依赖本页 context）。
  Future<void> _onCode(String raw) async {
    if (_done) return;
    final text = raw.trim();
    if (text.isEmpty) return;
    _done = true;
    await _controller.stop();
    if (!mounted) return;
    Navigator.pop(context);
    await DeepLink.handleScanned(text);
  }

  void _onDetect(BarcodeCapture capture) {
    for (final barcode in capture.barcodes) {
      final value = barcode.rawValue;
      if (value != null && value.trim().isNotEmpty) {
        _onCode(value);
        return;
      }
    }
  }

  /// 从相册选一张二维码图片识别（截图里的码也能扫）。
  Future<void> _fromGallery() async {
    try {
      final picked =
          await ImagePicker().pickImage(source: ImageSource.gallery);
      if (picked == null) return;
      final capture = await _controller.analyzeImage(picked.path);
      final value = capture?.barcodes
          .map((b) => b.rawValue)
          .firstWhere((v) => v != null && v.trim().isNotEmpty,
              orElse: () => null);
      if (value == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('这张图片里没识别到二维码')));
        return;
      }
      await _onCode(value);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('相册识别失败：$e')));
    }
  }

  Future<void> _pasteFallback() async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('粘贴链接'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: 'sorce://… 或订阅链接',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dctx, ctl.text),
              child: const Text('确定')),
        ],
      ),
    );
    if (text != null && text.trim().isNotEmpty) await _onCode(text);
  }

  @override
  Widget build(BuildContext context) {
    if (!_supported) {
      return Scaffold(
        appBar: AppBar(title: const Text('扫码添加')),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.qr_code_scanner, size: 64),
              const SizedBox(height: 16),
              const Text(
                '这个平台没有相机扫码。用手机扫，或把二维码里的链接粘贴进来，效果一样。',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: _pasteFallback,
                icon: const Icon(Icons.content_paste),
                label: const Text('粘贴链接'),
              ),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('扫码添加'),
        actions: [
          IconButton(
            tooltip: '从相册识别',
            icon: const Icon(Icons.photo_library_outlined),
            onPressed: _fromGallery,
          ),
          IconButton(
            tooltip: _torchOn ? '关闪光灯' : '开闪光灯',
            icon: Icon(_torchOn ? Icons.flash_on : Icons.flash_off),
            onPressed: () async {
              await _controller.toggleTorch();
              if (mounted) setState(() => _torchOn = !_torchOn);
            },
          ),
          IconButton(
            tooltip: '切换摄像头',
            icon: const Icon(Icons.cameraswitch_outlined),
            onPressed: () => _controller.switchCamera(),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (ctx, error, child) => ColoredBox(
              color: Colors.black,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.no_photography_outlined,
                          color: Colors.white70, size: 48),
                      const SizedBox(height: 12),
                      Text(
                        error.errorCode ==
                                MobileScannerErrorCode.permissionDenied
                            ? '相机权限没开：去系统设置里给 Sorce 打开相机权限，再回来扫。'
                            : '相机打不开：${error.errorDetails?.message ?? error.errorCode}',
                        style: const TextStyle(color: Colors.white),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton(
                        onPressed: _fromGallery,
                        child: const Text('从相册识别'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 取景框
          Center(
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 2),
                borderRadius: BorderRadius.circular(16),
              ),
            ),
          ),
          const Positioned(
            left: 24,
            right: 24,
            bottom: 40,
            child: Text(
              '对准二维码：sorce:// 专用链接、订阅链接都能扫，识别后确认添加 / 打开 / 播放',
              style: TextStyle(color: Colors.white, fontSize: 13),
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }
}
