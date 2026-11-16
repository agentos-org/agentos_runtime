import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import '../logging/app_logger.dart';

/// Migration phase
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

/// Migration state (persisted to disk for crash recovery)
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

/// Pre-check result
class PreMigrationCheckResult {
  final bool success;
  final String? errorKey;
  final Map<String, String> errorParams;

  PreMigrationCheckResult.ok() : success = true, errorKey = null, errorParams = {};
  PreMigrationCheckResult.fail(this.errorKey, [this.errorParams = const {}]) : success = false;
}

/// Reason for a migration failure (for the UI to show the specific reason; the raw error is only for log troubleshooting)
class MigrationFailure {
  /// i18n key; the caller substitutes placeholders with [errorParams]
  final String errorKey;
  final Map<String, String> errorParams;

  /// Raw error message (not shown directly to users)
  final String? detail;

  const MigrationFailure(
    this.errorKey, {
    this.errorParams = const {},
    this.detail,
  });

  @override
  String toString() => 'MigrationFailure($errorKey, $errorParams, $detail)';
}

/// Migration progress callback data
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

/// Model cache directory migration service
///
/// Responsible for migrating model files between the source and target directories,
/// with progress tracking, crash recovery and rollback.
class MigrationService {
  static final Logger _logger = AppLogger.getLogger('MigrationService');

  MigrationService._();
  static final MigrationService instance = MigrationService._();

  bool _isMigrating = false;
  bool get isMigrating => _isMigrating;

  bool _cancelRequested = false;

  /// Reason for the most recent [migrate] failure (null when it succeeded, was cancelled or has not been migrated yet)
  MigrationFailure? _lastFailure;
  MigrationFailure? get lastFailure => _lastFailure;

  /// Margin to reserve on the target disk, to avoid filling the disk exactly
  static const int _spaceReserveBytes = 256 * 1024 * 1024;

  /// Block size of each read/write during copying (the upper bound of memory usage, and also the granularity of progress callbacks)
  static const int _copyChunkBytes = 4 * 1024 * 1024;

  /// Query the free space (bytes) of the disk containing the directory; returns null when it cannot be obtained.
  ///
  /// Only replaced in tests; production uses [queryAvailableDiskSpace].
  Future<int?> Function(String dirPath) diskSpaceProvider = queryAvailableDiskSpace;

  /// Migration state file path override, for tests only, to avoid polluting the real ~/.agentos.
  String? statePathOverride;

  final StreamController<MigrationProgress> _progressController =
      StreamController<MigrationProgress>.broadcast();
  Stream<MigrationProgress> get progressStream => _progressController.stream;

  /// Get the migration state file path (stored under ~/.agentos/, not changing with the model directory)
  Future<String> _getMigrationStatePath() async {
    final override = statePathOverride;
    if (override != null) return override;
    final homeDir = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return path.join(homeDir, '.agentos', 'migration_state.json');
  }

  /// Pre-check
  Future<PreMigrationCheckResult> preCheck({
    required String sourceDir,
    required String targetDir,
    required bool hasActiveDownloads,
    required bool hasRunningModels,
  }) async {
    // 1. path validity
    if (targetDir.trim().isEmpty) {
      return PreMigrationCheckResult.fail('migrationTargetEmpty');
    }

    // 2. source and target must differ
    final resolvedSource = await _resolvePath(sourceDir);
    final resolvedTarget = await _resolvePath(targetDir);
    if (resolvedSource == resolvedTarget) {
      return PreMigrationCheckResult.fail('migrationSameDir');
    }

    // 3. the target must not be a subdirectory of the source
    if (resolvedTarget.startsWith(resolvedSource + Platform.pathSeparator)) {
      return PreMigrationCheckResult.fail('migrationTargetIsSubDir');
    }

    // 4. no active downloads
    if (hasActiveDownloads) {
      return PreMigrationCheckResult.fail('migrationHasActiveDownloads');
    }

    // 5. no running models
    if (hasRunningModels) {
      return PreMigrationCheckResult.fail('migrationHasRunningModels');
    }

    // 6. the target directory is writable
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

    // 7. disk space check
    //
    // Migrating large models means copying tens of GB; if the target disk lacks space and it is not intercepted up front, it would copy for a long time in vain
    // and then fail midway with ENOSPC and roll everything back. Here "total source file size - size of same-named files in the target directory that will be overwritten
    // + margin" is compared with the free space of the target disk; when the free space cannot be queried it is skipped,
    // degrading to catching ENOSPC during the copy.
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

  /// Query the free space (bytes) of the disk containing the directory; returns null when it cannot be obtained.
  ///
  /// dart:io has no direct API: macOS / Linux parse `df -Pk`, and Windows reads the free space of the drive letter through PowerShell
  /// (paths without a drive letter, such as UNC, are not supported yet and return null).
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

  /// Parse the Available column of the `df -Pk` / `df -k` output (returns bytes).
  ///
  /// Both the file system name and the mount point may contain spaces (such as `/Volumes/My Disk`), so it cannot be split on spaces,
  /// and instead the fixed structure "three numbers + a percentage" is matched.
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

  /// Decide whether this is a "disk full" type of error (ENOSPC=28 on macOS/Linux,
  /// ERROR_HANDLE_DISK_FULL=39 / ERROR_DISK_FULL=112 on Windows).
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

  /// Total size of existing files in the target directory with the same name as the files to migrate (they will be overwritten, so the space can be reused)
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

  /// Perform the migration
  Future<bool> migrate({
    required String sourceDir,
    required String targetDir,
  }) async {
    if (_isMigrating) return false;
    _isMigrating = true;
    _cancelRequested = false;
    _lastFailure = null;

    try {
      // Phase 1: prepare
      _emitProgress(MigrationPhase.preparing);
      final files = await _listModelFiles(sourceDir);
      if (files.isEmpty) {
        // The source directory has no files, succeed directly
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

      // Make sure the target directory exists
      final targetDirObj = Directory(targetDir);
      if (!await targetDirObj.exists()) {
        await targetDirObj.create(recursive: true);
      }

      // Phase 2: copy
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
          // _copyFileWithProgress already deletes the current incomplete file
          // Roll back the files that had been completely copied to the target before
          await _rollback(targetDir, completedFiles);
          if (isNoSpaceError(e)) {
            // After the rollback, query the free space once more and write it to the log, to help troubleshoot "pre-check passed but the disk filled up"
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

      // Phase 3: verify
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

      // Phase 4: switch (the caller updates the settings after this returns)
      _emitProgress(MigrationPhase.switching, progress: 0.95);
      await _saveMigrationState(MigrationState(
        sourceDir: sourceDir,
        targetDir: targetDir,
        phase: MigrationPhase.switching,
        completedFiles: completedFiles,
        totalFiles: fileNames,
      ));

      // Phase 5: clean up the source files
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

      // Done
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

  /// Cancel the migration in progress
  void cancelMigration() {
    _cancelRequested = true;
  }

  /// Check and recover an unfinished migration
  ///
  /// Returns [sourceDir, targetDir] if an unfinished migration needs handling, otherwise null.
  /// The caller decides whether to roll back or continue based on the returned phase.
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

  /// Perform recovery according to the crash recovery state
  Future<void> recoverFromCrash(MigrationState state) async {
    _logger.info('检测到未完成的迁移 (phase: ${state.phase})，执行恢复...');

    switch (state.phase) {
      case MigrationPhase.copying:
      case MigrationPhase.failed:
        // Crashed in the copy phase -> roll back the completed files and clean up any incomplete file that may exist
        _logger.info('回滚：删除目标目录已复制的文件');
        await _rollback(state.targetDir, state.completedFiles);
        await _cleanupIncompleteFiles(state.targetDir, state.totalFiles, state.completedFiles);
        await _removeMigrationState();
        break;

      case MigrationPhase.verifying:
        // Crashed in the verify phase -> verify again; continue if it passes, otherwise roll back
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
        // Verified but the switch was not completed -> the switch can now be completed safely, handled by the caller
        // Keep the state file so the caller can decide
        break;

      case MigrationPhase.cleaning:
        // The switch succeeded but the cleanup was not completed -> continue the cleanup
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

  // ===== Internal methods =====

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

  /// List all model and metadata files in the directory
  ///
  /// Excludes macOS Apple Double resource fork files (._ prefix) and .DS_Store.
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

  /// Copy a file in chunks (supports large files and progress callbacks)
  ///
  /// Uses [RandomAccessFile] to go block by block "read -> wait until written", rather than the IOSink of `openWrite()`:
  /// - IOSink.add does not wait for the write to complete; when the source disk (built-in SSD) reads faster than the target disk (external drive) writes,
  ///   data piles up in memory without bound (model files are often 20GB+), and the progress only means "read" rather than "written";
  /// - write errors of an IOSink (disk full, external drive unplugged, etc.) become uncaught zone errors when there is no pending flush/close,
  ///   after which flush() may never return, so the migration hangs instead of reporting an error.
  ///
  /// On a write exception or cancellation the incomplete target file is deleted automatically; write errors are thrown directly from here.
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
      // Flush to disk: a file system with delayed allocation may only report a full disk at this step
      await output.flush();
      completed = true;
    } finally {
      await _closeQuietly(input);
      await _closeQuietly(output);
      // Cancelled or failed: do not leave an incomplete target file behind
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

  /// Clean up incomplete files in the target directory that are not in completedFiles but belong to totalFiles
  ///
  /// The file being written at the time of a crash is only recorded in totalFiles, not in completedFiles.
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

  /// Roll back: delete the files already copied in the target directory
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
