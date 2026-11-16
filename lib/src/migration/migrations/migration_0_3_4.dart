import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../../logging/app_logger.dart';
import '../migration.dart';

/// 0.3.4 version migration example
///
/// Demonstrates how to write a migration: clean up the legacy temporary download directory.
/// Later version migrations can be created by following this template.
class Migration034 extends Migration {
  static final Logger _logger = AppLogger.migration;

  @override
  String get version => '0.3.4';

  @override
  String get description => '清理旧版临时下载目录';

  @override
  Future<void> migrate(String appSupportPath) async {
    // Example: delete the legacy tmp_downloads directory
    final oldTmpDir = Directory(path.join(appSupportPath, 'tmp_downloads'));
    if (await oldTmpDir.exists()) {
      await oldTmpDir.delete(recursive: true);
      _logger.info('已删除旧版临时下载目录: ${oldTmpDir.path}');
    }
  }
}
