/// 加密源判定（严谨版）：什么就是什么，不凭文件名猜。
///
/// 只认内容证据：
/// - 文件头确为 `REXENC`（独立一行/后跟空白或 `{`）→ Rex 加密模块
/// - 文件头确为 `FWENC` / `FWENC2` → Forward 加密模块
/// - 文件头确为 `WBXJS1.` → WeBox 加密源
/// 唯一认文件名的情形是 `.webox.enc` 扩展名本身即 WeBox
/// 加密格式声明；但内容若是明文（WeBox.define /
/// WidgetMetadata 等明文特征）仍按明文正常打开。
/// 文件名带 `enc`（如 `xxx enc.js` / `xxx-enc.js`）不构成
/// 加密证据：明文照常打开，打不开按真实原因（格式无法
/// 识别/文件缺失/网络错误等）提示，不乱扣加密帽子。
class EncryptedSource {
  EncryptedSource._();

  /// 明文源特征：出现即证明内容是明文，不因文件名判加密。
  static const _plainMarkers = [
    'WidgetMetadata',
    'WeBox.define',
    'var rule',
    'class Spider',
    'def homeContent',
    '"manifest"',
    "'manifest'",
    '"sites"',
    '#EXTM3U',
  ];

  static String _head(String text) {
    var t = text.trimLeft();
    if (t.startsWith('\uFEFF')) t = t.substring(1).trimLeft();
    return t;
  }

  /// 从引用（文件名/本地路径/链接）取小写文件名（去 query）。
  static String _baseName(String name) {
    var n = name.trim().split('?').first.split('#').first;
    n = n.replaceAll('\\', '/');
    final segs = n.split('/').where((e) => e.isNotEmpty).toList();
    var base = segs.isEmpty ? n : segs.last;
    try {
      base = Uri.decodeComponent(base);
    } catch (_) {}
    return base.toLowerCase();
  }

  /// `.webox.enc` 扩展名（WeBox 加密格式声明）。
  static bool isWeBoxEncName(String name) =>
      _baseName(name).endsWith('.webox.enc');

  static bool _looksPlain(String text) {
    final t = _head(text);
    if (t.startsWith('{') || t.startsWith('[') || t.startsWith('<')) {
      return true;
    }
    return _plainMarkers.any(t.contains);
  }

  /// 内容文件头命中的加密种类：'rex' / 'forward' / 'webox'，
  /// 无确凿证据返回 null。仅凭 `.webox.enc` 扩展名且内容
  /// 非明文时判 'webox'；其余文件名一律不作数。
  static String? kindOf(String text, {String name = ''}) {
    final t = _head(text);
    if (RegExp(r'^REXENC(?=$|[\s{])').hasMatch(t)) return 'rex';
    if (RegExp(r'^FWENC2?(?=$|[\s{])').hasMatch(t)) return 'forward';
    if (t.startsWith('WBXJS1.')) return 'webox';
    if (isWeBoxEncName(name) && !_looksPlain(t)) return 'webox';
    return null;
  }

  /// 实际命中的证据（文件头 token 或 .webox.enc），
  /// 无确凿加密返回空串。提示里写它，不写猜的。
  static String evidenceOf(String text, {String name = ''}) {
    final t = _head(text);
    if (RegExp(r'^REXENC(?=$|[\s{])').hasMatch(t)) return '文件头 REXENC';
    final fw = RegExp(r'^(FWENC2?)(?=$|[\s{])').firstMatch(t);
    if (fw != null) return '文件头 ${fw.group(1)}';
    if (t.startsWith('WBXJS1.')) return '文件头 WBXJS1';
    if (isWeBoxEncName(name) && !_looksPlain(t)) return '.webox.enc';
    return '';
  }

  /// 只有文件名、没有内容时能下的结论：仅 `.webox.enc`
  /// 扩展名可判 WeBox 加密，其余（含带 enc 的文件名）
  /// 一律返回 null，不猜。
  static String? kindOfNameOnly(String name) =>
      isWeBoxEncName(name) ? 'webox' : null;

  static String labelOf(String kind) => switch (kind) {
        'rex' => 'Rex 加密模块',
        'forward' => 'Forward 加密模块',
        'webox' => 'WeBox 加密源',
        _ => '加密源',
      };

  /// 按种类给准确提示（[evidence] 为实际命中的文件头/
  /// 扩展名，如 REXENC / FWENC2 / WBXJS1 / .webox.enc）。
  static String messageForKind(String kind, {String evidence = ''}) {
    final ev = evidence.isEmpty ? '' : '（$evidence）';
    return switch (kind) {
      'rex' => '这是 Rex 加密模块$ev，Sorce 无法解密，'
          '请在 Rex 中使用或导入明文版',
      'forward' => '这是 Forward 加密模块$ev，Sorce 无法解密，'
          '请在 Forward 中使用或导入明文版',
      'webox' => '这是 WeBox 加密源$ev，Sorce 无法解密，'
          '请在 WeBox 中使用或导入明文版',
      _ => '这是加密源$ev，Sorce 无法解密，请导入明文版',
    };
  }

  /// 内容判定 + 准确提示；非加密（或无确凿证据）返回 null，
  /// 调用方按真实原因另行提示。
  static String? messageOf(String text, {String name = ''}) {
    final t = _head(text);
    if (RegExp(r'^REXENC(?=$|[\s{])').hasMatch(t)) {
      return messageForKind('rex', evidence: '文件头 REXENC');
    }
    final fw = RegExp(r'^(FWENC2?)(?=$|[\s{])').firstMatch(t);
    if (fw != null) {
      return messageForKind('forward', evidence: '文件头 ${fw.group(1)}');
    }
    if (t.startsWith('WBXJS1.')) {
      return messageForKind('webox', evidence: '文件头 WBXJS1');
    }
    if (isWeBoxEncName(name) && !_looksPlain(t)) {
      return messageForKind('webox', evidence: '.webox.enc');
    }
    return null;
  }

  /// 仅凭文件名能给的提示（文件缺失/同步判定等拿不到
  /// 内容时）：只有 `.webox.enc` 给 WeBox 提示，其余 null。
  static String? messageOfNameOnly(String name) => isWeBoxEncName(name)
      ? messageForKind('webox', evidence: '.webox.enc')
      : null;
}
