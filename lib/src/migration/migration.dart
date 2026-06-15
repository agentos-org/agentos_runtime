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

  /// 执行迁移
  ///
  /// [appSupportPath] 为 ApplicationSupportDirectory 路径，
  /// 迁移逻辑应基于此路径操作文件和数据。
  Future<void> migrate(String appSupportPath);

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
