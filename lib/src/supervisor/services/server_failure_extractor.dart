import '../../i18n/runtime_i18n.dart';

/// 从模型引擎子进程的 stderr 中提取有意义的失败原因
class ServerFailureExtractor {
  static const int maxStderrLines = 80;
  static const int maxReasonLength = 500;

  static final _errorPatterns = [
    RegExp(r'failed to allocate', caseSensitive: false),
    RegExp(r'cannot allocate memory', caseSensitive: false),
    RegExp(r'out of memory', caseSensitive: false),
    RegExp(r'\boom\b', caseSensitive: false),
    RegExp(r'failed to load', caseSensitive: false),
    RegExp(r'failed to initialize', caseSensitive: false),
    RegExp(r'failed to create', caseSensitive: false),
    RegExp(r'assertion failed', caseSensitive: false),
    RegExp(r'assert', caseSensitive: false),
    RegExp(r'segmentation fault', caseSensitive: false),
    RegExp(r'aborted', caseSensitive: false),
    RegExp(r'panic', caseSensitive: false),
    RegExp(r'fatal', caseSensitive: false),
    RegExp(r'error:', caseSensitive: false),
    RegExp(r'GGML_ASSERT', caseSensitive: false),
  ];

  static final _noisePatterns = [
    RegExp(r'^\s*$'),
    RegExp(r'loading model', caseSensitive: false),
    RegExp(r'llama_model_load', caseSensitive: false),
    RegExp(r'^\s*\.\s*$'),
    RegExp(r'llm_load_print_meta', caseSensitive: false),
    RegExp(r'print_info', caseSensitive: false),
    RegExp(r'^\s*\d+\.\.\.\s*$'),
  ];

  static final _memoryIssuePatterns = [
    RegExp(r'cannot allocate memory', caseSensitive: false),
    RegExp(r'failed to allocate buffer', caseSensitive: false),
    RegExp(r'out of memory', caseSensitive: false),
    RegExp(r'kv.?cache', caseSensitive: false),
    RegExp(r'not enough memory', caseSensitive: false),
    RegExp(r'memory allocation', caseSensitive: false),
    RegExp(r'Insufficient Memory', caseSensitive: false),
    RegExp(r'OutOfMemory', caseSensitive: false),
  ];

  /// 服务启动成功但运行时必然失败的致命错误模式
  static final _criticalGpuErrorPatterns = [
    RegExp(r'backend is in error state', caseSensitive: false),
    RegExp(r'kIOGPUCommandBufferCallbackErrorOutOfMemory', caseSensitive: false),
    RegExp(r'Insufficient Memory', caseSensitive: false),
    RegExp(r'ggml_metal_graph_compute.*error', caseSensitive: false),
  ];

  /// 从 stderr 缓冲行中提取核心错误原因
  static String? extract(List<String> stderrLines) {
    if (stderrLines.isEmpty) return null;

    final allLines = <String>[];
    for (final chunk in stderrLines) {
      allLines.addAll(chunk.split('\n'));
    }

    // 优先：按关键字匹配错误行
    final errorLines = <String>[];
    for (final line in allLines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      for (final pattern in _errorPatterns) {
        if (pattern.hasMatch(trimmed)) {
          errorLines.add(trimmed);
          break;
        }
      }
    }

    String reason;
    if (errorLines.isNotEmpty) {
      // 取最后 5 行关键错误
      final relevant = errorLines.length > 5
          ? errorLines.sublist(errorLines.length - 5)
          : errorLines;
      reason = relevant.join('\n');
    } else {
      // 回退：取最后 8 行非空且非噪音 stderr
      final nonNoiseLines = allLines.where((line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return false;
        for (final noise in _noisePatterns) {
          if (noise.hasMatch(trimmed)) return false;
        }
        return true;
      }).toList();

      if (nonNoiseLines.isEmpty) return null;

      final tail = nonNoiseLines.length > 8
          ? nonNoiseLines.sublist(nonNoiseLines.length - 8)
          : nonNoiseLines;
      reason = tail.join('\n');
    }

    if (reason.length > maxReasonLength) {
      reason = reason.substring(reason.length - maxReasonLength);
    }

    return reason.isEmpty ? null : reason;
  }

  /// 判断错误原因是否与内存/上下文大小相关
  static bool looksLikeContextSizeIssue(String reason) {
    for (final pattern in _memoryIssuePatterns) {
      if (pattern.hasMatch(reason)) return true;
    }
    return false;
  }

  /// 为错误原因生成用户友好提示
  /// 如果是内存相关错误，直接返回用户友好提示替代原始 stderr 细节
  static String augmentWithUserHint(String reason) {
    if (looksLikeContextSizeIssue(reason)) {
      return 'contextSizeTooLargeHint'.tr;
    }
    return reason;
  }

  /// 检测 stderr 中是否包含致命 GPU 错误
  /// 
  /// llama-server 在 GPU OOM 时可能不会退出，health check 仍返回 200，
  /// 但 GPU backend 已损坏，推理必然失败。此方法用于在 health check 通过后
  /// 二次检查是否为"伪成功"。
  static bool hasCriticalGpuErrors(List<String> stderrLines) {
    for (final chunk in stderrLines) {
      for (final pattern in _criticalGpuErrorPatterns) {
        if (pattern.hasMatch(chunk)) return true;
      }
    }
    return false;
  }
}
