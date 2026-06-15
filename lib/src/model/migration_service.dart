import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import '../logging/app_logger.dart';

/// 迁移阶段
enum MigrationPhase {
  idle,
  preparing,
  copying,
  verifying,
  switching,
  cleaning,
  completed,
  failed,
}

/// 迁移状态（持久化到磁盘用于崩溃恢复）
class MigrationState {
  final String sourceDir;
  final String targetDir;
  final MigrationPhase phase;
  final List<String> completedFiles;
  final List<String> totalFiles;
  final String startedAt;
  final String? error;

  MigrationState({
    required this.sourceDir,
    required this.targetDir,
    required this.phase,
    this.completedFiles = const [],
    this.totalFiles = const [],
    String? startedAt,
    this.error,
  }) : startedAt = startedAt ?? DateTime.now().toIso8601String();

  Map<String, dynamic> toJson() => {
    'sourceDir': sourceDir,
    'targetDir': targetDir,
    'phase': phase.name,
    'completedFiles': completedFiles,
    'totalFiles': totalFiles,
    'startedAt': startedAt,
    'error': error,
  };

  factory MigrationState.fromJson(Map<String, dynamic> json) {
    return MigrationState(
      sourceDir: json['sourceDir'] as String,
      targetDir: json['targetDir'] as String,
      phase: MigrationPhase.values.firstWhere(
        (p) => p.name == json['phase'],
        orElse: () => MigrationPhase.failed,
      ),
      completedFiles: List<String>.from(json['completedFiles'] ?? []),
      totalFiles: List<String>.from(json['totalFiles'] ?? []),
      startedAt: json['startedAt'] as String?,
      error: json['error'] as String?,
    );
  }
}

/// 前置检查结果
class PreMigrationCheckResult {
  final bool success;
  final String? errorKey;
  final Map<String, String> errorParams;

  PreMigrationCheckResult.ok() : success = true, errorKey = null, errorParams = {};
  PreMigrationCheckResult.fail(this.errorKey, [this.errorParams = const {}]) : success = false;
}

/// 迁移进度回调数据
class MigrationProgress {
  final MigrationPhase phase;
  final double progress;
  final String currentFile;
  final int copiedFiles;
  final int totalFiles;
  final int copiedBytes;
  final int totalBytes;

  MigrationProgress({
    required this.phase,
    this.progress = 0.0,
    this.currentFile = '',
    this.copiedFiles = 0,
    this.totalFiles = 0,
    this.copiedBytes = 0,
    this.totalBytes = 0,
  });
}

/// 模型缓存目录迁移服务
///
/// 负责在源目录和目标目录之间迁移模型文件，
/// 支持进度跟踪、崩溃恢复和回滚。
class MigrationService {
  static final Logger _logger = AppLogger.getLogger('MigrationService');

  MigrationService._();
  static final MigrationService instance = MigrationService._();

  bool _isMigrating = false;
  bool get isMigrating => _isMigrating;

  bool _cancelRequested = false;

  final StreamController<MigrationProgress> _progressController =
      StreamController<MigrationProgress>.broadcast();
  Stream<MigrationProgress> get progressStream => _progressController.stream;

  /// 获取迁移状态文件路径（存储在 ~/.agentos/ 下，不随模型目录变化）
  static Future<String> _getMigrationStatePath() async {
    final homeDir = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return path.join(homeDir, '.agentos', 'migration_state.json');
  }

  /// 前置检查
  Future<PreMigrationCheckResult> preCheck({
    required String sourceDir,
    required String targetDir,
    required bool hasActiveDownloads,
    required bool hasRunningModels,
  }) async {
    // 1. 路径合法性
    if (targetDir.trim().isEmpty) {
      return PreMigrationCheckResult.fail('migrationTargetEmpty');
    }

    // 2. 源和目标不能相同
    final resolvedSource = await _resolvePath(sourceDir);
    final resolvedTarget = await _resolvePath(targetDir);
    if (resolvedSource == resolvedTarget) {
      return PreMigrationCheckResult.fail('migrationSameDir');
    }

    // 3. 目标不能是源的子目录
    if (resolvedTarget.startsWith(resolvedSource + Platform.pathSeparator)) {
      return PreMigrationCheckResult.fail('migrationTargetIsSubDir');
    }

    // 4. 无活跃下载
    if (hasActiveDownloads) {
      return PreMigrationCheckResult.fail('migrationHasActiveDownloads');
    }

    // 5. 无运行中模型
    if (hasRunningModels) {
      return PreMigrationCheckResult.fail('migrationHasRunningModels');
    }

    // 6. 目标目录可写性
    try {
      final dir = Directory(targetDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final testFile = File(path.join(targetDir, '.write_test'));
      await testFile.writeAsString('test');
      await testFile.delete();
    } catch (e) {
      return PreMigrationCheckResult.fail('migrationTargetNotWritable');
    }

    // 7. 磁盘空间检查
    final sourceSize = await _calculateDirectorySize(sourceDir);
    if (sourceSize > 0) {
      try {
        final stat = await FileStat.stat(targetDir);
        // dart:io 不直接暴露磁盘可用空间，但我们可以在复制时逐步检测
        // 这里只做基本检查：目标目录是否可写
        _logger.fine('源目录大小: ${_formatBytes(sourceSize)}, 目标目录状态: ${stat.type}');
      } catch (_) {}
    }

    return PreMigrationCheckResult.ok();
  }

  /// 执行迁移
  Future<bool> migrate({
    required String sourceDir,
    required String targetDir,
  }) async {
    if (_isMigrating) return false;
    _isMigrating = true;
    _cancelRequested = false;

    try {
      // Phase 1: 准备
      _emitProgress(MigrationPhase.preparing);
      final files = await _listModelFiles(sourceDir);
      if (files.isEmpty) {
        // 源目录无文件，直接成功
        _emitProgress(MigrationPhase.completed, progress: 1.0);
        return true;
      }

      final totalBytes = await _calculateTotalSize(files);
      final fileNames = files.map((f) => path.basename(f.path)).toList();

      await _saveMigrationState(MigrationState(
        sourceDir: sourceDir,
        targetDir: targetDir,
        phase: MigrationPhase.copying,
        totalFiles: fileNames,
      ));

      // 确保目标目录存在
      final targetDirObj = Directory(targetDir);
      if (!await targetDirObj.exists()) {
        await targetDirObj.create(recursive: true);
      }

      // Phase 2: 复制
      int copiedBytes = 0;
      final completedFiles = <String>[];

      for (int i = 0; i < files.length; i++) {
        if (_cancelRequested) {
          await _rollback(targetDir, completedFiles);
          await _removeMigrationState();
          return false;
        }

        final file = files[i];
        final fileName = path.basename(file.path);
        final targetPath = path.join(targetDir, fileName);

        _emitProgress(
          MigrationPhase.copying,
          progress: totalBytes > 0 ? copiedBytes / totalBytes : 0,
          currentFile: fileName,
          copiedFiles: i,
          totalFiles: files.length,
          copiedBytes: copiedBytes,
          totalBytes: totalBytes,
        );

        try {
          final fileSize = await file.length();
          await _copyFileWithProgress(
            file,
            File(targetPath),
            onProgress: (bytesCopied) {
              _emitProgress(
                MigrationPhase.copying,
                progress: totalBytes > 0 ? (copiedBytes + bytesCopied) / totalBytes : 0,
                currentFile: fileName,
                copiedFiles: i,
                totalFiles: files.length,
                copiedBytes: copiedBytes + bytesCopied,
                totalBytes: totalBytes,
              );
            },
          );
          copiedBytes += fileSize;
          completedFiles.add(fileName);

          await _saveMigrationState(MigrationState(
            sourceDir: sourceDir,
            targetDir: targetDir,
            phase: MigrationPhase.copying,
            completedFiles: completedFiles,
            totalFiles: fileNames,
          ));
        } catch (e) {
          _logger.severe('复制文件失败: $fileName', e);
          // _copyFileWithProgress 已负责删除当前不完整文件
          // 回滚此前已完整复制到目标的文件
          await _rollback(targetDir, completedFiles);
          await _saveMigrationState(MigrationState(
            sourceDir: sourceDir,
            targetDir: targetDir,
            phase: MigrationPhase.failed,
            completedFiles: completedFiles,
            totalFiles: fileNames,
            error: e.toString(),
          ));
          return false;
        }
      }

      // Phase 3: 验证
      _emitProgress(MigrationPhase.verifying, progress: 0.9);
      await _saveMigrationState(MigrationState(
        sourceDir: sourceDir,
        targetDir: targetDir,
        phase: MigrationPhase.verifying,
        completedFiles: completedFiles,
        totalFiles: fileNames,
      ));

      for (final fileName in completedFiles) {
        final srcFile = File(path.join(sourceDir, fileName));
        final dstFile = File(path.join(targetDir, fileName));
        if (!await dstFile.exists()) {
          _logger.severe('验证失败: 目标文件不存在 $fileName');
          await _rollback(targetDir, completedFiles);
          return false;
        }
        final srcSize = await srcFile.length();
        final dstSize = await dstFile.length();
        if (srcSize != dstSize) {
          _logger.severe('验证失败: 文件大小不一致 $fileName (源: $srcSize, 目标: $dstSize)');
          await _rollback(targetDir, completedFiles);
          return false;
        }
      }

      // Phase 4: 切换（由调用方在此返回后执行设置更新）
      _emitProgress(MigrationPhase.switching, progress: 0.95);
      await _saveMigrationState(MigrationState(
        sourceDir: sourceDir,
        targetDir: targetDir,
        phase: MigrationPhase.switching,
        completedFiles: completedFiles,
        totalFiles: fileNames,
      ));

      // Phase 5: 清理源文件
      _emitProgress(MigrationPhase.cleaning, progress: 0.97);
      await _saveMigrationState(MigrationState(
        sourceDir: sourceDir,
        targetDir: targetDir,
        phase: MigrationPhase.cleaning,
        completedFiles: completedFiles,
        totalFiles: fileNames,
      ));

      for (final fileName in completedFiles) {
        try {
          final srcFile = File(path.join(sourceDir, fileName));
          if (await srcFile.exists()) {
            await srcFile.delete();
          }
        } catch (e) {
          _logger.warning('清理源文件失败（不影响使用）: $fileName', e);
        }
      }

      // 完成
      _emitProgress(MigrationPhase.completed, progress: 1.0);
      await _removeMigrationState();
      return true;
    } catch (e) {
      _logger.severe('迁移过程异常', e);
      return false;
    } finally {
      _isMigrating = false;
    }
  }

  /// 取消正在进行的迁移
  void cancelMigration() {
    _cancelRequested = true;
  }

  /// 检查并恢复未完成的迁移
  ///
  /// 返回 [sourceDir, targetDir] 如果有未完成的迁移需要处理，否则返回 null。
  /// 调用方根据返回的 phase 决定是回滚还是继续。
  Future<MigrationState?> checkPendingMigration() async {
    try {
      final statePath = await _getMigrationStatePath();
      final stateFile = File(statePath);
      if (!await stateFile.exists()) return null;

      final content = await stateFile.readAsString();
      if (content.isEmpty) return null;

      final state = MigrationState.fromJson(
        jsonDecode(content) as Map<String, dynamic>,
      );

      if (state.phase == MigrationPhase.completed) {
        await _removeMigrationState();
        return null;
      }

      return state;
    } catch (e) {
      _logger.warning('读取迁移状态失败', e);
      return null;
    }
  }

  /// 根据崩溃恢复状态执行恢复
  Future<void> recoverFromCrash(MigrationState state) async {
    _logger.info('检测到未完成的迁移 (phase: ${state.phase})，执行恢复...');

    switch (state.phase) {
      case MigrationPhase.copying:
      case MigrationPhase.failed:
        // 复制阶段崩溃 → 回滚已完成的文件，并清理可能存在的不完整文件
        _logger.info('回滚：删除目标目录已复制的文件');
        await _rollback(state.targetDir, state.completedFiles);
        await _cleanupIncompleteFiles(state.targetDir, state.totalFiles, state.completedFiles);
        await _removeMigrationState();
        break;

      case MigrationPhase.verifying:
        // 验证阶段崩溃 → 重新验证，通过则继续，否则回滚
        _logger.info('重新验证已复制的文件');
        bool allValid = true;
        for (final fileName in state.completedFiles) {
          final srcFile = File(path.join(state.sourceDir, fileName));
          final dstFile = File(path.join(state.targetDir, fileName));
          if (!await dstFile.exists() || !await srcFile.exists()) {
            allValid = false;
            break;
          }
          if (await srcFile.length() != await dstFile.length()) {
            allValid = false;
            break;
          }
        }
        if (!allValid) {
          await _rollback(state.targetDir, state.completedFiles);
        }
        await _removeMigrationState();
        break;

      case MigrationPhase.switching:
        // 已验证通过但未完成切换 → 切换已可安全完成，由调用方处理
        // 保留状态文件让调用方判断
        break;

      case MigrationPhase.cleaning:
        // 已切换成功但清理未完成 → 继续清理
        _logger.info('继续清理源目录文件');
        for (final fileName in state.completedFiles) {
          try {
            final srcFile = File(path.join(state.sourceDir, fileName));
            if (await srcFile.exists()) {
              await srcFile.delete();
            }
          } catch (e) {
            _logger.warning('清理失败: $fileName', e);
          }
        }
        await _removeMigrationState();
        break;

      default:
        await _removeMigrationState();
        break;
    }
  }

  // ===== 内部方法 =====

  void _emitProgress(
    MigrationPhase phase, {
    double progress = 0.0,
    String currentFile = '',
    int copiedFiles = 0,
    int totalFiles = 0,
    int copiedBytes = 0,
    int totalBytes = 0,
  }) {
    _progressController.add(MigrationProgress(
      phase: phase,
      progress: progress,
      currentFile: currentFile,
      copiedFiles: copiedFiles,
      totalFiles: totalFiles,
      copiedBytes: copiedBytes,
      totalBytes: totalBytes,
    ));
  }

  /// 列出目录中的所有模型和元数据文件
  ///
  /// 排除 macOS Apple Double 资源分支文件（._ 前缀）和 .DS_Store。
  Future<List<File>> _listModelFiles(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return [];

    final files = <File>[];
    await for (final entity in dir.list()) {
      if (entity is File) {
        final name = path.basename(entity.path);
        if (name.startsWith('._') || name == '.DS_Store') continue;
        files.add(entity);
      }
    }
    return files;
  }

  /// 流式复制文件（支持大文件、进度回调）
  ///
  /// 写入异常或取消时自动删除不完整的目标文件。
  Future<void> _copyFileWithProgress(
    File source,
    File target, {
    void Function(int bytesCopied)? onProgress,
  }) async {
    final input = source.openRead();
    final output = target.openWrite();
    int copied = 0;

    try {
      await for (final chunk in input) {
        if (_cancelRequested) {
          await output.close();
          await _deleteIfExists(target);
          return;
        }
        output.add(chunk);
        copied += chunk.length;
        onProgress?.call(copied);
      }
      await output.flush();
      await output.close();
    } catch (e) {
      try { await output.close(); } catch (_) {}
      await _deleteIfExists(target);
      rethrow;
    }
  }

  Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (e) {
      _logger.warning('删除不完整文件失败: ${file.path}', e);
    }
  }

  /// 清理目标目录中不在 completedFiles 但属于 totalFiles 的不完整文件
  ///
  /// 崩溃时正在写入的文件只记录在 totalFiles 中，不在 completedFiles 中。
  Future<void> _cleanupIncompleteFiles(
    String targetDir,
    List<String> totalFiles,
    List<String> completedFiles,
  ) async {
    final completedSet = completedFiles.toSet();
    for (final fileName in totalFiles) {
      if (completedSet.contains(fileName)) continue;
      try {
        final file = File(path.join(targetDir, fileName));
        if (await file.exists()) {
          _logger.info('清理不完整文件: $fileName');
          await file.delete();
        }
      } catch (e) {
        _logger.warning('清理不完整文件失败: $fileName', e);
      }
    }
  }

  /// 回滚：删除目标目录中已复制的文件
  Future<void> _rollback(String targetDir, List<String> completedFiles) async {
    for (final fileName in completedFiles) {
      try {
        final file = File(path.join(targetDir, fileName));
        if (await file.exists()) {
          await file.delete();
        }
      } catch (e) {
        _logger.warning('回滚删除文件失败: $fileName', e);
      }
    }
  }

  Future<void> _saveMigrationState(MigrationState state) async {
    try {
      final statePath = await _getMigrationStatePath();
      final file = File(statePath);
      final dir = file.parent;
      if (!await dir.exists()) await dir.create(recursive: true);
      await file.writeAsString(jsonEncode(state.toJson()));
    } catch (e) {
      _logger.warning('保存迁移状态失败', e);
    }
  }

  Future<void> _removeMigrationState() async {
    try {
      final statePath = await _getMigrationStatePath();
      final file = File(statePath);
      if (await file.exists()) await file.delete();
    } catch (e) {
      _logger.warning('删除迁移状态文件失败', e);
    }
  }

  Future<int> _calculateDirectorySize(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return 0;
    int total = 0;
    await for (final entity in dir.list()) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<int> _calculateTotalSize(List<File> files) async {
    int total = 0;
    for (final file in files) {
      total += await file.length();
    }
    return total;
  }

  Future<String> _resolvePath(String p) async {
    try {
      final dir = Directory(p);
      if (await dir.exists()) {
        return dir.resolveSymbolicLinksSync();
      }
    } catch (_) {}
    return path.canonicalize(p);
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
