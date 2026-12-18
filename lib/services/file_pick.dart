import 'dart:io';

import 'package:file_picker/file_picker.dart';

import 'store.dart';

/// 文件选择统一入口：记住上次选文件所在文件夹，下次默认从那里进入，
/// 不再每次落回 App 自己的文件夹。
///
/// 平台说明：
/// - Android / Windows / Linux：initialDirectory 生效，选完保存目录。
/// - iOS：系统文档选择器本身会记住上次位置，且 file_picker 返回的是
///   拷进 App 临时目录的副本路径，存下来反而会把下次选择带回 App
///   文件夹，所以 iOS 不保存、也不传 initialDirectory，交给系统记忆。
class FilePick {
  static Future<FilePickerResult?> pick({
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    bool withData = false,
    bool allowMultiple = false,
  }) async {
    String? initial;
    if (!Platform.isIOS) {
      final last = await Store.loadLastPickDir();
      if (last != null && last.isNotEmpty && Directory(last).existsSync()) {
        initial = last;
      }
    }
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: type,
        allowedExtensions: allowedExtensions,
        withData: withData,
        allowMultiple: allowMultiple,
        initialDirectory: initial,
      );
    } catch (_) {
      if (initial == null) rethrow;
      // 上次目录已失效/无权限：退回系统默认再开一次，不让导入卡死。
      result = await FilePicker.platform.pickFiles(
        type: type,
        allowedExtensions: allowedExtensions,
        withData: withData,
        allowMultiple: allowMultiple,
      );
    }
    final path = result?.files.firstOrNull?.path;
    if (!Platform.isIOS && path != null && path.isNotEmpty) {
      await Store.saveLastPickDir(File(path).parent.path);
    }
    return result;
  }

  /// 选择文件夹（AiniPlayer 式数据库文件夹）。
  /// iOS 返回系统文档选择器给的路径，外部文件夹权限重启后
  /// 可能失效，失效时打开会明确报错，重新选一次即可。
  static Future<String?> pickDirectory() async {
    String? initial;
    if (!Platform.isIOS) {
      final last = await Store.loadLastPickDir();
      if (last != null && last.isNotEmpty && Directory(last).existsSync()) {
        initial = last;
      }
    }
    try {
      return await FilePicker.platform
          .getDirectoryPath(initialDirectory: initial);
    } catch (_) {
      if (initial == null) rethrow;
      return FilePicker.platform.getDirectoryPath();
    }
  }
}
