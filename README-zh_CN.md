# AgentOS Runtime

<p align="center">
  <strong>agentos_desktop 与 agentos_embedding 共用的服务编排运行时核心</strong>
</p>

<p align="center">
  <a href="#设计目标">设计目标</a> •
  <a href="#快速开始">快速开始</a> •
  <a href="#核心模块">核心模块</a> •
  <a href="README.md">English</a>
</p>

---

`agentos_desktop` 与 `agentos_embedding` 共同依赖的**运行时核心包**。

它把原本散落在桌面端的服务编排、API Gateway、数据迁移、模型业务等能力下沉为一个**与平台/UI 无关**的库，宿主只需实现一个 `RuntimeHost` 接口即可复用全部后端能力。

```
┌──────────────────────────────────────────────────────────────┐
│                        宿主 (Host)                              │
│   agentos_desktop (Flutter)        agentos_embedding (headless) │
│   FlutterRuntimeHost               EmbeddedRuntimeHost          │
└───────────────────────────┬────────────────────────────────────┘
                            │ 实现 RuntimeHost 接口
┌───────────────────────────▼────────────────────────────────────┐
│                      AgentOSRuntime (门面)                       │
│                                                                │
│  数据迁移 → 进程清理 → Gateway/Kernel 引导 → 受管服务 → 模型自动运行 │
│                                                                │
│  ┌────────────┐  ┌──────────────┐  ┌──────────────────────────┐ │
│  │ GatewayHost│  │ServiceSuper- │  │ ModelStore (模型业务门面) │ │
│  │ :8888      │  │visor (编排器) │  │                          │ │
│  │ ├ Kernel   │  │ ├ agentServer│  │ ├ 内置清单 + 下载/导入    │ │
│  │ ├ HTTP     │  │ ├ opentool   │  │ ├ 兼容性评估              │ │
│  │ └ 服务定位器│  │ ├ embedding  │  │ └ 自动运行                │ │
│  └────────────┘  │ ├ llama      │  └──────────────────────────┘ │
│                  │ ├ whisper    │                              │
│                  │ └ tts        │                              │
│                  └──────────────┘                              │
└────────────────────────────────────────────────────────────────┘
```

## 设计目标

- **平台无关**：runtime 唯一感知宿主差异的入口是 `RuntimeHost`（数据目录、二进制查找路径、资产读取、通知）。库本身不依赖 Flutter。
- **一处实现，两端复用**：桌面端（全量服务）与嵌入式（资源受限、无头）共用同一套服务编排与模型逻辑，仅运行档位（`RuntimeProfile`）不同。
- **进程内 Gateway**：以 in-process `shelf` server 托管 AgentOS API Gateway，并引导 `agentos-kernel`，把服务状态、应用列表、远端模型变更实时同步给 Kernel。

## 安装

本包以 `path` 依赖的方式被宿主工程引用（`publish_to: none`）：

```yaml
dependencies:
  agentos_runtime:
    path: ../agentos_runtime
```

环境要求：Dart SDK `^3.9.0`。

## 快速开始

### 1. 实现 `RuntimeHost`

宿主负责桥接平台能力。runtime 通过该接口获取数据目录、二进制查找路径、资产与通知通道。

```dart
import 'package:agentos_runtime/agentos_runtime.dart';

class MyRuntimeHost implements RuntimeHost {
  MyRuntimeHost({required this.dataDir});

  @override
  final String dataDir; // 数据根目录（desktop: ApplicationSupport；embedding: 配置项）

  @override
  List<String> get binSearchPaths => const []; // 外部服务二进制查找根目录（按优先级）

  @override
  String? serviceLogDir(String serviceName) => null; // null 表示使用 dataDir/logs

  @override
  Future<String> loadAsset(String key) async {
    // desktop 走 rootBundle；embedding 走可执行文件旁的资产目录
    return '...';
  }

  @override
  void notify(RuntimeNotification n) {
    // desktop → NotificationService（i18n 后弹 UI）；embedding → 日志
  }

  @override
  RuntimeProfile get profile => RuntimeProfile.desktop;
}
```

### 2. 创建并启动 runtime

```dart
final host = MyRuntimeHost(dataDir: '/path/to/data');

final runtime = await AgentOSRuntime.create(
  host: host,
  config: const RuntimeConfig(gatewayPort: 8888),
  // desktop 注入聚合第三方应用的 AppCatalogProvider；embedding 默认 EmptyAppCatalog
  appCatalog: const EmptyAppCatalog(),
);

// 监听启动进度 / 端口冲突 / 错误
runtime.events.listen((e) => print(e));

final ok = await runtime.start();
if (!ok) {
  // Gateway 端口被占用，启动失败（同时上抛 portConflict 事件）
}

// 业务门面
runtime.services;      // 服务编排器（启停 / 状态）
runtime.gateway;       // Gateway 宿主（baseUrl / 状态流）
runtime.serviceLocator;// 服务定位器
runtime.kernel;        // KernelService（Gateway 启动后可用）
runtime.liteAgentSdk;  // 共享 LiteAgentSDK 实例
runtime.models;        // 模型业务门面（ModelStore）

// 关闭（幂等）
await runtime.stop();
```

`start()` 严格对应桌面端 Bootstrap 的启动序列：

| 步骤 | 内容 | 配置开关 |
| --- | --- | --- |
| 0 | 数据迁移（内部完成 Hive 初始化） | `runMigrations` |
| 1 | 清理残留 / 孤儿进程 | `cleanupOrphanedProcesses` |
| 2 | 初始化 API Gateway（随之引导 Kernel） | `gatewayPort` / `gatewayExposeLan` |
| 3 | 启动受管服务（Gateway + HarnessKit + 后端服务） | `startHarness` / `startEmbeddings` |
| 4 | 加载远端模型缓存 | — |
| 5 | 模型自动运行（可选） | `autoRunModels` |

## App 使用 HarnessKit

HarnessKit 随 AgentOS Runtime 启动为唯一的 Harness 进程和 runtime。安装型进程 App 在
`app.json` 中声明 `harnessKit` 且健康检查通过后，AppDaemon 只会把它的 AppKit `bundleId`
登记到 Gateway；它不会创建新的 Harness 进程。内置 Harness App 和这些接入 App 都通过
标准 `/harnesskit/*` API 并发访问同一个 runtime 和数据库，Gateway 按已认证的 AppKit
`bundleId` 隔离外部 App 的线程、运行结果和事件访问；内置 Harness 与侧边栏继续共享默认空间
中的现有记录。升级前没有记录 App 归属的旧线程保留在默认空间，不会自动迁移到外部 App。
App 自己不需要实现 Harness HTTP/SSE 服务：

```json
{
  "manifestVersion": 1,
  "architecture": "any",
  "appType": "process",
  "bundleId": "com.example.crm",
  "name": "CRM",
  "version": "1.0.0",
  "run": {
    "type": "process",
    "entry": "server.js",
    "port": 8080,
    "healthCheck": "/health"
  },
  "harnessKit": {}
}
```

Harness 引擎是宿主级共享状态，只有内置 Harness App 可以通过引擎菜单切换；切换后，所有
接入 App 后续请求都会进入新引擎，HTTP API 保持不变。请求的 AppKit `bundleId` 会作为 actor
身份传入 Harness，并用于隔离线程记录。App 可在每次请求中通过 `toolPolicy` 限制工具，并通过
`llmConfigOverride` 提供该请求的模型配置。宿主唯一 runtime 管理 ToolKit 目录；设置
`harnessKit.toolkit: false` 会让该 App 的每次运行请求强制使用空的工具 allow-list，开启时
仍可通过 `toolPolicy` 按请求限制工具。停止或卸载 App 只会撤销其 HarnessKit 访问权限，
不会停止共享 runtime 或删除共享 Harness 数据。

没有声明 `harnessKit` 的 App 不会自动获得 HarnessKit 访问权限。自定义 AgentOS 宿主仍可通过
`HarnessKitClientRegistry` 注入自己的 HarnessKit client。

## 运行配置 `RuntimeConfig`

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `gatewayPort` | `8888` | Gateway 监听端口 |
| `gatewayExposeLan` | `true` | 是否对局域网开放（`false` 仅监听 `127.0.0.1`） |
| `startHarness` | `true` | 是否启动宿主托管的 HarnessKit 服务 |
| `startEmbeddings` | `null` | 是否启动 embeddings；`null` 时按档位决定（desktop 启动，embedded 不启动） |
| `runMigrations` | `true` | 启动时是否执行版本数据迁移 |
| `cleanupOrphanedProcesses` | `true` | 启动时是否清理孤儿进程 |
| `autoRunModels` | `false` | 启动后是否执行模型自动运行（desktop 由 ModelManagerController 负责） |

## 核心模块

| 模块 | 入口 | 职责 |
| --- | --- | --- |
| **门面** | `AgentOSRuntime` | 生命周期编排（create / start / stop）、事件流、能力面聚合 |
| **宿主抽象** | `RuntimeHost` / `RuntimeEnv` | 唯一的平台差异接口；`RuntimeEnv` 为全局环境访问点 |
| **Gateway** | `GatewayHost` | in-process shelf server、Kernel 引导、服务/应用/模型变更向 Kernel 同步 |
| **服务编排** | `ServiceSupervisor` | 统一管理后台服务生命周期（原桌面 DaemonManager 下沉） |
| **受管服务** | `AgentServerService` / `OpentoolDaemonService` / `EmbeddingService` / `LlamaService` / `WhisperService` / `TtsService` | 各外部服务子进程的启停与状态 |
| **服务定位器** | `RuntimeServiceLocator` | 实现 `AgentOSServiceLocator`，向 Kernel 暴露端口/状态/模型/应用/附近设备 |
| **应用目录** | `AppCatalogProvider` / `EmptyAppCatalog` | 第三方应用元数据来源；嵌入式用空实现排除第三方应用 |
| **附近** | `PeerDiscoveryService` / `FileTransferService` / `TlsCertificateManager` / `TransferHttpServer` | 通过 mDNS/TLS 发现设备、带确认的安全文件传输、TLS 证书管理（使用 `basic_utils`）、传输 HTTP 服务器 |
| **模型** | `ModelStore` / `ModelRepository` / `ModelProvider` | 模型清单、下载/导入、运行实例、兼容性评估、自动运行 |
| **存储** | `HiveStorage` / `ModelRecords` | 基于 Hive 的持久化 |
| **数据迁移** | `MigrationRunner` / `allMigrations` | 版本化数据迁移（当前含 0.3.4 / 0.3.7 / 0.4.0） |
| **系统信息** | `SystemInfoService` / `SystemCapability` | 硬件/系统能力探测（供模型兼容性评估） |
| **日志** | `AppLogger` | 统一的分组 `Logger` 工厂 |

### 受管服务

`ServiceSupervisor` 按依赖顺序启动，逆序关闭：

1. **API Gateway**（`GatewayHost`）—— 启动失败（端口占用）即整体失败
2. **Agent Server**（liteagent server）
3. **OpenTool Daemon**
4. **Embedding 服务**（异步启动，非核心依赖，可按档位关闭）

用户按需启动的本地模型服务（`llama` / `whisper` / `tts`）由 `ModelStore` 驱动，在关闭时统一回收。

## 公共导出入口

| 入口 | 用途 |
| --- | --- |
| `package:agentos_runtime/agentos_runtime.dart` | runtime 的全部公共 API（门面、配置、宿主、服务、模型、存储、迁移、日志等） |
| `package:agentos_runtime/api.dart` | 转发 `agentos-api` 的服务定位器契约类型（`AgentOSServiceLocator` / `AppInfo` / `LlmModelInfo` / `ServiceState` / `ServiceStatusEvent`），宿主无需直接依赖 `agentos-api` |
| `package:agentos_runtime/kernel.dart` | 转发 `agentos-kernel` 公共 API（`KernelService` / `KernelAdminService` 等），宿主无需直接依赖 `agentos-kernel` |

## 事件模型

`runtime.events` 推送 `RuntimeEvent`：

- `bootProgress`：启动进度（用于宿主展示进度/日志）
- `portConflict`：Gateway 端口被占用（desktop 弹窗，embedding 记录日志/退出），携带 `port`
- `notification`：通知透传，携带 `RuntimeNotification`
- `fatalError`：致命错误

通知（`RuntimeNotification`）采用 i18n key（`titleKey` / `messageKey` / `params`），由宿主决定如何翻译与展示——runtime 内部不直接弹 UI。

## 宿主实现参考

- **桌面端**：`agentos_desktop` 的 `FlutterRuntimeHost` + `DesktopAppCatalog`（数据目录走 `ApplicationSupport`，资产走 `rootBundle`，通知走 `NotificationService`，聚合内置/已安装第三方应用）。
- **嵌入式**：`agentos_embedding` 的 `EmbeddedRuntimeHost`（数据目录由启动参数指定，资产走可执行文件旁目录，使用 `EmptyAppCatalog`），runtime 由 `AdminServer` 原生注入调用，不经 HTTP 中转。

## 依赖

| 包 | 用途 |
| --- | --- |
| `agentos_api` (path) | 服务定位器契约、API 路径常量 |
| `liteagent_sdk_dart` | LiteAgent SDK |
| `shelf` | in-process HTTP server |
| `http` | HTTP 客户端 |
| `hive` | 本地持久化 |
| `basic_utils` | TLS 证书生成（替代 openssl 依赖） |
| `crypto` / `path` / `logging` | 基础设施 |

> `agentos-kernel` 通过宿主的依赖传递引入（`lib/kernel.dart` 转发其公共 API）。

## 开发

```bash
dart pub get
dart analyze
dart test
```

> 本包为库工程，无需 `run`；验证以 `dart analyze` 编译通过为准。
