import 'migration.dart';
import 'migrations/migration_0_3_4.dart';
import 'migrations/migration_0_3_7.dart';
import 'migrations/migration_0_4_0.dart';
import 'migrations/migration_0_5_3.dart';

/// 所有已注册的版本迁移
///
/// 新增迁移时：
/// 1. 在 `migrations/` 目录下创建迁移类（参照 Migration034）
/// 2. 在此处 import 并添加到列表末尾
///
/// MigrationRunner 会自动按版本号排序执行。
final List<Migration> allMigrations = [
  Migration034(),
  Migration037(),
  Migration040(),
  Migration053(),
];
