import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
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

/// 迁移失败原因（供 UI 展示具体原因，原始错误仅用于日志排查）
class MigrationFailure {
  /// i18n key，调用方用 [errorParams] 做占位符替换
  final String errorKey;
  final Map<String, String> errorParams;

  /// 原始错误信息（不直接展示给用户）
  final String? detail;

  const MigrationFailure(
    this.errorKey, {
    this.errorParams = const {},
    this.detail,
  });

  @override
  String toString() => 'MigrationFailure($errorKey, $errorParams, $detail)';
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

  /// 最近一次 [migrate] 失败的原因（成功、取消或尚未迁移时为 null）
  MigrationFailure? _lastFailure;
  MigrationFailure? get lastFailure => _lastFailure;

  /// 目标磁盘需要预留的余量，避免把磁盘刚好写满
  static const int _spaceReserveBytes = 256 * 1024 * 1024;

  /// 复制时每次读写的块大小（内存占用上限，同时也是进度回调的粒度）
  static const int _copyChunkBytes = 4 * 1024 * 1024;

  /// 查询目录所在磁盘的剩余空间（字节），返回 null 表示无法获取。
  ///
  /// 仅供测试替换，生产环境使用 [queryAvailableDiskSpace]。
  Future<int?> Function(String dirPath) diskSpaceProvider = queryAvailableDiskSpace;

  /// 迁移状态文件路径覆盖，仅供测试使用，避免污染真实的 ~/.agentos。
  String? statePathOverride;

  final StreamController<MigrationProgress> _progressController =
      StreamController<MigrationProgress>.broadcast();
  Stream<MigrationProgress> get progressStream => _progressController.stream;

  /// 获取迁移状态文件路径（存储在 ~/.agentos/ 下，不随模型目录变化）
  Future<String> _getMigrationStatePath() async {
    final override = statePathOverride;
    if (override != null) return override;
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
    //
    // 大模型迁移要复制几十 GB，若目标磁盘空间不足，不提前拦截的话会白白复制很久
    // 才在中途 ENOSPC 失败并整体回滚。这里按「源文件总大小 - 目标目录中将被覆盖的
    // 同名文件大小 + 余量」与目标磁盘剩余空间比较；查询不到剩余空间时跳过，
    // 退化为复制过程中对 ENOSPC 的捕获。
    final files = await _listModelFiles(sourceDir);
    final totalBytes = await _calculateTotalSize(files);
    if (totalBytes > 0) {
      final overwritten = await _sizeOfExistingTargetFiles(files, targetDir);
      final needed = totalBytes - overwritten + _spaceReserveBytes;
      final available = await diskSpaceProvider(targetDir);
      _logger.info(
        '迁移空间检查: 源目录 ${_formatBytes(totalBytes)}（${files.length} 个文件）, '
        '目标已有同名文件 ${_formatBytes(overwritten)}, '
        '需要 ${_formatBytes(needed)}, '
        '目标磁盘剩余 ${available == null ? '未知' : _formatBytes(available)}, '
        '目标: $targetDir',
      );
      if (available != null && available < needed) {
        return PreMigrationCheckResult.fail('migrationInsufficientSpace', {
          'needed': _formatBytes(needed),
          'available': _formatBytes(available),
        });
      }
    }

    return PreMigrationCheckResult.ok();
  }

  /// 查询目录所在磁盘的剩余空间（字节），无法获取时返回 null。
  ///
  /// dart:io 没有直接的 API：macOS / Linux 解析 `df -Pk`，Windows 通过 PowerShell
  /// 读取盘符剩余空间（UNC 等无盘符路径暂不支持，返回 null）。
  static Future<int?> queryAvailableDiskSpace(String dirPath) async {
    try {
      if (Platform.isWindows) {
        final match = RegExp(r'^([A-Za-z]):').firstMatch(path.absolute(dirPath));
        if (match == null) return null;
        final result = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          "(Get-PSDrive -Name '${match.group(1)}').Free",
        ]).timeout(const Duration(seconds: 10));
        if (result.exitCode != 0) return null;
        return int.tryParse(result.stdout.toString().trim());
      }

      final df = File('/bin/df').existsSync() ? '/bin/df' : 'df';
      final result = await Process.run(df, ['-Pk', dirPath])
          .timeout(const Duration(seconds: 10));
      if (result.exitCode != 0) return null;
      return parseDfAvailableBytes(result.stdout.toString());
    } catch (e) {
      _logger.fine('查询磁盘剩余空间失败: $dirPath ($e)');
      return null;
    }
  }

  /// 解析 `df -Pk` / `df -k` 输出中的 Available 列（返回字节数）。
  ///
  /// 文件系统名与挂载点都可能含空格（如 `/Volumes/My Disk`），所以不能按空格切分，
  /// 而是匹配「三个数字 + 百分比」这段固定结构。
  static int? parseDfAvailableBytes(String stdout) {
    final row = RegExp(r'^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%\s+(.+)$');
    for (final line in stdout.split('\n')) {
      final match = row.firstMatch(line.trimRight());
      if (match == null) continue;
      final availableKb = int.tryParse(match.group(4)!);
      if (availableKb == null) continue;
      return availableKb * 1024;
    }
    return null;
  }

  /// 判断是否为「磁盘空间已满」类错误（macOS/Linux 的 ENOSPC=28，
  /// Windows 的 ERROR_HANDLE_DISK_FULL=39 / ERROR_DISK_FULL=112）。
  static bool isNoSpaceError(Object error) {
    if (error is! FileSystemException) return false;
    final osError = error.osError;
    if (osError == null) return false;
    final code = osError.errorCode;
    if (Platform.isWindows ? (code == 39 || code == 112) : code == 28) {
      return true;
    }
    final message = osError.message.toLowerCase();
    return message.contains('no space left on device') ||
        message.contains('not enough space on the disk');
  }

  /// 目标目录中与待迁移文件同名的已有文件总大小（这些文件会被覆盖，空间可复用）
  Future<int> _sizeOfExistingTargetFiles(List<File> files, String targetDir) async {
    int total = 0;
    for (final file in files) {
      try {
        final existing = File(path.join(targetDir, path.basename(file.path)));
        if (await existing.exists()) total += await existing.length();
      } catch (_) {}
    }
    return total;
  }

  /// 执行迁移
  Future<bool> migrate({
    required String sourceDir,
    required String targetDir,
  }) async {
    if (_isMigrating) return false;
    _isMigrating = true;
    _cancelRequested = false;
    _lastFailure = null;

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
      _logger.info(
        '开始迁移: $sourceDir -> $targetDir, ${files.length} 个文件, ${_formatBytes(totalBytes)}',
      );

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
          if (isNoSpaceError(e)) {
            // 回滚后再查一次剩余空间写进日志，便于排查「预检通过却写满」的情况
            final available = await diskSpaceProvider(targetDir);
            _logger.severe(
              '目标磁盘空间已满，迁移已回滚: 已完整复制 ${completedFiles.length}/${files.length} 个文件, '
              '共需 ${_formatBytes(totalBytes)}, '
              '回滚后目标磁盘剩余 ${available == null ? '未知' : _formatBytes(available)}, '
              '目标: $targetDir',
            );
            _lastFailure = MigrationFailure(
              'migrationDiskFull',
              errorParams: {'needed': _formatBytes(totalBytes + _spaceReserveBytes)},
              detail: '$fileName: $e',
            );
          } else {
            _lastFailure = MigrationFailure(
              'migrationFailedDesc',
              detail: '$fileName: $e',
            );
          }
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
          _lastFailure = MigrationFailure(
            'migrationFailedDesc',
            detail: '验证失败: 目标文件不存在 $fileName',
          );
          return false;
        }
        final srcSize = await srcFile.length();
        final dstSize = await dstFile.length();
        if (srcSize != dstSize) {
          _logger.severe('验证失败: 文件大小不一致 $fileName (源: $srcSize, 目标: $dstSize)');
          await _rollback(targetDir, completedFiles);
          _lastFailure = MigrationFailure(
            'migrationFailedDesc',
            detail: '验证失败: 文件大小不一致 $fileName (源: $srcSize, 目标: $dstSize)',
          );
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
      _logger.info('迁移完成: ${completedFiles.length} 个文件, ${_formatBytes(totalBytes)}');
      return true;
    } catch (e) {
      _logger.severe('迁移过程异常', e);
      _lastFailure = MigrationFailure('migrationFailedDesc', detail: e.toString());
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

  /// 分块复制文件（支持大文件、进度回调）
  ///
  /// 使用 [RandomAccessFile] 逐块「读 → 等待写完」，而不是 `openWrite()` 的 IOSink：
  /// - IOSink.add 不会等待写入完成，源盘（内置 SSD）读得比目标盘（外置盘）写得快时，
  ///   数据会无界堆积在内存里（模型文件动辄 20GB+），进度也只是「已读取」而非「已写入」；
  /// - IOSink 的写入错误（磁盘写满、外置盘被拔出等）在没有 pending 的 flush/close 时会变成
  ///   未捕获的 zone 错误，之后的 flush() 可能永远不返回，迁移会卡死而不是报错。
  ///
  /// 写入异常或取消时自动删除不完整的目标文件；写入错误会直接从这里抛出。
  Future<void> _copyFileWithProgress(
    File source,
    File target, {
    void Function(int bytesCopied)? onProgress,
  }) async {
    RandomAccessFile? input;
    RandomAccessFile? output;
    var completed = false;

    try {
      input = await source.open();
      output = await target.open(mode: FileMode.write);

      final buffer = Uint8List(_copyChunkBytes);
      int copied = 0;
      while (true) {
        if (_cancelRequested) return;
        final read = await input.readInto(buffer);
        if (read == 0) break;
        await output.writeFrom(buffer, 0, read);
        copied += read;
        onProgress?.call(copied);
      }
      // 落盘：延迟分配的文件系统可能到这一步才报告磁盘写满
      await output.flush();
      completed = true;
    } finally {
      await _closeQuietly(input);
      await _closeQuietly(output);
      // 取消或失败：不留下不完整的目标文件
      if (!completed) await _deleteIfExists(target);
    }
  }

  Future<void> _closeQuietly(RandomAccessFile? file) async {
    if (file == null) return;
    try {
      await file.close();
    } catch (_) {}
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
