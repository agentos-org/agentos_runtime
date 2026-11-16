/// Entry point re-exporting the agentos-api contract types
///
/// For use by hosts (agentos_desktop / agentos_embedding), so hosts do not need to depend on the
/// agentos-api package directly. It only re-exports the service locator contract types, and does not include the Kit controller implementations or
/// ApiConfig (the latter has the same name as the runtime's own ApiConfig).
library;

export 'package:agentos_api/agentos_api.dart'
    show
        AgentOSServiceLocator,
        AppInfo,
        LlmModelInfo,
        ServiceState,
        ServiceStatusEvent;
