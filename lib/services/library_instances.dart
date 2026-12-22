import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'cloud_drives.dart';
import 'guangya.dart';

/// 资源库多账号实例（2026-12-21 Fujii：右上角添加照参考图，
/// 可添加多个网盘、同网盘多个账号）。
///
/// 网盘引擎（CloudDrives）是「每种网盘一份凭据」的单例，
/// 多账号用凭据槽位切换实现：每个额外账号一份独立槽位
/// （cloud_inst_<id>_cred，只存本机、不进备份白名单），
/// 打开某账号时把它的凭据换入引擎单例，退出后把凭据
/// 写回槽位并恢复内置卡账号。内置卡账号的凭据在被换出时
/// 暂存 cloud_<kind>_default_cred，恢复时写回。
/// Emby/Jellyfin 本就是多服务器列表，不走这里。
class LibraryInstance {
  final String id;
  final String kindId; // CloudKind.id
  final String name;
  final int createdAtMs;
  final int lastOpenedMs;
  final int quotaUsed; // 字节，0 = 未取到（不编造）
  final int quotaTotal;
  final int lastLoginMs; // 最近登录成功时间，0 = 无记录（不编造）
  const LibraryInstance({
    required this.id,
    required this.kindId,
    required this.name,
    required this.createdAtMs,
    this.lastOpenedMs = 0,
    this.quotaUsed = 0,
    this.quotaTotal = 0,
    this.lastLoginMs = 0,
  });

  CloudKind? get kind => cloudKindFromId(kindId);
  bool get isGuangya => kindId == 'guangya';
  bool get isExtra => extraKindLabels.containsKey(kindId);
  String get typeLabel => isGuangya
      ? '光鸭云盘'
      : (kind?.label ?? extraKindLabels[kindId] ?? kindId);

  /// 2026-12-22 新接入 9 类（extra_drive_page.dart 通用页，
  /// 凭据 JSON 存同一槽位，不走 CloudDrives 引擎换入）。
  static const extraKindLabels = {
    'webdav': 'WebDAV',
    'smb': 'SMB',
    'ftp': 'FTP',
    'plex': 'Plex',
    'ugreen': '绿联云',
    'fnos': '飞牛影视',
    'onedrive': 'OneDrive',
    'dropbox': 'Dropbox',
    'gdrive': 'Google Drive',
  };

  LibraryInstance copyWith(
          {String? name,
          int? lastOpenedMs,
          int? quotaUsed,
          int? quotaTotal,
          int? lastLoginMs}) =>
      LibraryInstance(
        id: id,
        kindId: kindId,
        name: name ?? this.name,
        createdAtMs: createdAtMs,
        lastOpenedMs: lastOpenedMs ?? this.lastOpenedMs,
        quotaUsed: quotaUsed ?? this.quotaUsed,
        quotaTotal: quotaTotal ?? this.quotaTotal,
        lastLoginMs: lastLoginMs ?? this.lastLoginMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kindId,
        'name': name,
        'createdAt': createdAtMs,
        'lastOpened': lastOpenedMs,
        'quotaUsed': quotaUsed,
        'quotaTotal': quotaTotal,
        'lastLogin': lastLoginMs,
      };

  static LibraryInstance? fromJson(Map<String, dynamic> j) {
    final id = '${j['id'] ?? ''}';
    final kindId = '${j['kind'] ?? ''}';
    if (id.isEmpty ||
        (kindId != 'guangya' &&
            cloudKindFromId(kindId) == null &&
            !extraKindLabels.containsKey(kindId))) {
      return null;
    }
    int n(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;
    return LibraryInstance(
      id: id,
      kindId: kindId,
      name: '${j['name'] ?? ''}',
      createdAtMs: n(j['createdAt']),
      lastOpenedMs: n(j['lastOpened']),
      quotaUsed: n(j['quotaUsed']),
      quotaTotal: n(j['quotaTotal']),
      lastLoginMs: n(j['lastLogin']),
    );
  }
}

class LibraryInstances {
  static const _listKey = 'library_instances_v1';
  static String _credKey(String id) => 'cloud_inst_${id}_cred';
  static String _defaultCredKey(CloudKind k) => 'cloud_${k.id}_default_cred';
  static String _activeKey(CloudKind k) => 'cloud_${k.id}_active_inst';

  static Future<List<LibraryInstance>> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_listKey) ?? '';
    if (raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return [
        for (final e in list)
          if (e is Map) LibraryInstance.fromJson(e.cast<String, dynamic>()),
      ].whereType<LibraryInstance>().toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _save(List<LibraryInstance> list) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(
        _listKey, jsonEncode([for (final e in list) e.toJson()]));
  }

  /// 新建一个账号实例（尚未登录，凭据槽位为空）。
  /// 名称默认「<网盘名> 2/3/…」，与已有实例不重名。
  static Future<LibraryInstance> create(CloudKind kind) =>
      _create(kind.id, kind.label);

  static Future<LibraryInstance> createGuangya() =>
      _create('guangya', '光鸭云盘');

  static Future<LibraryInstance> createExtra(String kindId) =>
      _create(kindId, LibraryInstance.extraKindLabels[kindId] ?? kindId);

  /// 新接入 9 类的凭据（JSON，只存本机槽位、不进备份）。
  static Future<Map<String, String>> extraCred(LibraryInstance inst) async {
    final p = await SharedPreferences.getInstance();
    try {
      final j = jsonDecode(p.getString(_credKey(inst.id)) ?? '');
      if (j is Map) {
        return {for (final e in j.entries) '${e.key}': '${e.value ?? ''}'};
      }
    } catch (_) {}
    return {};
  }

  static Future<void> saveExtraCred(
      LibraryInstance inst, Map<String, String> cred) async {
    final p = await SharedPreferences.getInstance();
    if (cred.isEmpty) {
      await p.remove(_credKey(inst.id));
    } else {
      await p.setString(_credKey(inst.id), jsonEncode(cred));
    }
  }

  static Future<LibraryInstance> _create(String kindId, String label) async {
    final list = await load();
    final same = list.where((e) => e.kindId == kindId).length;
    final now = DateTime.now().millisecondsSinceEpoch;
    final inst = LibraryInstance(
      id: '${kindId}_$now',
      kindId: kindId,
      // 新接入 9 类无内置卡，第一个就叫本名；网盘额外账号从 2 起
      name: LibraryInstance.extraKindLabels.containsKey(kindId) && same == 0
          ? label
          : '$label ${same + (LibraryInstance.extraKindLabels.containsKey(kindId) ? 1 : 2)}',
      createdAtMs: now,
    );
    await _save([...list, inst]);
    return inst;
  }

  static Future<void> update(LibraryInstance inst) async {
    final list = await load();
    await _save([
      for (final e in list) if (e.id == inst.id) inst else e,
    ]);
  }

  /// 删除实例及其凭据槽位（调用方先二次确认）。
  static Future<void> remove(LibraryInstance inst) async {
    final list = await load();
    await _save([for (final e in list) if (e.id != inst.id) e]);
    final p = await SharedPreferences.getInstance();
    await p.remove(_credKey(inst.id));
  }

  static Future<bool> hasCredential(LibraryInstance inst) async {
    final p = await SharedPreferences.getInstance();
    final cred = p.getString(_credKey(inst.id)) ?? '';
    if (inst.isExtra) return cred.isNotEmpty && cred != '{}';
    if (!inst.isGuangya) return cred.isNotEmpty;
    try {
      final j = (jsonDecode(cred) as Map).cast<String, dynamic>();
      return '${j['access'] ?? ''}'.isNotEmpty ||
          '${j['refresh'] ?? ''}'.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 把当前引擎单例里的凭据写回它所属的槽位
  /// （当前激活的实例，或内置卡账号）。
  static Future<void> _stashCurrent(CloudKind kind) async {
    final p = await SharedPreferences.getInstance();
    final activeId = p.getString(_activeKey(kind)) ?? '';
    final cred = CloudDrives.exportCredential(kind);
    if (activeId.isEmpty) {
      await p.setString(_defaultCredKey(kind), cred);
    } else {
      await p.setString(_credKey(activeId), cred);
    }
  }

  /// 激活某账号实例：其凭据换入引擎单例。
  /// 之后打开 CloudDrivePage(kind) 即该账号。
  static Future<void> activate(LibraryInstance inst) async {
    if (inst.isExtra) {
      await update(inst.copyWith(
          lastOpenedMs: DateTime.now().millisecondsSinceEpoch));
      return;
    }
    if (inst.isGuangya) {
      await Guangya.load();
      final p = await SharedPreferences.getInstance();
      final activeId = p.getString('guangya_active_inst') ?? '';
      await p.setString(
          activeId.isEmpty ? 'guangya_default_cred' : _credKey(activeId),
          Guangya.exportCredential());
      if (activeId.isEmpty) {
        await p.setInt('guangya_default_last_login', Guangya.lastLoginMs);
      }
      await Guangya.importCredential(p.getString(_credKey(inst.id)) ?? '');
      await Guangya.setLastLoginMs(inst.lastLoginMs);
      await p.setString('guangya_active_inst', inst.id);
      await update(inst.copyWith(
          lastOpenedMs: DateTime.now().millisecondsSinceEpoch));
      return;
    }
    final kind = inst.kind;
    if (kind == null) return;
    await CloudDrives.load();
    await _stashCurrent(kind);
    final p = await SharedPreferences.getInstance();
    if ((p.getString(_activeKey(kind)) ?? '').isEmpty) {
      await p.setInt(
          'cloud_${kind.id}_default_last_login', CloudDrives.lastLoginMs(kind));
    }
    final cred = p.getString(_credKey(inst.id)) ?? '';
    await CloudDrives.importCredential(kind, cred);
    await CloudDrives.setLastLoginMs(kind, inst.lastLoginMs);
    await p.setString(_activeKey(kind), inst.id);
    await update(inst.copyWith(
        lastOpenedMs: DateTime.now().millisecondsSinceEpoch));
  }

  /// 退出实例会话：凭据写回实例槽位，恢复内置卡账号，
  /// 并把刚取到的容量快照存进实例（卡片显示用）。
  /// 返回该实例是否已登录（凭据非空）。
  static Future<bool> deactivate(LibraryInstance inst) async {
    if (inst.isExtra) {
      await update(inst.copyWith(
          lastOpenedMs: DateTime.now().millisecondsSinceEpoch));
      return hasCredential(inst);
    }
    if (inst.isGuangya) {
      await Guangya.load();
      final p = await SharedPreferences.getInstance();
      final cred = Guangya.exportCredential();
      final wasLoggedIn = Guangya.loggedIn;
      await p.setString(_credKey(inst.id), cred);
      final loginMs = Guangya.lastLoginMs;
      await update(inst.copyWith(
          lastOpenedMs: DateTime.now().millisecondsSinceEpoch,
          lastLoginMs: loginMs));
      await Guangya.importCredential(
          p.getString('guangya_default_cred') ?? '');
      await Guangya.setLastLoginMs(
          p.getInt('guangya_default_last_login') ?? 0);
      await p.remove('guangya_active_inst');
      return wasLoggedIn;
    }
    final kind = inst.kind;
    if (kind == null) return false;
    await CloudDrives.load();
    final p = await SharedPreferences.getInstance();
    final cred = CloudDrives.exportCredential(kind);
    await p.setString(_credKey(inst.id), cred);
    var updated = inst.copyWith(
        lastOpenedMs: DateTime.now().millisecondsSinceEpoch,
        lastLoginMs: CloudDrives.lastLoginMs(kind));
    if (cred.isNotEmpty) {
      final q = await CloudDrives.quota(kind);
      if (q != null && q.total > 0) {
        updated = updated.copyWith(quotaUsed: q.used, quotaTotal: q.total);
      }
    }
    await update(updated);
    final def = p.getString(_defaultCredKey(kind)) ?? '';
    await CloudDrives.importCredential(kind, def);
    await CloudDrives.setLastLoginMs(
        kind, p.getInt('cloud_${kind.id}_default_last_login') ?? 0);
    await p.remove(_activeKey(kind));
    return cred.isNotEmpty;
  }

  /// 容量格式化：5.01P / 5.05P、49.03T / 138.85T（照参考图）。
  static String formatQuota(int used, int total) {
    String fmt(int bytes) {
      const units = ['B', 'K', 'M', 'G', 'T', 'P'];
      var v = bytes.toDouble();
      var i = 0;
      while (v >= 1024 && i < units.length - 1) {
        v /= 1024;
        i++;
      }
      final s = i == 0 ? '${v.toInt()}' : v.toStringAsFixed(2);
      return '$s${units[i]}';
    }

    return '${fmt(used)} / ${fmt(total)}';
  }

  /// 最近登录时间文案：今天/昨天/M月d日登录，跨年带年份。
  /// ms<=0（存量无记录）返回空，卡片不显示、不编造。
  static String formatLoginTime(int ms) {
    if (ms <= 0) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    final diff = today.difference(day).inDays;
    if (diff <= 0) return '今天登录';
    if (diff == 1) return '昨天登录';
    if (t.year == now.year) return '${t.month}月${t.day}日登录';
    return '${t.year}年${t.month}月${t.day}日登录';
  }
}
