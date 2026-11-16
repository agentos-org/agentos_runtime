# AgentOS Runtime

<p align="center">
  <strong>Shared service-orchestration core for agentos_desktop and agentos_embedding</strong>
</p>

<p align="center">
  <a href="#design-goals">Design Goals</a> •
  <a href="#quick-start">Quick Start</a> •
  <a href="#core-modules">Core Modules</a> •
  <a href="README-zh_CN.md">中文文档</a>
</p>

---

The **runtime core package** depended on by both `agentos_desktop` and `agentos_embedding`.

It pushes the service orchestration, API Gateway, data migration, and model business logic — originally scattered across the desktop app — down into a single **platform-/UI-agnostic** library. A host only needs to implement a `RuntimeHost` interface to reuse all backend capabilities.

```
┌──────────────────────────────────────────────────────────────┐
│                          Host                                  │
│   agentos_desktop (Flutter)        agentos_embedding (headless) │
│   FlutterRuntimeHost               EmbeddedRuntimeHost          │
└───────────────────────────┬────────────────────────────────────┘
                            │ implements RuntimeHost
┌───────────────────────────▼────────────────────────────────────┐
│                   AgentOSRuntime (facade)                       │
│                                                                │
│  migrate → cleanup → Gateway/Kernel boot → services → auto-run  │
│                                                                │
│  ┌────────────┐  ┌──────────────┐  ┌──────────────────────────┐ │
│  │ GatewayHost│  │ServiceSuper- │  │ ModelStore (model facade)│ │
│  │ :8888      │  │visor         │  │                          │ │
│  │ ├ Kernel   │  │ ├ agentServer│  │ ├ catalog + download/imp │ │
│  │ ├ HTTP     │  │ ├ opentool   │  │ ├ compatibility eval     │ │
│  │ └ locator  │  │ ├ embedding  │  │ └ auto-run               │ │
│  └────────────┘  │ ├ llama      │  └──────────────────────────┘ │
│                  │ ├ whisper    │                              │
│                  │ └ tts        │                              │
│                  └──────────────┘                              │
└────────────────────────────────────────────────────────────────┘
```

## Design Goals

- **Platform-agnostic**: the runtime's only awareness of host differences is `RuntimeHost` (data directory, binary search paths, asset loading, notifications). The library itself does not depend on Flutter.
- **Write once, reuse on both ends**: the desktop (full services) and embedded (resource-constrained, headless) builds share the same service orchestration and model logic — only the runtime profile (`RuntimeProfile`) differs.
- **In-process Gateway**: hosts the AgentOS API Gateway as an in-process `shelf` server, boots `agentos-kernel`, and syncs service status, app list, and remote-model changes to the Kernel in real time.

## Installation

This package is referenced by hosts as a `path` dependency (`publish_to: none`):

```yaml
dependencies:
  agentos_runtime:
    path: ../agentos_runtime
```

Requirements: Dart SDK `^3.13.0`.

## Quick Start

### 1. Implement `RuntimeHost`

The host bridges platform capabilities. The runtime obtains the data directory, binary search paths, assets, and notification channel through this interface.

```dart
import 'package:agentos_runtime/agentos_runtime.dart';

class MyRuntimeHost implements RuntimeHost {
  MyRuntimeHost({required this.dataDir});

  @override
  final String dataDir; // data root (desktop: ApplicationSupport; embedding: config)

  @override
  List<String> get binSearchPaths => const []; // external binary search roots (by priority)

  @override
  String? serviceLogDir(String serviceName) => null; // null = use dataDir/logs

  @override
  Future<String> loadAsset(String key) async {
    // desktop → rootBundle; embedding → asset dir next to the executable
    return '...';
  }

  @override
  void notify(RuntimeNotification n) {
    // desktop → NotificationService (UI after i18n); embedding → logs
  }

  @override
  RuntimeProfile get profile => RuntimeProfile.desktop;
}
```

### 2. Create and start the runtime

```dart
final host = MyRuntimeHost(dataDir: '/path/to/data');

final runtime = await AgentOSRuntime.create(
  host: host,
  config: const RuntimeConfig(gatewayPort: 8888),
  // desktop injects an AppCatalogProvider aggregating third-party apps;
  // embedding defaults to EmptyAppCatalog
  appCatalog: const EmptyAppCatalog(),
);

// Listen to boot progress / port conflict / errors
runtime.events.listen((e) => print(e));

final ok = await runtime.start();
if (!ok) {
  // Gateway port is taken, startup failed (a portConflict event is also emitted)
}

// Capability surface
runtime.services;       // service supervisor (start/stop / status)
runtime.gateway;        // Gateway host (baseUrl / status stream)
runtime.serviceLocator; // service locator
runtime.kernel;         // KernelService (available after Gateway starts)
runtime.liteAgentSdk;   // shared LiteAgentSDK instance
runtime.models;         // model business facade (ModelStore)

// Shut down (idempotent)
await runtime.stop();
```

`start()` strictly mirrors the desktop Bootstrap startup sequence:

| Step | Action | Config switch |
| --- | --- | --- |
| 0 | Data migration (initializes Hive internally) | `runMigrations` |
| 1 | Cleanup leftover / orphaned processes | `cleanupOrphanedProcesses` |
| 2 | Initialize the API Gateway (boots the Kernel) | `gatewayPort` / `gatewayExposeLan` |
| 3 | Start managed services (Gateway + HarnessKit + backend services) | `startHarness` / `startEmbeddings` |
| 4 | Load the remote-model cache | — |
| 5 | Model auto-run (optional) | `autoRunModels` |

## Runtime Configuration `RuntimeConfig`

| Field | Default | Description |
| --- | --- | --- |
| `gatewayPort` | `8888` | Gateway listening port |
| `gatewayExposeLan` | `true` | Expose to the LAN (`false` listens on `127.0.0.1` only) |
| `startHarness` | `true` | Start the host-managed HarnessKit service |
| `startEmbeddings` | `null` | Start embeddings; `null` decides by profile (desktop on, embedded off) |
| `runMigrations` | `true` | Run versioned data migration on startup |
| `cleanupOrphanedProcesses` | `true` | Clean up orphaned processes on startup |
| `autoRunModels` | `false` | Auto-run models after startup (on desktop handled by ModelManagerController) |

## Core Modules

| Module | Entry point | Responsibility |
| --- | --- | --- |
| **Facade** | `AgentOSRuntime` | Lifecycle orchestration (create / start / stop), event stream, capability aggregation |
| **Host abstraction** | `RuntimeHost` / `RuntimeEnv` | The single platform-difference interface; `RuntimeEnv` is the global environment access point |
| **Gateway** | `GatewayHost` | In-process shelf server, Kernel boot, syncing service/app/model changes to the Kernel |
| **Service orchestration** | `ServiceSupervisor` | Unified lifecycle management for background services (the former desktop DaemonManager) |
| **Managed services** | `AgentServerService` / `OpentoolDaemonService` / `EmbeddingService` / `LlamaService` / `WhisperService` / `TtsService` | Start/stop and status of external service subprocesses |
| **Service locator** | `RuntimeServiceLocator` | Implements `AgentOSServiceLocator`, exposing ports/status/models/apps/nearby to the Kernel |
| **App catalog** | `AppCatalogProvider` / `EmptyAppCatalog` | Source of third-party app metadata; embedded uses the empty impl to exclude third-party apps |
| **Nearby** | `PeerDiscoveryService` / `FileTransferService` / `TlsCertificateManager` / `TransferHttpServer` | Device discovery via mDNS/TLS, secure file transfer with confirmation, TLS certificate management (uses `basic_utils`), transfer HTTP server |
| **Models** | `ModelStore` / `ModelRepository` / `ModelProvider` | Model catalog, download/import, running instances, compatibility evaluation, auto-run |
| **Storage** | `HiveStorage` / `ModelRecords` | Hive-based persistence |
| **Data migration** | `MigrationRunner` / `allMigrations` | Versioned data migration (currently 0.3.4 / 0.3.7 / 0.4.0) |
| **System info** | `SystemInfoService` / `SystemCapability` | Hardware/system capability probing (feeds model compatibility evaluation) |
| **Logging** | `AppLogger` | Unified grouped `Logger` factory |

### Managed services

`ServiceSupervisor` starts in dependency order and stops in reverse:

1. **API Gateway** (`GatewayHost`) — failure (port taken) fails the whole startup
2. **Agent Server** (liteagent server)
3. **OpenTool Daemon**
4. **HarnessKit** (one host-managed process and runtime shared by the built-in Harness and AppKit-registered Apps)
5. **Embedding service** (started asynchronously; non-core dependency; can be disabled by profile)

Local model services started on demand (`llama` / `whisper` / `tts`) are driven by `ModelStore` and reclaimed uniformly on shutdown.

## Public Export Entries

| Entry | Purpose |
| --- | --- |
| `package:agentos_runtime/agentos_runtime.dart` | All public runtime APIs (facade, config, host, services, models, storage, migration, logging, etc.) |
| `package:agentos_runtime/api.dart` | Forwards `agentos-api` service-locator contracts (`AgentOSServiceLocator` / `AppInfo` / `LlmModelInfo` / `ServiceState` / `ServiceStatusEvent`); hosts need not depend on `agentos-api` directly |
| `package:agentos_runtime/kernel.dart` | Forwards `agentos-kernel` public APIs (`KernelService` / `KernelAdminService`, etc.); hosts need not depend on `agentos-kernel` directly |

## Event Model

`runtime.events` emits `RuntimeEvent`:

- `bootProgress`: boot progress (for the host to display progress/logs)
- `portConflict`: Gateway port taken (desktop shows a dialog; embedding logs/exits), carries `port`
- `notification`: passthrough notification, carries `RuntimeNotification`
- `fatalError`: fatal error

Notifications (`RuntimeNotification`) use i18n keys (`titleKey` / `messageKey` / `params`); the host decides how to translate and display them — the runtime never pops UI itself.

## Reference Host Implementations

- **Desktop**: `agentos_desktop`'s `FlutterRuntimeHost` + `DesktopAppCatalog` (data dir via `ApplicationSupport`, assets via `rootBundle`, notifications via `NotificationService`, aggregating bundled/installed third-party apps).
- **Embedded**: `agentos_embedding`'s `EmbeddedRuntimeHost` (data dir from startup args, assets from a directory next to the executable, using `EmptyAppCatalog`); the runtime is injected and called natively by `AdminServer` without HTTP indirection.

## Dependencies

| Package | Purpose |
| --- | --- |
| `agentos_api` (path) | Service-locator contracts, API path constants |
| `liteagent_sdk_dart` | LiteAgent SDK |
| `shelf` | In-process HTTP server |
| `http` | HTTP client |
| `hive` | Local persistence |
| `basic_utils` | TLS certificate generation (replaces openssl dependency) |
| `crypto` / `path` / `logging` | Infrastructure |

> `agentos-kernel` is pulled in transitively through the host's dependencies (`lib/kernel.dart` forwards its public APIs).

## Development

```bash
dart pub get
dart analyze
dart test
```

> This is a library package; no `run` needed. Verification passes as long as `dart analyze` compiles.
