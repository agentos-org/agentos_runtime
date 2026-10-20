/// AgentOS Runtime
///
/// agentos_desktop 与 agentos_embedding 共同依赖的运行时核心包。
library;

// 门面与配置
export 'src/runtime.dart';
export 'src/runtime_config.dart';

// 宿主抽象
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

// 应用目录
export 'src/apps/app_catalog_provider.dart';

// 配置
export 'src/config/api_config.dart';

// 系统信息
export 'src/system/system_info_service.dart';
export 'src/system/system_capability.dart';

// 存储
export 'src/storage/hive_storage.dart';
export 'src/storage/model_records.dart';

// 数据迁移
export 'src/migration/migration.dart';
export 'src/migration/migration_runner.dart';
export 'src/migration/migrations.dart';
export 'src/migration/migrations/migration_0_5_3.dart';
export 'src/migration/support_layout.dart';

// 服务编排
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

// 服务定位器与 Gateway
export 'src/locator/runtime_service_locator.dart';
export 'src/gateway/gateway_host.dart';

// Nearby Transfer
export 'src/nearby/file_transfer_service.dart'
    show PendingTransferRequest, PendingFileEntry;
export 'src/nearby/transfer_http_server.dart'
    show AvatarProvider, PairingRequest, PendingPairingRequest;

// 模型
export 'src/model/custom_model_id.dart';
export 'src/model/model_repository.dart';
export 'src/model/model_provider.dart';
export 'src/model/model_solution.dart';
export 'src/model/model_store.dart';
export 'src/model/migration_service.dart';
export 'src/model/compatibility/compatibility_evaluator.dart';
export 'src/model/compatibility/memory_estimator.dart';
export 'src/model/compatibility/scorer.dart';

// 日志
export 'src/logging/app_logger.dart';
