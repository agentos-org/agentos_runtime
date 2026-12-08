import 'dart:async';

import 'package:agentos_api/agentos_api.dart' show AppKitService;
import 'package:logging/logging.dart';

import '../logging/app_logger.dart';
import '../storage/hive_storage.dart';
import '../storage/model_records.dart';
import '../supervisor/services/llama_service.dart';
import '../supervisor/services/tts_service.dart';
import '../supervisor/services/whisper_service.dart';
import 'model_repository.dart';

/// Model start result
class ModelStartResult {
  final bool success;
  final String? error;
  final int? port;

  const ModelStartResult({required this.success, this.error, this.port});
}

/// Managed model summary (headless, no UI state)
///
/// Composed from the built-in model manifest + local download state + imported metadata + running instances,
/// for the embedded AdminServer / any host without a UI.
class ManagedModelSummary {
  final String id;
  final String name;
  final String displayName;
  final String description;
  final ModelTask task;
  final String parameters;
  final String quantization;
  final double sizeGB;
  final String? downloadUrl;
  final bool isDownloaded;
  final bool isImported;
  final bool isRunning;
  final double downloadProgress;
  final DownloadState downloadState;
  final String? localPath;
  final int? contextSize;
  final int? port;

  const ManagedModelSummary({
    required this.id,
    required this.name,
    required this.displayName,
    required this.description,
    required this.task,
    required this.parameters,
    required this.quantization,
    required this.sizeGB,
    this.downloadUrl,
    this.isDownloaded = false,
    this.isImported = false,
    this.isRunning = false,
    this.downloadProgress = 0.0,
    this.downloadState = DownloadState.idle,
    this.localPath,
    this.contextSize,
    this.port,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'displayName': displayName,
        'description': description,
        'task': task.name,
        'parameters': parameters,
        'quantization': quantization,
        'sizeGB': sizeGB,
        if (downloadUrl != null) 'downloadUrl': downloadUrl,
        'isDownloaded': isDownloaded,
        'isImported': isImported,
        'isRunning': isRunning,
        'downloadProgress': downloadProgress,
        'downloadState': downloadState.name,
        if (localPath != null) 'localPath': localPath,
        if (contextSize != null) 'contextSize': contextSize,
        if (port != null) 'port': port,
      };
}

/// Model download progress event
class ModelDownloadEvent {
  final String modelId;
  final double progress;
  final DownloadState state;
  final String? statusMessage;

  const ModelDownloadEvent({
    required this.modelId,
    required this.progress,
    required this.state,
    this.statusMessage,
  });

  Map<String, dynamic> toJson() => {
        'modelId': modelId,
        'progress': progress,
        'state': state.name,
        if (statusMessage != null) 'status': statusMessage,
      };
}

/// Model business facade (pure Dart)
///
/// UI-independent business capabilities of the original agentos_desktop ModelManagerController, moved down:
/// - local models: list / download / pause / resume / cancel / delete / start / stop / auto-run
/// - remote models: platform cache + custom CRUD (Hive persistence)
/// - settings: auto-run switch / list of last-run models
///
/// The desktop ModelManagerController keeps providing the UI state binding and calls this class to sync
/// when remote models change; the embedding AdminServer calls this class directly.
class ModelStore {
  static final Logger _logger = AppLogger.modelManager;

  ModelStore._();

  static ModelStore? _instance;

  static ModelStore get instance => _instance ??= ModelStore._();

  final _remoteModelsChangedController = StreamController<void>.broadcast();
  final _downloadEventsController =
      StreamController<ModelDownloadEvent>.broadcast();

  List<RemoteModelRecord> _platformRemoteModels = const [];
  List<RemoteModelRecord> _customRemoteModels = const [];
  bool _remoteLoaded = false;

  /// Remote model change notification (GatewayHost subscribes to sync the kernel)
  Stream<void> get remoteModelsChanged => _remoteModelsChangedController.stream;

  /// Download progress event stream (used by AdminServer SSE)
  Stream<ModelDownloadEvent> get downloadEvents =>
      _downloadEventsController.stream;

  // ===========================================================================
  // Remote models (platform + custom)
  // ===========================================================================

  /// Platform remote models (with the isDisabled preference)
  List<RemoteModelRecord> get platformRemoteModels {
    _ensureRemoteLoaded();
    return _platformRemoteModels;
  }

  /// Custom remote models
  List<RemoteModelRecord> get customRemoteModels {
    _ensureRemoteLoaded();
    return _customRemoteModels;
  }

  void _ensureRemoteLoaded() {
    if (_remoteLoaded) return;
    if (!HiveStorage.isInitialized) return;
    reloadRemoteModelsFromStorage();
  }

  /// Reload remote models from Hive (platform cache + custom)
  void reloadRemoteModelsFromStorage() {
    try {
      _platformRemoteModels =
          HiveStorage.remoteModelsCacheBox.values.toList(growable: false);
      _customRemoteModels =
          HiveStorage.customRemoteModelsBox.values.toList(growable: false);
      _remoteLoaded = true;
    } catch (e) {
      _logger.warning('从存储加载远端模型失败: $e');
    }
  }

  /// Platform remote models synced by the host (called after the desktop login fetch; pass an empty list on logout)
  ///
  /// When [persist] is true, also writes to the Hive cache.
  Future<void> setPlatformRemoteModels(
    List<RemoteModelRecord> models, {
    bool persist = true,
  }) async {
    _platformRemoteModels = List.unmodifiable(models);
    _remoteLoaded = true;
    if (persist && HiveStorage.isInitialized) {
      try {
        final box = HiveStorage.remoteModelsCacheBox;
        await box.clear();
        await box.putAll({for (final m in models) m.id: m});
      } catch (e) {
        _logger.warning('保存平台远端模型缓存失败: $e');
      }
    }
    _notifyRemoteModelsChanged();
  }

  /// Clear the in-memory list of platform remote models (the cache is kept, preserving the isDisabled preference)
  void clearPlatformRemoteModels() {
    _platformRemoteModels = const [];
    _remoteLoaded = true;
    _notifyRemoteModelsChanged();
  }

  Future<void> _persistCustomRemoteModels() async {
    if (!HiveStorage.isInitialized) return;
    final box = HiveStorage.customRemoteModelsBox;
    await box.clear();
    await box.putAll({for (final m in _customRemoteModels) m.id: m});
  }

  /// Custom remote models synced as a whole by the host (called after the desktop controller changes them)
  Future<void> setCustomRemoteModels(List<RemoteModelRecord> models) async {
    _customRemoteModels = List.unmodifiable(models);
    _remoteLoaded = true;
    await _persistCustomRemoteModels();
    _notifyRemoteModelsChanged();
  }

  /// Add a custom remote model
  Future<void> addCustomRemoteModel(RemoteModelRecord model) async {
    _ensureRemoteLoaded();
    _customRemoteModels = [..._customRemoteModels, model];
    await _persistCustomRemoteModels();
    _notifyRemoteModelsChanged();
  }

  /// Update a custom remote model
  Future<bool> updateCustomRemoteModel(
      String id, RemoteModelRecord updated) async {
    _ensureRemoteLoaded();
    final list = [..._customRemoteModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    list[index] = updated;
    _customRemoteModels = list;
    await _persistCustomRemoteModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  /// Delete a custom remote model
  Future<bool> deleteCustomRemoteModel(String id) async {
    _ensureRemoteLoaded();
    final list = [..._customRemoteModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    list.removeAt(index);
    _customRemoteModels = list;
    await _persistCustomRemoteModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  /// Toggle the disabled state of a custom remote model
  Future<bool> toggleCustomRemoteModelDisabled(String id) async {
    _ensureRemoteLoaded();
    final list = [..._customRemoteModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    final m = list[index];
    list[index] = RemoteModelRecord(
      id: m.id,
      modelEndpoints: m.modelEndpoints,
      adapterSettings: m.adapterSettings,
      name: m.name,
      alias: m.alias,
      description: m.description,
      task: m.task,
      provider: m.provider,
      inputModalities: m.inputModalities,
      outputModalities: m.outputModalities,
      capabilities: m.capabilities,
      baseUrl: m.baseUrl,
      apiKey: m.apiKey,
      temperature: m.temperature,
      contextSize: m.contextSize,
      maxOutputTokens: m.maxOutputTokens,
      isDisabled: !m.isDisabled,
      billingType: m.billingType,
      cardName: m.cardName,
      planNameZh: m.planNameZh,
      planNameEn: m.planNameEn,
    );
    _customRemoteModels = list;
    await _persistCustomRemoteModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  void _notifyRemoteModelsChanged() {
    if (!_remoteModelsChangedController.isClosed) {
      _remoteModelsChangedController.add(null);
    }
  }

  // ===========================================================================
  // Third-party app models
  // ===========================================================================

  List<AppModelRecord> _appModels = const [];
  bool _appModelsLoaded = false;

  // Persisted registrations retain preferences; session ids alone determine
  // which App-provided endpoints can currently be advertised.
  Set<String>? _activeAppModelIds;
  bool Function(String bundleId)? _appModelOwnerIsRunning;
  bool _requireAppModelSubscription = false;
  AppKitService? _appModelAppKit;
  StreamSubscription<void>? _appModelConnectivitySubscription;

  /// Watch the gateway's current AppKit service and refresh model consumers
  /// when an App connects or disconnects.
  void watchAppModelSubscriptions(AppKitService? service) {
    if (_requireAppModelSubscription && identical(service, _appModelAppKit)) {
      return;
    }
    unawaited(_appModelConnectivitySubscription?.cancel());
    _requireAppModelSubscription = true;
    _appModelAppKit = service;
    _appModelConnectivitySubscription = service?.appConnectivityChanges.listen(
      (_) => _notifyRemoteModelsChanged(),
    );
    _notifyRemoteModelsChanged();
  }

  bool isAppModelOwnerSubscribed(String bundleId) =>
      !_requireAppModelSubscription ||
      (_appModelAppKit?.isAppOnline(bundleId) ?? false);

  void setAppModelLifecycleTracking(bool enabled, {bool Function(String bundleId)? isOwnerRunning}) {
    _appModelOwnerIsRunning = enabled ? isOwnerRunning : null;
    _activeAppModelIds = enabled ? <String>{} : null;
    _notifyRemoteModelsChanged();
  }

  List<AppModelRecord> get availableAppModels {
    final records = appModels;
    final active = _activeAppModelIds;
    return [
      for (final model in records)
        if (isAppModelOwnerSubscribed(model.appBundleId) &&
            (active == null ||
                (active.contains(model.id) &&
                    (_appModelOwnerIsRunning?.call(model.appBundleId) ?? true))))
          model,
    ];
  }

  void _markAppModelRegistered(AppModelRecord model) {
    if (_appModelOwnerIsRunning?.call(model.appBundleId) ?? true) {
      _activeAppModelIds?.add(model.id);
    } else {
      _activeAppModelIds?.remove(model.id);
    }
  }

  /// Called only when the last backend instance stops or exits. Registered
  /// bundle ids may retain mixed case even though installed ids are lowercase.
  void deactivateAppModelsOfApp(String bundleId) {
    final active = _activeAppModelIds;
    if (active == null) return;
    final key = bundleId.trim().toLowerCase();
    var changed = false;
    for (final model in appModels) {
      if (model.appBundleId.trim().toLowerCase() == key) {
        changed = active.remove(model.id) || changed;
      }
    }
    if (changed) _notifyRemoteModelsChanged();
  }

  /// List of models registered by third-party apps
  List<AppModelRecord> get appModels {
    _ensureAppModelsLoaded();
    return _appModels;
  }

  void _ensureAppModelsLoaded() {
    if (_appModelsLoaded) return;
    if (!HiveStorage.isInitialized) return;
    reloadAppModelsFromStorage();
  }

  /// Reload app models from Hive
  void reloadAppModelsFromStorage() {
    try {
      _appModels =
          HiveStorage.appModelsBox.values.toList(growable: false);
      _appModelsLoaded = true;
    } catch (e) {
      _logger.warning('从存储加载应用模型失败: $e');
    }
  }

  Future<void> _persistAppModels() async {
    if (!HiveStorage.isInitialized) return;
    final box = HiveStorage.appModelsBox;
    await box.clear();
    // The primary key is the hashid (AppModelRecord.id).
    await box.putAll({for (final m in _appModels) m.id: m});
  }

  /// App models synced as a whole by the host
  Future<void> setAppModels(List<AppModelRecord> models) async {
    _appModels = List.unmodifiable(models);
    _appModelsLoaded = true;
    await _persistAppModels();
    _notifyRemoteModelsChanged();
  }

  /// Add an app model
  Future<void> addAppModel(AppModelRecord model) async {
    _ensureAppModelsLoaded();
    _appModels = [..._appModels, model];
    _markAppModelRegistered(model);
    await _persistAppModels();
    _notifyRemoteModelsChanged();
  }

  /// Update an app model. [id] is the hashid of the model.
  Future<bool> updateAppModel(String id, AppModelRecord updated) async {
    _ensureAppModelsLoaded();
    final list = [..._appModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    list[index] = updated;
    _appModels = list;
    _markAppModelRegistered(updated);
    await _persistAppModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  /// Delete an app model. [id] is the hashid of the model.
  Future<bool> deleteAppModel(String id) async {
    _ensureAppModelsLoaded();
    final list = [..._appModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    list.removeAt(index);
    _activeAppModelIds?.remove(id);
    _appModels = list;
    await _persistAppModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  /// Get the model list by app bundleId
  List<AppModelRecord> getAppModelsByBundleId(String bundleId) {
    _ensureAppModelsLoaded();
    return _appModels.where((m) => m.appBundleId == bundleId).toList();
  }

  /// Batch-delete models by app bundleId (called when the app is unregistered)
  Future<int> removeAppModelsByBundleId(String bundleId) async {
    _ensureAppModelsLoaded();
    final before = _appModels.length;
    _appModels = _appModels.where((m) => m.appBundleId != bundleId).toList();
    final removed = before - _appModels.length;
    if (removed > 0) {
      await _persistAppModels();
      _notifyRemoteModelsChanged();
    }
    return removed;
  }

  /// Toggle the disabled state of an app model. [id] is the hashid of the model.
  Future<bool> toggleAppModelDisabled(String id) async {
    _ensureAppModelsLoaded();
    final list = [..._appModels];
    final index = list.indexWhere((m) => m.id == id);
    if (index == -1) return false;
    final m = list[index];
    list[index] = AppModelRecord(
      id: m.id,
      name: m.name,
      alias: m.alias,
      description: m.description,
      task: m.task,
      provider: m.provider,
      modelEndpoints: m.modelEndpoints,
      adapterSettings: m.adapterSettings,
      inputModalities: m.inputModalities,
      outputModalities: m.outputModalities,
      capabilities: m.capabilities,
      baseUrl: m.baseUrl,
      apiKey: m.apiKey,
      contextSize: m.contextSize,
      maxOutputTokens: m.maxOutputTokens,
      isDisabled: !m.isDisabled,
      appBundleId: m.appBundleId,
      appName: m.appName,
    );
    _appModels = list;
    await _persistAppModels();
    _notifyRemoteModelsChanged();
    return true;
  }

  /// Clear the app models
  void clearAppModels() {
    _appModels = const [];
    _appModelsLoaded = true;
    _notifyRemoteModelsChanged();
  }

  // ===========================================================================
  // Local models: list
  // ===========================================================================

  /// List all managed models (built-in + imported), composing the download/running state
  Future<List<ManagedModelSummary>> listModels() async {
    final repo = ModelRepository.instance;
    final sources = await repo.getAllSortedModels();
    final localModels = await repo.getLocalModels();
    final importedMeta = await repo.getImportedModelsMeta();
    final ctxSizes = await repo.getAllModelContextSizes();
    final activeDownloads = repo.getActiveDownloadTasks();

    final runningIds = _collectRunningModelIds();
    final portByModelId = _collectRunningPorts();

    final result = <ManagedModelSummary>[];
    final processedIds = <String>{};

    for (final source in sources) {
      final local =
          localModels.where((l) => l.modelId == source.id).firstOrNull;
      final download = activeDownloads[source.id];
      processedIds.add(source.id);
      result.add(ManagedModelSummary(
        id: source.id,
        name: source.name,
        displayName: source.displayName,
        description: source.description,
        task: source.task,
        parameters: source.parameters,
        quantization: source.quantization,
        sizeGB: source.sizeGB,
        downloadUrl: source.downloadUrl,
        isDownloaded: local != null,
        isImported: false,
        isRunning: runningIds.contains(source.id),
        downloadProgress: local != null ? 1.0 : (download?.progress ?? 0.0),
        downloadState: local != null
            ? DownloadState.completed
            : (download?.state ?? DownloadState.idle),
        localPath: local?.filePath,
        contextSize: ctxSizes[source.id] ?? source.contextSize,
        port: portByModelId[source.id],
      ));
    }

    // Imported non-built-in models
    for (final local in localModels) {
      if (processedIds.contains(local.modelId)) continue;
      final meta = importedMeta[local.modelId];
      result.add(ManagedModelSummary(
        id: local.modelId,
        name: local.fileName,
        displayName: meta != null && meta.displayName.isNotEmpty
            ? meta.displayName
            : local.modelId,
        description: meta?.description ?? 'imported local model',
        task: meta?.task ?? ModelTask.chat,
        parameters: '',
        quantization: '',
        sizeGB: local.sizeBytes / (1024 * 1024 * 1024),
        isDownloaded: true,
        isImported: true,
        isRunning: runningIds.contains(local.modelId),
        downloadProgress: 1.0,
        downloadState: DownloadState.completed,
        localPath: local.filePath,
        contextSize: ctxSizes[local.modelId],
        port: portByModelId[local.modelId],
      ));
    }

    return result;
  }

  Set<String> _collectRunningModelIds() {
    final ids = <String>{};
    for (final instance in LlamaService.instance.runningInstances) {
      final id = instance.currentModelId;
      if (id != null) ids.add(id);
    }
    final whisperId = WhisperService.instance.runningModelId;
    if (WhisperService.instance.isRunning && whisperId != null) {
      ids.add(whisperId);
    }
    for (final instance in TtsService.instance.runningInstances) {
      final id = instance.currentModelId;
      if (id != null) ids.add(id);
    }
    return ids;
  }

  Map<String, int> _collectRunningPorts() {
    final ports = <String, int>{};
    for (final instance in LlamaService.instance.runningInstances) {
      final id = instance.currentModelId;
      final port = instance.currentPort;
      if (id != null && port > 0) ports[id] = port;
    }
    final whisperId = WhisperService.instance.runningModelId;
    final whisperPort = WhisperService.instance.currentPort;
    if (WhisperService.instance.isRunning &&
        whisperId != null &&
        whisperPort != null) {
      ports[whisperId] = whisperPort;
    }
    for (final instance in TtsService.instance.runningInstances) {
      final id = instance.currentModelId;
      final port = instance.currentPort;
      if (id != null && port > 0) ports[id] = port;
    }
    return ports;
  }

  Future<ModelSource?> _findSource(String modelId) async {
    final sources = await ModelRepository.instance.getAllSortedModels();
    return sources.where((s) => s.id == modelId).firstOrNull;
  }

  // ===========================================================================
  // Local models: download
  // ===========================================================================

  /// Download a model (resume is handled by the repository); returns immediately and progress goes through [downloadEvents]
  Future<bool> downloadModel(String modelId) async {
    final source = await _findSource(modelId);
    if (source == null || source.downloadUrl.isEmpty) {
      _logger.warning('downloadModel: 未找到模型或无下载地址: $modelId');
      return false;
    }
    final repo = ModelRepository.instance;

    await repo.saveDownloadState(
      modelId: modelId,
      downloadUrl: source.downloadUrl,
      progress: 0.0,
      downloadedBytes: 0,
      totalBytes: 0,
      mmprojUrl: source.mmprojUrl,
      modelSizeGB: source.sizeGB,
      mmprojSizeGB: source.mmprojSizeGB,
      vocoderUrl: source.vocoderUrl,
      vocoderSizeGB: source.vocoderSizeGB,
      pleUrl: source.pleUrl,
      pleSizeGB: source.pleSizeGB,
    );

    double lastPersisted = 0.0;

    // Not awaited: the download runs in the background and the caller tracks it through the event stream
    unawaited(repo
        .downloadModel(
      modelId: modelId,
      downloadUrl: source.downloadUrl,
      mmprojUrl: source.mmprojUrl,
      modelSizeGB: source.sizeGB,
      mmprojSizeGB: source.mmprojSizeGB,
      vocoderUrl: source.vocoderUrl,
      vocoderSizeGB: source.vocoderSizeGB,
      pleUrl: source.pleUrl,
      pleSizeGB: source.pleSizeGB,
      onProgress: (progress) {
        _emitDownloadEvent(modelId, progress, DownloadState.downloading);
        if (progress - lastPersisted >= 0.05) {
          lastPersisted = progress;
          final task = repo.getDownloadTask(modelId);
          repo.saveDownloadState(
            modelId: modelId,
            downloadUrl: source.downloadUrl,
            progress: progress,
            downloadedBytes: task?.downloadedBytes ?? 0,
            totalBytes: task?.totalBytes ?? 0,
            mmprojUrl: source.mmprojUrl,
            modelSizeGB: source.sizeGB,
            mmprojSizeGB: source.mmprojSizeGB,
            vocoderUrl: source.vocoderUrl,
            vocoderSizeGB: source.vocoderSizeGB,
            pleUrl: source.pleUrl,
            pleSizeGB: source.pleSizeGB,
          );
        }
      },
      onStatus: (status) {
        _emitDownloadEvent(
            modelId, -1, DownloadState.downloading, status);
      },
      onStateChanged: (state) {
        _emitDownloadEvent(modelId, -1, state);
      },
    )
        .then((result) async {
      if (result.success) {
        await repo.removeDownloadState(modelId);
        final existing = await repo.getModelContextSize(modelId);
        if (existing == null) {
          await repo.setModelContextSize(modelId, source.contextSize);
        }
        _emitDownloadEvent(modelId, 1.0, DownloadState.completed);
      } else if (result.cancelled) {
        await repo.removeDownloadState(modelId);
        _emitDownloadEvent(modelId, 0.0, DownloadState.idle);
      } else {
        _emitDownloadEvent(
            modelId, 0.0, DownloadState.failed, result.error);
      }
    }));
    return true;
  }

  /// Pause the download
  Future<void> pauseDownload(String modelId) async {
    await ModelRepository.instance.pauseDownload(modelId);
    _emitDownloadEvent(modelId, -1, DownloadState.paused);
  }

  /// Resume the download (when there is no in-memory task, go through the downloadModel resume path again)
  Future<bool> resumeDownload(String modelId) async {
    final repo = ModelRepository.instance;
    final task = repo.getDownloadTask(modelId);
    if (task == null || !task.canResume) {
      return downloadModel(modelId);
    }
    final source = await _findSource(modelId);
    unawaited(repo
        .resumeDownload(
      modelId: modelId,
      mmprojUrl: source?.mmprojUrl,
      modelSizeGB: (source?.sizeGB ?? 0) > 0 ? source?.sizeGB : null,
      mmprojSizeGB: source?.mmprojSizeGB,
      vocoderUrl: source?.vocoderUrl,
      vocoderSizeGB: source?.vocoderSizeGB,
      pleUrl: source?.pleUrl,
      pleSizeGB: source?.pleSizeGB,
      onProgress: (progress) =>
          _emitDownloadEvent(modelId, progress, DownloadState.downloading),
      onStatus: (status) => _emitDownloadEvent(
          modelId, -1, DownloadState.downloading, status),
      onStateChanged: (state) => _emitDownloadEvent(modelId, -1, state),
    )
        .then((result) async {
      if (result.success) {
        await repo.removeDownloadState(modelId);
        _emitDownloadEvent(modelId, 1.0, DownloadState.completed);
      } else if (result.cancelled) {
        await repo.removeDownloadState(modelId);
        _emitDownloadEvent(modelId, 0.0, DownloadState.idle);
      } else {
        _emitDownloadEvent(
            modelId, 0.0, DownloadState.failed, result.error);
      }
    }));
    return true;
  }

  /// Cancel the download
  Future<void> cancelDownload(String modelId) async {
    final repo = ModelRepository.instance;
    await repo.cancelDownload(modelId);
    await repo.removeDownloadState(modelId);
    _emitDownloadEvent(modelId, 0.0, DownloadState.idle);
  }

  /// Delete a model
  Future<void> deleteModel(String modelId) async {
    final repo = ModelRepository.instance;
    if (_collectRunningModelIds().contains(modelId)) {
      await stopModel(modelId);
    }
    final source = await _findSource(modelId);
    await repo.deleteModel(modelId, vocoderUrl: source?.vocoderUrl);
    await repo.removeImportedModelMeta(modelId);
    await repo.removeDownloadState(modelId);
  }

  void _emitDownloadEvent(String modelId, double progress, DownloadState state,
      [String? status]) {
    if (_downloadEventsController.isClosed) return;
    _downloadEventsController.add(ModelDownloadEvent(
      modelId: modelId,
      progress: progress,
      state: state,
      statusMessage: status,
    ));
  }

  // ===========================================================================
  // Local models: start / stop
  // ===========================================================================

  /// Start a model (the headless version of ModelManagerController.startModel)
  Future<ModelStartResult> startModel(String modelId) async {
    final repo = ModelRepository.instance;
    final localModels = await repo.getLocalModels();
    final local = localModels.where((l) => l.modelId == modelId).firstOrNull;
    if (local == null) {
      return const ModelStartResult(success: false, error: 'model not downloaded');
    }

    final source = await _findSource(modelId);
    final importedMeta = (await repo.getImportedModelsMeta())[modelId];
    final task = source?.task ?? importedMeta?.task ?? ModelTask.chat;
    final needsMmproj = source?.needsMmproj ??
        (importedMeta?.mmprojPath?.isNotEmpty ?? false);
    final needsVocoder = source?.needsVocoder ??
        (importedMeta?.vocoderPath?.isNotEmpty ?? false);

    if (task == ModelTask.asr && !needsMmproj) {
      final result = await WhisperService.instance.startServer(
        modelPath: local.filePath,
        modelId: modelId,
      );
      if (result.success) await _recordLastRunModel(modelId);
      return ModelStartResult(
          success: result.success, error: result.error, port: result.port);
    }

    if (task == ModelTask.tts) {
      String? vocoderPath;
      if (needsVocoder) {
        vocoderPath = importedMeta?.vocoderPath ??
            await repo.getVocoderPath(modelId, vocoderUrl: source?.vocoderUrl);
        if (vocoderPath == null) {
          return const ModelStartResult(
              success: false, error: 'vocoder file missing');
        }
      }
      final result = await TtsService.instance.startServer(
        modelPath: local.filePath,
        modelId: modelId,
        vocoderPath: vocoderPath,
      );
      if (result.success) await _recordLastRunModel(modelId);
      return ModelStartResult(
          success: result.success, error: result.error, port: result.port);
    }

    String? mmprojPath;
    if (needsMmproj) {
      mmprojPath =
          importedMeta?.mmprojPath ?? await repo.getMmprojPath(modelId);
      if (mmprojPath == null) {
        return const ModelStartResult(
            success: false, error: 'mmproj file missing');
      }
    }

    final ctxSize = await repo.getModelContextSize(modelId) ??
        source?.contextSize ??
        4096;
    final result = await LlamaService.instance.startServerForType(
      modelType: task,
      modelPath: local.filePath,
      modelId: modelId,
      modelAlias: source?.alias ?? modelId,
      mmprojPath: mmprojPath,
      contextSize: ctxSize,
    );
    if (result.success) await _recordLastRunModel(modelId);
    return ModelStartResult(
        success: result.success, error: result.error, port: result.port);
  }

  /// Stop a model
  Future<void> stopModel(String modelId) async {
    if (WhisperService.instance.isRunning &&
        WhisperService.instance.runningModelId == modelId) {
      await WhisperService.instance.stopServer();
    } else if (TtsService.instance.isModelRunning(modelId)) {
      await TtsService.instance.stopServerByModelId(modelId);
    } else {
      await LlamaService.instance.stopServerByModelId(modelId);
    }
    await _removeLastRunModel(modelId);
  }

  // ===========================================================================
  // Settings / auto-run
  // ===========================================================================

  bool get autoRunEnabled {
    if (!HiveStorage.isInitialized) return true;
    final v = HiveStorage.modelManagerSettingsBox.get('autoRunEnabled');
    return v is bool ? v : true;
  }

  Future<void> setAutoRunEnabled(bool value) async {
    if (!HiveStorage.isInitialized) return;
    await HiveStorage.modelManagerSettingsBox.put('autoRunEnabled', value);
    if (!value) {
      await HiveStorage.modelManagerSettingsBox
          .put('lastRunModelIds', <String>[]);
    }
  }

  List<String> get lastRunModelIds {
    if (!HiveStorage.isInitialized) return const [];
    final v = HiveStorage.modelManagerSettingsBox.get('lastRunModelIds');
    return v is List ? v.whereType<String>().toList() : const [];
  }

  Future<void> _recordLastRunModel(String modelId) async {
    if (!autoRunEnabled || !HiveStorage.isInitialized) return;
    final ids = lastRunModelIds;
    if (!ids.contains(modelId)) {
      await HiveStorage.modelManagerSettingsBox
          .put('lastRunModelIds', [...ids, modelId]);
    }
  }

  Future<void> _removeLastRunModel(String modelId) async {
    if (!autoRunEnabled || !HiveStorage.isInitialized) return;
    final ids = lastRunModelIds;
    if (ids.contains(modelId)) {
      await HiveStorage.modelManagerSettingsBox.put(
          'lastRunModelIds', ids.where((id) => id != modelId).toList());
    }
  }

  /// Auto-run on cold start (the headless version of performAutoRunOnStartup)
  Future<void> performAutoRunOnStartup() async {
    if (!autoRunEnabled) return;
    final ids = lastRunModelIds;
    if (ids.isEmpty) return;

    _logger.info('ModelStore 自动运行: 准备启动 ${ids.length} 个模型');
    final running = _collectRunningModelIds();
    for (final modelId in List<String>.from(ids)) {
      if (running.contains(modelId)) continue;
      final result = await startModel(modelId);
      if (!result.success) {
        _logger.warning('ModelStore 自动运行: $modelId 启动失败: ${result.error}');
      }
    }
    _logger.info('ModelStore 自动运行完成');
  }

  /// Release resources
  void dispose() {
    _remoteModelsChangedController.close();
    _downloadEventsController.close();
  }
}
