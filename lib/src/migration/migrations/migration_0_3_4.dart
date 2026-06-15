import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../migration.dart';

/// 0.3.4 版本迁移示例
///
/// 演示如何编写一个迁移：清理旧版临时下载目录。
/// 后续版本迁移参照此模板创建即可。
class Migration034 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.3.4';

  @override
  String get description => '清理旧版临时下载目录';

  @override
  Future<void> migrate(String appSupportPath) async {
    // 示例：删除旧版遗留的 tmp_downloads 目录
    final oldTmpDir = Directory(path.join(appSupportPath, 'tmp_downloads'));
    if (await oldTmpDir.exists()) {
      await oldTmpDir.delete(recursive: true);
      _logger.info('已删除旧版临时下载目录: ${oldTmpDir.path}');
    }
  }
}
