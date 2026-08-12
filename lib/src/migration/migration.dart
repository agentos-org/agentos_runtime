/// 版本迁移基类
///
/// 每个版本迁移继承此类，实现 [migrate] 方法执行具体的数据迁移操作。
/// [version] 表示迁移完成后的目标版本号。
///
/// 示例:
/// ```dart
/// class Migration_0_3_7 extends Migration {
///   @override
///   String get version => '0.3.7';
///
///   @override
///   String get description => '清理旧版缓存目录';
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
  /// 迁移目标版本号（语义化版本，如 '0.3.7'）
  String get version;

  /// 迁移描述（仅写入日志，不需要国际化）
  String get description;

  /// 是否需要在 [migrate] 前完成 Hive 初始化
  ///
  /// 换根类迁移（如 0.5.3）应返回 `false`，以便在打开 Hive 之前搬迁 `hive_storage`。
  bool get requiresHive => true;

  /// 执行迁移
  ///
  /// [appSupportPath] 为规范数据根（desktop: `com.litevar.agentos`），
  /// 迁移逻辑应基于此路径操作文件和数据。
  Future<void> migrate(String appSupportPath);

  /// Hive 就绪后的补充迁移（默认空操作）
  ///
  /// 用于换根后重写 Box 内绝对路径等必须在 Hive 打开后执行的步骤。
  Future<void> migrateAfterHive(String appSupportPath) async {}

  @override
  int compareTo(Migration other) => compareVersions(version, other.version);

  /// 语义化版本比较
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
