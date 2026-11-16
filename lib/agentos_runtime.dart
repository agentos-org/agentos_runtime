/// AgentOS Runtime
///
/// Core runtime package shared by agentos_desktop and agentos_embedding.
library;

// Facade and configuration
export 'src/runtime.dart';
export 'src/runtime_config.dart';

// Host abstraction
export 'src/host/runtime_host.dart';
export 'src/host/runtime_events.dart';
export 'src/host/runtime_compat.dart';
export 'src/i18n/runtime_i18n.dart';

// NotifyKit is shared by Runtime, Apps and the desktop Shell.
export 'package:agentos_api/agentos_api.dart'
    show
        NotifyKitLevel,
        NotifyKitNotification,
        NotifyKitGroup,
        NotifyKitSnapshot,
        NotifyKitAppEvent,
        NotifyKitRateLimitException,
        NotifyKitService;

// App catalog
export 'src/apps/app_catalog_provider.dart';

// Configuration
export 'src/config/api_config.dart';

// System information
export 'src/system/system_info_service.dart';
export 'src/system/system_capability.dart';

// Storage
export 'src/storage/hive_storage.dart';
export 'src/storage/model_records.dart';

// Data migration
export 'src/migration/migration.dart';
export 'src/migration/migration_runner.dart';
export 'src/migration/migrations.dart';
export 'src/migration/migrations/migration_0_5_3.dart';
export 'src/migration/support_layout.dart';

// Service orchestration
export 'src/supervisor/service_supervisor.dart';
export 'src/supervisor/process_registry.dart';
export 'src/supervisor/services/agent_server_service.dart';
export 'src/supervisor/services/harness_server_service.dart';
export 'src/supervisor/services/opentool_daemon_service.dart';
export 'src/supervisor/services/embedding_service.dart';
export 'src/supervisor/services/llama_service.dart';
export 'src/supervisor/services/whisper_service.dart';
export 'src/supervisor/services/tts_service.dart';
export 'src/supervisor/services/server_failure_extractor.dart';

// Service locator and Gateway
export 'src/locator/runtime_service_locator.dart';
export 'src/gateway/gateway_host.dart';

// Nearby Transfer
export 'src/nearby/file_transfer_service.dart'
    show PendingTransferRequest, PendingFileEntry;
export 'src/nearby/transfer_http_server.dart'
    show AvatarProvider, PairingRequest, PendingPairingRequest;

// Models
export 'src/model/custom_model_id.dart';
export 'src/model/model_repository.dart';
export 'src/model/model_provider.dart';
export 'src/model/model_solution.dart';
export 'src/model/model_store.dart';
export 'src/model/migration_service.dart';
export 'src/model/compatibility/compatibility_evaluator.dart';
export 'src/model/compatibility/memory_estimator.dart';
export 'src/model/compatibility/scorer.dart';

// Logging
export 'src/logging/app_logger.dart';
