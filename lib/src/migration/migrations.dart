import 'migration.dart';
import 'migrations/migration_0_3_4.dart';
import 'migrations/migration_0_3_7.dart';
import 'migrations/migration_0_4_0.dart';
import 'migrations/migration_0_5_3.dart';

/// All registered version migrations
///
/// When adding a migration:
/// 1. create the migration class under the `migrations/` directory (see Migration034)
/// 2. import it here and append it to the end of the list
///
/// MigrationRunner automatically runs them in version order.
final List<Migration> allMigrations = [
  Migration034(),
  Migration037(),
  Migration040(),
  Migration053(),
];
