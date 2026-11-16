import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Generate an id (12 hex characters) for a newly created custom remote model.
///
/// - the input only contains [task], [name], [baseUrl] and a timestamp, and **does not include apiKey**,
///   so credentials never take part in an externally observable id;
/// - [taken] is the set of all external model ids already in use (local, platform, custom, app,
///   including disabled ones); if the generated result is already taken it is salted and retried until unique;
/// - [StateError] is thrown when [maxAttempts] consecutive attempts all conflict (practically never happens,
///   it only avoids an infinite loop).
///
/// [now] is only used to pin the timestamp in tests.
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
