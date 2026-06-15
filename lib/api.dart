/// agentos-api 契约类型转发入口
///
/// 供宿主（agentos_desktop / agentos_embedding）使用，使宿主无需直接依赖
/// agentos-api 包。仅转发服务定位器契约类型，不包含 Kit 控制器实现与
/// ApiConfig（后者与 runtime 自身的 ApiConfig 同名）。
library;

export 'package:agentos_api/agentos_api.dart'
    show
        AgentOSServiceLocator,
        AppInfo,
        LlmModelInfo,
        ServiceState,
        ServiceStatusEvent;
