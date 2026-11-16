import '../../i18n/runtime_i18n.dart';

/// Extract a meaningful failure reason from the stderr of the model engine child process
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

  /// Fatal error patterns where the service starts successfully but is bound to fail at runtime
  static final _criticalGpuErrorPatterns = [
    RegExp(r'backend is in error state', caseSensitive: false),
    RegExp(r'kIOGPUCommandBufferCallbackErrorOutOfMemory', caseSensitive: false),
    RegExp(r'Insufficient Memory', caseSensitive: false),
    RegExp(r'ggml_metal_graph_compute.*error', caseSensitive: false),
  ];

  /// Extract the core error reason from the stderr buffer lines
  static String? extract(List<String> stderrLines) {
    if (stderrLines.isEmpty) return null;

    final allLines = <String>[];
    for (final chunk in stderrLines) {
      allLines.addAll(chunk.split('\n'));
    }

    // Preferred: match error lines by keyword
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
      // Take the last 5 key error lines
      final relevant = errorLines.length > 5
          ? errorLines.sublist(errorLines.length - 5)
          : errorLines;
      reason = relevant.join('\n');
    } else {
      // Fallback: take the last 8 non-empty, non-noise stderr lines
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

  /// Decide whether the error reason is related to memory/context size
  static bool looksLikeContextSizeIssue(String reason) {
    for (final pattern in _memoryIssuePatterns) {
      if (pattern.hasMatch(reason)) return true;
    }
    return false;
  }

  /// Generate a user-friendly hint for the error reason
  /// If it is a memory-related error, return the user-friendly hint directly in place of the raw stderr details
  static String augmentWithUserHint(String reason) {
    if (looksLikeContextSizeIssue(reason)) {
      return 'contextSizeTooLargeHint'.tr;
    }
    return reason;
  }

  /// Detect whether stderr contains a fatal GPU error
  /// 
  /// llama-server may not exit on a GPU OOM, and the health check still returns 200,
  /// but the GPU backend is already broken and inference is bound to fail. This method is used to double check after the health check passes
  /// whether it is a "fake success".
  static bool hasCriticalGpuErrors(List<String> stderrLines) {
    for (final chunk in stderrLines) {
      for (final pattern in _criticalGpuErrorPatterns) {
        if (pattern.hasMatch(chunk)) return true;
      }
    }
    return false;
  }
}
