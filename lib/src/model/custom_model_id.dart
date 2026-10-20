import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 为新建的自定义远端模型生成 id（12 位 hex）。
///
/// - 输入只包含 [task]、[name]、[baseUrl] 与时间戳，**不含 apiKey**，
///   避免把凭证参与到可被外部观察的 id 里；
/// - [taken] 是当前已被占用的所有对外模型 id（本地、平台、自定义、应用，
///   包括已禁用的），生成结果若已被占用会加盐重试，直到唯一；
/// - 连续 [maxAttempts] 次都冲突时抛出 [StateError]（实际几乎不可能发生，
///   只是避免死循环）。
///
/// [now] 仅用于测试时固定时间戳。
String generateCustomModelId({
  required String task,
  required String name,
  required String baseUrl,
  required Set<String> taken,
  DateTime? now,
  int maxAttempts = 16,
}) {
  final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final base = '$task:$name:$baseUrl:$ms';
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    final input = attempt == 0 ? base : '$base:$attempt';
    final id = sha256.convert(utf8.encode(input)).toString().substring(0, 12);
    if (!taken.contains(id)) return id;
  }
  throw StateError(
    'Failed to generate a unique custom model id after $maxAttempts attempts',
  );
}
