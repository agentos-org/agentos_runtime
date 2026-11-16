/// Version migration base class
///
/// Each version migration extends this class and implements the [migrate] method to perform the actual data migration.
/// [version] is the target version after the migration completes.
///
/// Example:
/// ```dart
/// class Migration_0_3_7 extends Migration {
///   @override
///   String get version => '0.3.7';
///
///   @override
///   String get description => 'Clean up the legacy cache directory';
///
///   @override
///   Future<void> migrate(String appSupportPath) async {
///     final oldDir = Directory(path.join(appSupportPath, 'old_cache'));
///     if (await oldDir.exists()) {
///       await oldDir.delete(recursive: true);
///     }
///   }
/// }
/// ```
abstract class Migration implements Comparable<Migration> {
  /// Target version of the migration (semantic version, such as '0.3.7')
  String get version;

  /// Migration description (only written to logs, no internationalization needed)
  String get description;

  /// Whether Hive must be initialized before [migrate]
  ///
  /// Root-switch migrations (such as 0.5.3) should return `false`, so `hive_storage` can be moved before Hive is opened.
  bool get requiresHive => true;

  /// Perform the migration
  ///
  /// [appSupportPath] is the canonical data root (desktop: `com.litevar.agentos`),
  /// and the migration logic should operate on files and data based on this path.
  Future<void> migrate(String appSupportPath);

  /// Supplementary migration after Hive is ready (no-op by default)
  ///
  /// Used for steps that must run after Hive is opened, such as rewriting absolute paths inside a Box after a root switch.
  Future<void> migrateAfterHive(String appSupportPath) async {}

  @override
  int compareTo(Migration other) => compareVersions(version, other.version);

  /// Semantic version comparison
  static int compareVersions(String a, String b) {
    final partsA = a.split('.').map(int.parse).toList();
    final partsB = b.split('.').map(int.parse).toList();
    final length = partsA.length > partsB.length ? partsA.length : partsB.length;

    for (var i = 0; i < length; i++) {
      final va = i < partsA.length ? partsA[i] : 0;
      final vb = i < partsB.length ? partsB[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }
    return 0;
  }
}
