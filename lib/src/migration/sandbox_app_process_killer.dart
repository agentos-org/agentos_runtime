import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import '../logging/app_logger.dart';
import 'support_layout.dart';

/// 迁移前关闭仍占用沙盒目录的第三方应用进程
///
/// Windows 上若 `bundled_apps` / `installed_apps`（或 `app` / `iapp`）内应用仍在运行，
/// 目录 rename / 复制会因文件锁失败。按可执行文件路径前缀强制结束这些进程。
class SandboxAppProcessKiller {
  SandboxAppProcessKiller._();

  static final Logger _logger = AppLogger.migration;

  static const _sandboxDirNames = [
    SupportLayout.legacyBundledAppsDirName,
    SupportLayout.legacyInstalledAppsDirName,
    SupportLayout.appDirName,
    SupportLayout.iappDirName,
  ];

  /// 关闭 [dataRoots] 下沙盒应用目录中仍在运行的进程
  ///
  /// 返回尝试终止的进程数（不含当前 AgentOS 自身）。
  static Future<int> closeAppsUnderDataRoots(Iterable<String> dataRoots) async {
    final dirs = <String>{};
    for (final root in dataRoots) {
      final normalizedRoot = path.normalize(root);
      if (normalizedRoot.isEmpty) continue;
      for (final name in _sandboxDirNames) {
        dirs.add(path.join(normalizedRoot, name));
      }
    }
    return terminateUnderDirectories(dirs);
  }

  /// 关闭可执行路径落在整棵数据根下的进程（含 Hermes/Python 等子进程）
  ///
  /// Windows 整树 rename 出现 `errno=5 拒绝访问` 时，仅关 sandbox 子目录往往不够，
  /// 需要释放整棵 legacy 根上的句柄后再重试。
  static Future<int> closeProcessesUnderRoots(Iterable<String> roots) async {
    final dirs = <String>{};
    for (final root in roots) {
      final normalized = path.normalize(root);
      if (normalized.isEmpty) continue;
      if (await Directory(normalized).exists()) {
        dirs.add(normalized);
      }
    }
    return terminateUnderDirectories(dirs);
  }

  /// 终止可执行路径落在 [directories] 下的进程
  static Future<int> terminateUnderDirectories(Iterable<String> directories) async {
    final existing = <String>[];
    for (final dir in directories) {
      final normalized = path.normalize(dir);
      if (await Directory(normalized).exists()) {
        existing.add(normalized);
      }
    }
    if (existing.isEmpty) {
      _logger.info('Migration053: 无沙盒应用目录，跳过关闭进程');
      return 0;
    }

    _logger.info(
      'Migration053: 迁移前关闭沙盒应用进程: ${existing.join(', ')}',
    );

    final killed = Platform.isWindows
        ? await _terminateWindows(existing)
        : await _terminateUnix(existing);

    if (killed > 0) {
      // 给 OS 释放文件句柄的时间（Windows 上尤为重要）
      await Future.delayed(const Duration(milliseconds: 800));
    }
    _logger.info('Migration053: 已终止 $killed 个沙盒应用进程');
    return killed;
  }

  static Future<int> _terminateWindows(List<String> dirs) async {
    final prefixes = dirs
        .map((d) => path.normalize(d).replaceAll('/', '\\'))
        .toList(growable: false);
    final prefixesJson = jsonEncode(prefixes);
    final payloadB64 = base64Encode(utf8.encode(prefixesJson));
    final selfPid = pid;

    // 使用 CIM 按 ExecutablePath 前缀匹配，避免仅按镜像名误杀
    final script = '''
\$ErrorActionPreference = 'SilentlyContinue'
\$json = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('$payloadB64'))
\$prefixes = ConvertFrom-Json -InputObject \$json
\$self = $selfPid
\$killed = New-Object System.Collections.Generic.List[int]
Get-CimInstance Win32_Process | ForEach-Object {
  \$ep = \$_.ExecutablePath
  if (-not \$ep) { return }
  foreach (\$p in \$prefixes) {
    if (\$ep.StartsWith(\$p, [System.StringComparison]::OrdinalIgnoreCase)) {
      if (\$_.ProcessId -ne \$self) {
        & taskkill.exe /F /T /PID \$_.ProcessId 2>\$null | Out-Null
        \$killed.Add(\$_.ProcessId) | Out-Null
      }
      break
    }
  }
}
\$killed | Select-Object -Unique | ForEach-Object { Write-Output \$_ }
''';

    try {
      final result = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          script,
        ],
      );
      final lines = result.stdout
          .toString()
          .split(RegExp(r'\r?\n'))
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && int.tryParse(l) != null)
          .toList();
      if (result.exitCode != 0) {
        _logger.warning(
          'Migration053: Windows 关闭沙盒进程 powershell 退出码 '
          '${result.exitCode}: ${result.stderr}',
        );
      }
      for (final line in lines) {
        _logger.info('Migration053: 已终止沙盒进程 PID=$line');
      }
      if (lines.isEmpty) {
        return await _terminateWindowsByExeNameFallback(dirs);
      }
      return lines.length;
    } catch (e) {
      _logger.warning('Migration053: Windows 关闭沙盒进程失败: $e');
      return await _terminateWindowsByExeNameFallback(dirs);
    }
  }

  /// ExecutablePath 查询失败时的兜底：枚举目录内 .exe 并 taskkill /IM
  static Future<int> _terminateWindowsByExeNameFallback(
    List<String> dirs,
  ) async {
    final exeNames = <String>{};
    for (final dir in dirs) {
      try {
        await for (final entity in Directory(dir).list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          if (!entity.path.toLowerCase().endsWith('.exe')) continue;
          exeNames.add(path.basename(entity.path));
        }
      } catch (e) {
        _logger.fine('枚举 exe 失败 $dir: $e');
      }
    }

    var killed = 0;
    for (final name in exeNames) {
      try {
        final result = await Process.run('taskkill', ['/IM', name, '/F', '/T']);
        if (result.exitCode == 0) {
          killed++;
          _logger.info('Migration053: taskkill /IM $name');
        }
      } catch (_) {}
    }
    return killed;
  }

  static Future<int> _terminateUnix(List<String> dirs) async {
    var killed = 0;
    final selfPid = pid;

    for (final dir in dirs) {
      try {
        // -f 匹配完整命令行，可覆盖 .app/Contents/MacOS 下的可执行文件
        final pgrep = await Process.run('pgrep', ['-f', dir]);
        if (pgrep.exitCode != 0) continue;

        final pids = pgrep.stdout
            .toString()
            .split(RegExp(r'\s+'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .map(int.tryParse)
            .whereType<int>()
            .where((p) => p != selfPid)
            .toSet();

        for (final processId in pids) {
          final ok = await _killUnixPid(processId);
          if (ok) {
            killed++;
            _logger.info('Migration053: 已终止沙盒进程 PID=$processId ($dir)');
          }
        }
      } catch (e) {
        _logger.warning('Migration053: Unix 关闭沙盒进程失败 ($dir): $e');
      }
    }
    return killed;
  }

  static Future<bool> _killUnixPid(int processId) async {
    try {
      Process.killPid(processId, ProcessSignal.sigterm);
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 100));
        final check = await Process.run('kill', ['-0', '$processId']);
        if (check.exitCode != 0) return true;
      }
      Process.killPid(processId, ProcessSignal.sigkill);
      return true;
    } catch (_) {
      return false;
    }
  }
}
