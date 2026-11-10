import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import 'compatibility/compatibility_evaluator.dart';
import 'compatibility/memory_estimator.dart';
import 'model_provider.dart';
import '../host/runtime_host.dart';
import '../i18n/runtime_i18n.dart';
import '../storage/hive_storage.dart';
import '../storage/model_records.dart';
import '../system/system_capability.dart';
import '../system/system_info_service.dart';
import '../logging/app_logger.dart';

/// 模型任务类型枚举（取代旧的 ModelTask）
///
/// 描述模型执行的"任务"而非"输入输出格式"：
/// - chat：对话（含纯文本与多模态视觉对话；视觉能力以 [ModelCapabilities.vision] 区分）
/// - embedding：向量嵌入
/// - asr：语音识别（Audio → Text）
/// - tts：语音合成（Text → Audio）
/// - decision：决策模型（llama.cpp `/v1/systemone`，一次前向返回类型化问题的概率）
///
/// 每种任务有一个首选端口，启动时优先尝试；若被占用则由 OS 随机分配可用端口。
enum ModelTask {
  chat('Chat', '对话', 52100),
  embedding('Embedding', '向量嵌入', 52200),
  asr('ASR', '语音识别', 52300),
  tts('TTS', '语音合成', 52400),
  decision('Decision', '决策', 52500);

  final String displayName;
  final String displayNameCN;

  /// 首选端口（优先尝试，被占用时回退 OS 随机分配）
  final int preferredPort;

  const ModelTask(this.displayName, this.displayNameCN, this.preferredPort);

  /// 根据当前语言环境返回本地化的任务名称
  String get localizedDisplayName {
    switch (this) {
      case ModelTask.chat:
        return 'modelTaskChat'.tr;
      case ModelTask.embedding:
        return 'modelTaskEmbedding'.tr;
      case ModelTask.asr:
        return 'modelTaskAsr'.tr;
      case ModelTask.tts:
        return 'modelTaskTts'.tr;
      case ModelTask.decision:
        return 'modelTaskDecision'.tr;
    }
  }
}

/// 数据模态枚举（输入/输出端的数据类型）
enum Modality {
  text('text', '文本'),
  image('image', '图像'),
  audio('audio', '音频'),
  video('video', '视频'),

  /// 决策输出（llama.cpp `/v1/models` 中 `architecture.output_modalities` 的 "decisions"）
  decisions('decisions', '决策');

  final String value;
  final String displayNameCN;

  const Modality(this.value, this.displayNameCN);

  /// 根据当前语言环境返回本地化的模态名称
  String get localizedDisplayName {
    switch (this) {
      case Modality.text:
        return 'modalityText'.tr;
      case Modality.image:
        return 'modalityImage'.tr;
      case Modality.audio:
        return 'modalityAudio'.tr;
      case Modality.video:
        return 'modalityVideo'.tr;
      case Modality.decisions:
        return 'modalityDecisions'.tr;
    }
  }

  /// 从字符串解析（兼容 enum.name 与显式 value）
  static Modality? fromString(String? s) {
    if (s == null) return null;
    for (final m in values) {
      if (m.value == s || m.name == s) return m;
    }
    return null;
  }
}

/// 模型能力描述
///
/// 描述 chat 任务下与 IO 形状正交的能力位（工具调用、流式输出、深度思考等）。
///
/// 注意：视觉能力 **不在这里**——它通过 [Modality.image] (以及未来的
/// [Modality.video]) 是否出现在 `inputModalities` 中表达，参考
/// `ModelInfo.hasVision` getter。这样能避免与 `inputModalities` 的语义重复。
class ModelCapabilities {
  /// 是否支持流式输出
  final bool stream;

  /// 是否支持工具调用（function calling）
  final bool toolCall;

  /// 是否支持深度思考 / 推理（reasoning，对应远端 DTO 的 `deepThink`）
  ///
  /// 默认开启：界面与持久化都以"模型支持深度思考"为基线，
  /// 仅当 JSON / DTO / 用户显式声明 `false` 时才关闭。
  final bool reasoning;

  const ModelCapabilities({
    this.stream = true,
    this.toolCall = false,
    this.reasoning = true,
  });

  factory ModelCapabilities.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const ModelCapabilities();
    return ModelCapabilities(
      stream: json['stream'] as bool? ?? true,
      toolCall: json['tool_call'] as bool? ?? false,
      reasoning: json['reasoning'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() => {
        'stream': stream,
        'tool_call': toolCall,
        'reasoning': reasoning,
      };

  /// 旧 JSON 中可能仍然带有 `vision` 字段，本方法用于回填到
  /// `inputModalities`（与 [ModelSource.fromJson] / [ModelInfo.fromRemoteJson]
  /// 一起使用）。
  static bool readLegacyVision(Map<String, dynamic>? json) {
    if (json == null) return false;
    return json['vision'] as bool? ?? false;
  }
}

/// 下载状态枚举
enum DownloadState {
  idle,        // 空闲/未开始
  downloading, // 下载中
  paused,      // 已暂停
  completed,   // 已完成
  failed,      // 失败
  cancelled,   // 已取消
}

/// 下载任务类
/// 管理单个模型文件的下载，支持暂停、继续、取消
class DownloadTask {
  final String modelId;
  final String downloadUrl;
  final String filePath;
  final String tempPath;
  
  DownloadState _state = DownloadState.idle;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  String? _error;
  
  HttpClient? _httpClient;
  IOSink? _fileSink;
  StreamSubscription? _subscription;
  Completer<DownloadResult>? _completer;
  
  // 回调
  void Function(double progress)? onProgress;
  void Function(String status)? onStatus;
  void Function(DownloadState state)? onStateChanged;
  
  DownloadTask({
    required this.modelId,
    required this.downloadUrl,
    required this.filePath,
  }) : tempPath = '$filePath.download';
  
  /// 当前状态
  DownloadState get state => _state;
  
  /// 已下载字节数
  int get downloadedBytes => _downloadedBytes;
  
  /// 总字节数
  int get totalBytes => _totalBytes;
  
  /// 下载进度 (0.0 - 1.0)
  double get progress => _totalBytes > 0 ? _downloadedBytes / _totalBytes : 0.0;
  
  /// 错误信息
  String? get error => _error;
  
  /// 是否可以暂停
  bool get canPause => _state == DownloadState.downloading;
  
  /// 是否可以继续
  bool get canResume => _state == DownloadState.paused;
  
  /// 是否可以取消
  bool get canCancel => _state == DownloadState.downloading || _state == DownloadState.paused;
  
  void _setState(DownloadState newState) {
    _state = newState;
    onStateChanged?.call(newState);
  }
  
  /// 开始下载
  Future<DownloadResult> start() async {
    if (_state == DownloadState.downloading) {
      return DownloadResult(success: false, error: 'downloadAlreadyInProgress'.tr);
    }
    
    _completer = Completer<DownloadResult>();
    _error = null;
    
    // 检查是否有已下载的部分（断点续传）
    final tempFile = File(tempPath);
    if (await tempFile.exists()) {
      final stat = await tempFile.stat();
      _downloadedBytes = stat.size;
    } else {
      _downloadedBytes = 0;
    }
    
    _setState(DownloadState.downloading);
    onStatus?.call('connectingServer'.tr);
    
    try {
      _httpClient = HttpClient();
      _httpClient!.connectionTimeout = const Duration(seconds: 30);
      _httpClient!.userAgent = 'AgentOS-Desktop/1.0 (Flutter)';
      
      final request = await _httpClient!.getUrl(Uri.parse(downloadUrl));
      request.headers.set('Accept', '*/*');
      request.followRedirects = true;
      request.maxRedirects = 5;
      
      // 断点续传：设置 Range 头
      if (_downloadedBytes > 0) {
        request.headers.set('Range', 'bytes=$_downloadedBytes-');
        onStatus?.call('resumingDownload'.tr);
      }
      
      final response = await request.close();
      
      // 检查响应状态
      if (response.statusCode == 200) {
        // 完整下载
        _totalBytes = response.contentLength;
        _downloadedBytes = 0; // 服务器不支持续传，重新开始
        _fileSink = tempFile.openWrite(mode: FileMode.write);
      } else if (response.statusCode == 206) {
        // 部分内容（断点续传成功）
        final contentRange = response.headers.value('content-range');
        if (contentRange != null) {
          // 格式: bytes start-end/total
          final match = RegExp(r'bytes \d+-\d+/(\d+)').firstMatch(contentRange);
          if (match != null) {
            _totalBytes = int.parse(match.group(1)!);
          }
        }
        _fileSink = tempFile.openWrite(mode: FileMode.append);
      } else {
        _httpClient?.close();
        _setState(DownloadState.failed);
        _error = 'httpError'.trParams({'code': '${response.statusCode}'});
        _completer!.complete(DownloadResult(success: false, error: _error));
        return _completer!.future;
      }
      
      onStatus?.call('downloadingDots'.tr);
      
      // 监听数据流
      _subscription = response.listen(
        (chunk) {
          if (_state != DownloadState.downloading) return;
          
          _fileSink?.add(chunk);
          _downloadedBytes += chunk.length;
          
          if (_totalBytes > 0) {
            onProgress?.call(progress);
          }
        },
        onDone: () async {
          await _fileSink?.close();
          _fileSink = null;
          _httpClient?.close();
          _httpClient = null;
          
          if (_state == DownloadState.downloading) {
            // 下载完成，重命名文件
            await _finishDownload();
          }
        },
        onError: (e) async {
          await _cleanup();
          _setState(DownloadState.failed);
          _error = 'downloadFailedError'.trParams({'error': '$e'});
          if (!_completer!.isCompleted) {
            _completer!.complete(DownloadResult(success: false, error: _error));
          }
        },
        cancelOnError: true,
      );
      
    } catch (e) {
      await _cleanup();
      _setState(DownloadState.failed);
      _error = 'downloadFailedError'.trParams({'error': '$e'});
      if (!_completer!.isCompleted) {
        _completer!.complete(DownloadResult(success: false, error: _error));
      }
    }
    
    return _completer!.future;
  }
  
  /// 暂停下载
  Future<void> pause() async {
    if (_state != DownloadState.downloading) return;
    
    _setState(DownloadState.paused);
    onStatus?.call('downloadPaused'.tr);
    
    // 暂停订阅但不关闭连接，保留已下载的数据
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.flush();
    await _fileSink?.close();
    _fileSink = null;
    
    _httpClient?.close();
    _httpClient = null;
  }
  
  /// 继续下载
  Future<DownloadResult> resume() async {
    if (_state != DownloadState.paused) {
      return DownloadResult(success: false, error: 'downloadResumeNotSupported'.tr);
    }
    
    // 重新开始下载（会自动断点续传）
    return start();
  }
  
  /// 取消下载并删除文件
  Future<void> cancel() async {
    if (_state != DownloadState.downloading && _state != DownloadState.paused) {
      return;
    }
    
    _setState(DownloadState.cancelled);
    onStatus?.call('downloadCancelled'.tr);
    
    // 停止下载
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.close();
    _fileSink = null;
    
    _httpClient?.close();
    _httpClient = null;
    
    // 删除临时文件
    try {
      final tempFile = File(tempPath);
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
    } catch (_) {}
    
    // 完成 Future
    if (_completer != null && !_completer!.isCompleted) {
      _completer!.complete(DownloadResult(
        success: false,
        error: 'downloadCancelled'.tr,
        cancelled: true,
      ));
    }
  }
  
  /// 完成下载，重命名临时文件
  Future<void> _finishDownload() async {
    onStatus?.call('savingFile'.tr);
    
    try {
      final tempFile = File(tempPath);
      final targetFile = File(filePath);
      
      // 如果目标文件已存在，先删除
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      
      // 尝试重命名，如果失败则复制后删除
      try {
        await tempFile.rename(filePath);
      } catch (e) {
        await tempFile.copy(filePath);
        await tempFile.delete();
      }
      
      _setState(DownloadState.completed);
      onStatus?.call('downloadComplete'.tr);
      
      if (!_completer!.isCompleted) {
        _completer!.complete(DownloadResult(
          success: true,
          filePath: filePath,
          sizeBytes: _downloadedBytes,
        ));
      }
    } catch (e) {
      _setState(DownloadState.failed);
      _error = 'saveFileFailed'.trParams({'error': '$e'});
      if (!_completer!.isCompleted) {
        _completer!.complete(DownloadResult(success: false, error: _error));
      }
    }
  }
  
  /// 清理资源
  Future<void> _cleanup() async {
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.close();
    _fileSink = null;
    
    _httpClient?.close();
    _httpClient = null;
  }
  
  /// 销毁任务
  Future<void> dispose() async {
    await _cleanup();
  }
}

/// 模型仓库服务
/// 管理 GGUF 模型的存储、下载和删除
class ModelRepository {
  static ModelRepository? _instance;
  static ModelRepository get instance => _instance ??= ModelRepository._();

  static final Logger _logger = AppLogger.modelRepository;

  ModelRepository._();

  String? _modelsDir;

  /// 用户设置的自定义模型目录（null 表示使用默认路径）
  String? _customModelsDir;

  // 兼容性评估器
  final CompatibilityEvaluator _evaluator = CompatibilityEvaluator();
  
  // 下载任务管理
  final Map<String, DownloadTask> _downloadTasks = {};

  /// 自定义目录是否因不可访问而降级到了默认目录
  bool _customDirDegraded = false;

  /// 自定义目录是否处于降级状态（外部磁盘不可达时降级到默认目录）
  bool get isCustomDirDegraded => _customDirDegraded;

  /// 获取模型存储目录
  ///
  /// 当设置了自定义目录时，会验证目录是否可访问（含重试）。
  /// 如果自定义目录不可访问，降级到默认目录以保证应用正常运行，
  /// 同时标记降级状态供 UI 层显示提示。
  Future<String> getModelsDirectory() async {
    if (_modelsDir != null) {
      if (_customModelsDir != null && _customModelsDir!.isNotEmpty) {
        if (!await isDirectoryAccessible(_customModelsDir!)) {
          _logger.warning('自定义模型目录不可访问，降级到默认目录: $_customModelsDir');
          _modelsDir = null;
          _customDirDegraded = true;
          return _getOrCreateDefaultModelsDir();
        }
        _customDirDegraded = false;
      }
      return _modelsDir!;
    }

    if (_customModelsDir != null && _customModelsDir!.isNotEmpty) {
      if (!await isDirectoryAccessible(_customModelsDir!)) {
        _logger.warning('自定义模型目录不可访问，降级到默认目录: $_customModelsDir');
        _customDirDegraded = true;
        return _getOrCreateDefaultModelsDir();
      }
      _customDirDegraded = false;
      _modelsDir = _customModelsDir;
    } else {
      _modelsDir = await _getOrCreateDefaultModelsDir();
    }

    final dir = Directory(_modelsDir!);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    return _modelsDir!;
  }

  Future<String> _getOrCreateDefaultModelsDir() async {
    final defaultDir = path.join(RuntimeEnv.dataDir, 'models');
    final dir = Directory(defaultDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _modelsDir = defaultDir;
    return defaultDir;
  }

  /// 检查目录是否可访问（存在且可写入），对外部磁盘有重试机制
  ///
  /// 外部磁盘（如 USB）在 macOS 启动初期可能短暂不可达，
  /// 通过递增间隔重试避免误判。
  Future<bool> isDirectoryAccessible(String dirPath, {int maxRetries = 3}) async {
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      if (attempt > 0) {
        await Future.delayed(Duration(milliseconds: 500 * attempt));
      }
      try {
        final dir = Directory(dirPath);
        if (!await dir.exists()) continue;
        final testFile = File(path.join(dirPath, '.access_test_${DateTime.now().millisecondsSinceEpoch}'));
        await testFile.writeAsString('');
        await testFile.delete();
        return true;
      } catch (e) {
        _logger.fine('目录访问检查第 ${attempt + 1} 次失败: $dirPath ($e)');
      }
    }
    return false;
  }

  /// 获取默认模型目录路径（不受自定义设置影响）
  Future<String> getDefaultModelsDirectory() async {
    final defaultDir = path.join(RuntimeEnv.dataDir, 'models');
    final dir = Directory(defaultDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return defaultDir;
  }

  /// 设置自定义模型目录
  ///
  /// 传入 null 或空字符串表示恢复使用默认路径。
  /// 调用后需要重新初始化模型列表。
  void setCustomModelsDirectory(String? dirPath) {
    _customModelsDir = (dirPath != null && dirPath.isNotEmpty) ? dirPath : null;
    _modelsDir = null;
    _customDirDegraded = false;
  }

  /// 获取当前自定义目录路径（null 表示使用默认）
  String? get customModelsDir => _customModelsDir;

  /// 获取所有本地模型
  Future<List<LocalModelInfo>> getLocalModels() async {
    final modelsDir = await getModelsDirectory();
    final dir = Directory(modelsDir);

    if (!await dir.exists()) {
      return [];
    }

    final models = <LocalModelInfo>[];

    await for (final entity in dir.list()) {
      if (entity is File && 
          (entity.path.endsWith('.gguf') || entity.path.endsWith('.bin'))) {
        final fileName = path.basename(entity.path);
        
        // 排除 macOS Apple Double 资源分支文件、mmproj 和 vocoder 附属文件
        if (fileName.startsWith('._') || isMmprojFile(fileName) || isVocoderFile(fileName)) {
          continue;
        }
        
        final stat = await entity.stat();
        
        models.add(LocalModelInfo(
          filePath: entity.path,
          fileName: fileName,
          sizeBytes: stat.size,
          modifiedTime: stat.modified,
          modelId: _parseModelId(fileName),
        ));
      }
    }

    // 按修改时间排序
    models.sort((a, b) => b.modifiedTime.compareTo(a.modifiedTime));

    return models;
  }

  /// 检查模型是否已下载
  Future<bool> isModelDownloaded(String modelId) async {
    final modelsDir = await getModelsDirectory();
    final fileName = _getModelFileName(modelId);
    final filePath = path.join(modelsDir, fileName);
    return File(filePath).exists();
  }

  /// 获取模型文件路径
  Future<String?> getModelPath(String modelId) async {
    final modelsDir = await getModelsDirectory();
    
    // 先尝试 .gguf 扩展名
    final ggufPath = path.join(modelsDir, '$modelId.gguf');
    if (await File(ggufPath).exists()) {
      return ggufPath;
    }
    
    // 再尝试 .bin 扩展名
    final binPath = path.join(modelsDir, '$modelId.bin');
    if (await File(binPath).exists()) {
      return binPath;
    }
    
    return null;
  }
  
  /// 获取 mmproj 文件路径（VLM 模型）
  Future<String?> getMmprojPath(String modelId) async {
    final modelsDir = await getModelsDirectory();
    final mmprojPath = path.join(modelsDir, '$modelId-mmproj.gguf');
    if (await File(mmprojPath).exists()) {
      return mmprojPath;
    }
    return null;
  }
  
  /// 检查 mmproj 文件是否已下载
  Future<bool> isMmprojDownloaded(String modelId) async {
    final mmprojPath = await getMmprojPath(modelId);
    return mmprojPath != null;
  }

  /// 获取 vocoder 文件路径（TTS 模型）
  ///
  /// 优先按模型专属命名 `$modelId-vocoder.gguf` 查找（下载与导入统一使用
  /// 该命名，避免多个 TTS 模型共享同一个按 URL 命名的文件，导致并发下载
  /// 写坏文件或删除模型时误删他人正在使用的 vocoder）；找不到时回退到
  /// [vocoderUrl] 解析出的原始文件名（兼容旧版本下载的共享文件）。
  /// 两者均找不到则返回 null。
  Future<String?> getVocoderPath(String modelId, {String? vocoderUrl}) async {
    final modelsDir = await getModelsDirectory();

    final modelBased = path.join(modelsDir, '$modelId-vocoder.gguf');
    if (await File(modelBased).exists()) return modelBased;

    if (vocoderUrl != null && vocoderUrl.isNotEmpty) {
      final originalName = _fileNameFromUrl(vocoderUrl);
      final urlBased = path.join(modelsDir, originalName);
      if (await File(urlBased).exists()) return urlBased;
    }

    return null;
  }

  /// 检查 vocoder 文件是否已下载
  Future<bool> isVocoderDownloaded(String modelId, {String? vocoderUrl}) async {
    final vocoderPath = await getVocoderPath(modelId, vocoderUrl: vocoderUrl);
    return vocoderPath != null;
  }

  /// 从下载 URL 提取文件名
  static String _fileNameFromUrl(String url) {
    final uri = Uri.parse(url);
    return Uri.decodeComponent(uri.pathSegments.last);
  }

  /// 判断文件是否为 vocoder 文件
  static bool isVocoderFile(String fileName) {
    final lowerName = fileName.toLowerCase();
    return lowerName.contains('vocoder') ||
           lowerName.contains('tokenizer') && lowerName.contains('tts');
  }
  
  /// 导入 mmproj 文件（VLM 模型）
  /// 
  /// [sourcePath] mmproj 源文件路径
  /// [modelId] 关联的主模型 ID
  /// [onProgress] 拷贝进度回调
  Future<ImportResult> importMmproj({
    required String sourcePath,
    required String modelId,
    void Function(double progress)? onProgress,
  }) async {
    final sourceFile = File(sourcePath);
    
    // 检查源文件是否存在
    if (!await sourceFile.exists()) {
      return ImportResult(success: false, error: 'sourceFileNotExist'.tr);
    }
    
    // 获取目标目录
    final modelsDir = await getModelsDirectory();
    final targetFileName = '$modelId-mmproj.gguf';
    final targetPath = path.join(modelsDir, targetFileName);
    
    // 检查目标文件是否已存在
    if (await File(targetPath).exists()) {
      return ImportResult(
        success: false, 
        error: 'projectorFileAlreadyExists'.tr,
      );
    }
    
    try {
      // 获取源文件大小
      final stat = await sourceFile.stat();
      final totalBytes = stat.size;
      
      // 拷贝文件（带进度）
      final targetFile = File(targetPath);
      final input = sourceFile.openRead();
      final output = targetFile.openWrite();
      
      int copiedBytes = 0;
      
      await for (final chunk in input) {
        output.add(chunk);
        copiedBytes += chunk.length;
        onProgress?.call(copiedBytes / totalBytes);
      }
      
      await output.close();
      
      return ImportResult(
        success: true,
        filePath: targetPath,
        modelId: modelId,
        sizeBytes: totalBytes,
      );
    } catch (e) {
      // 清理可能创建的不完整文件
      try {
        final targetFile = File(targetPath);
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      
      return ImportResult(success: false, error: 'copyFileFailed'.trParams({'error': '$e'}));
    }
  }
  
  /// 判断文件是否为 mmproj 文件
  static bool isMmprojFile(String fileName) {
    final lowerName = fileName.toLowerCase();
    return lowerName.contains('mmproj') || 
           lowerName.contains('mm-proj') ||
           lowerName.contains('vision-proj') ||
           lowerName.contains('clip');
  }

  /// 下载模型
  /// 
  /// [modelId] 模型 ID
  /// [downloadUrl] 下载地址
  /// [mmprojUrl] mmproj 文件下载地址（VLM 模型需要）
  /// [modelSizeGB] 主模型大小（用于计算总进度）
  /// [mmprojSizeGB] mmproj 文件大小（用于计算总进度）
  /// [vocoderUrl] vocoder 文件下载地址（TTS 模型需要）
  /// [vocoderSizeGB] vocoder 文件大小（用于计算总进度）
  /// [onProgress] 进度回调 (0.0 - 1.0)
  /// [onStatus] 状态回调
  /// [onStateChanged] 下载状态变化回调
  Future<DownloadResult> downloadModel({
    required String modelId,
    required String downloadUrl,
    String? mmprojUrl,
    double? modelSizeGB,
    double? mmprojSizeGB,
    String? vocoderUrl,
    double? vocoderSizeGB,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final modelsDir = await getModelsDirectory();
    final fileName = _getModelFileName(modelId);
    final filePath = path.join(modelsDir, fileName);

    // 确保目录存在
    final dir = Directory(modelsDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    // 计算总大小和各部分权重（用于进度计算）
    final hasMmproj = mmprojUrl != null && mmprojUrl.isNotEmpty;
    final hasVocoder = vocoderUrl != null && vocoderUrl.isNotEmpty;
    final totalSize = (modelSizeGB ?? 1.0) 
        + (hasMmproj ? (mmprojSizeGB ?? 0.5) : 0)
        + (hasVocoder ? (vocoderSizeGB ?? 0.3) : 0);
    final modelWeight = (modelSizeGB ?? 1.0) / totalSize;
    final mmprojWeight = hasMmproj ? (mmprojSizeGB ?? 0.5) / totalSize : 0.0;
    final vocoderWeight = hasVocoder ? (vocoderSizeGB ?? 0.3) / totalSize : 0.0;

    // 创建或获取下载任务
    var task = _downloadTasks[modelId];
    if (task == null || task.state == DownloadState.completed || 
        task.state == DownloadState.cancelled || task.state == DownloadState.failed) {
      task = DownloadTask(
        modelId: modelId,
        downloadUrl: downloadUrl,
        filePath: filePath,
      );
      _downloadTasks[modelId] = task;
    }
    
    // 设置回调（调整进度以反映总进度）
    final hasExtra = hasMmproj || hasVocoder;
    task.onProgress = hasExtra 
        ? (p) => onProgress?.call(p * modelWeight)
        : onProgress;
    task.onStatus = (s) => onStatus?.call(hasExtra ? 'mainModelPrefix'.trParams({'status': s}) : s);
    task.onStateChanged = onStateChanged;
    
    // 开始下载主模型
    final result = await task.start();
    if (!result.success) return result;

    int totalSizeBytes = result.sizeBytes ?? 0;
    double completedWeight = modelWeight;

    // 主模型下载成功后，连续下载 mmproj（VLM 模型）
    if (hasMmproj) {
      onStatus?.call('downloadingVisualProjectorStatus'.tr);
      
      final mmprojFileName = '$modelId-mmproj.gguf';
      final mmprojFilePath = path.join(modelsDir, mmprojFileName);
      
      final mmprojTaskId = '$modelId-mmproj';
      final mmprojTask = DownloadTask(
        modelId: mmprojTaskId,
        downloadUrl: mmprojUrl,
        filePath: mmprojFilePath,
      );
      _downloadTasks[mmprojTaskId] = mmprojTask;
      
      mmprojTask.onProgress = (p) => onProgress?.call(completedWeight + p * mmprojWeight);
      mmprojTask.onStatus = (s) => onStatus?.call('visualProjectorPrefix'.trParams({'status': s}));
      mmprojTask.onStateChanged = onStateChanged;
      
      final mmprojResult = await mmprojTask.start();
      
      if (!mmprojResult.success) {
        return DownloadResult(
          success: false,
          error: 'visualProjectorDownloadFailed'.trParams({'error': mmprojResult.error ?? ''}),
          filePath: result.filePath,
          sizeBytes: result.sizeBytes,
        );
      }
      totalSizeBytes += mmprojResult.sizeBytes ?? 0;
      completedWeight += mmprojWeight;
    }

    // 主模型（+mmproj）下载成功后，连续下载 vocoder（TTS 模型）
    // 已存在可用 vocoder（本模型专属文件或旧版共享文件）时跳过下载，
    // 避免重复下载覆盖其他模型正在使用的文件
    if (hasVocoder &&
        await getVocoderPath(modelId, vocoderUrl: vocoderUrl) == null) {
      onStatus?.call('downloadingVocoderStatus'.tr);

      // 按模型专属命名保存，避免多个 TTS 模型共享同一文件产生下载/删除冲突
      final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

      final vocoderTaskId = '$modelId-vocoder';
      final vocoderTask = DownloadTask(
        modelId: vocoderTaskId,
        downloadUrl: vocoderUrl,
        filePath: vocoderFilePath,
      );
      _downloadTasks[vocoderTaskId] = vocoderTask;

      vocoderTask.onProgress = (p) => onProgress?.call(completedWeight + p * vocoderWeight);
      vocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
      vocoderTask.onStateChanged = onStateChanged;

      final vocoderResult = await vocoderTask.start();

      if (!vocoderResult.success) {
        return DownloadResult(
          success: false,
          error: 'vocoderDownloadFailed'.trParams({'error': vocoderResult.error ?? ''}),
          filePath: result.filePath,
          sizeBytes: totalSizeBytes,
        );
      }
      totalSizeBytes += vocoderResult.sizeBytes ?? 0;
    }

    if (hasExtra) {
      return DownloadResult(
        success: true,
        filePath: result.filePath,
        sizeBytes: totalSizeBytes,
      );
    }
    
    return result;
  }
  
  /// 仅下载 mmproj 文件（主模型已存在但 mmproj 缺失时使用）
  Future<DownloadResult> downloadMmprojOnly({
    required String modelId,
    required String mmprojUrl,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final modelsDir = await getModelsDirectory();
    final mmprojFileName = '$modelId-mmproj.gguf';
    final mmprojFilePath = path.join(modelsDir, mmprojFileName);
    
    // 检查 mmproj 是否已存在
    if (await File(mmprojFilePath).exists()) {
      return DownloadResult(success: true, filePath: mmprojFilePath);
    }
    
    onStatus?.call('downloadingVisualProjectorStatus'.tr);
    
    // 创建新的 mmproj 下载任务（旧 task 的连接已断开）
    final mmprojTaskId = '$modelId-mmproj';
    final mmprojTask = DownloadTask(
      modelId: mmprojTaskId,
      downloadUrl: mmprojUrl,
      filePath: mmprojFilePath,
    );
    _downloadTasks[mmprojTaskId] = mmprojTask;
    
    mmprojTask.onProgress = onProgress;
    mmprojTask.onStatus = (s) => onStatus?.call('visualProjectorPrefix'.trParams({'status': s}));
    mmprojTask.onStateChanged = onStateChanged;
    
    // 下载 mmproj（会自动检测 .download 临时文件进行断点续传）
    return mmprojTask.start();
  }

  /// 仅下载 vocoder 文件（主模型已存在但 vocoder 缺失时使用）
  Future<DownloadResult> downloadVocoderOnly({
    required String modelId,
    required String vocoderUrl,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    // 已存在可用 vocoder（本模型专属文件或旧版共享文件）则直接返回
    final existingVocoder =
        await getVocoderPath(modelId, vocoderUrl: vocoderUrl);
    if (existingVocoder != null) {
      return DownloadResult(success: true, filePath: existingVocoder);
    }

    final modelsDir = await getModelsDirectory();
    // 按模型专属命名保存，避免多个 TTS 模型共享同一文件产生下载/删除冲突
    final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

    onStatus?.call('downloadingVocoderStatus'.tr);

    final vocoderTaskId = '$modelId-vocoder';
    final vocoderTask = DownloadTask(
      modelId: vocoderTaskId,
      downloadUrl: vocoderUrl,
      filePath: vocoderFilePath,
    );
    _downloadTasks[vocoderTaskId] = vocoderTask;

    vocoderTask.onProgress = onProgress;
    vocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
    vocoderTask.onStateChanged = onStateChanged;

    return vocoderTask.start();
  }
  
  /// 暂停下载
  /// 
  /// 同时暂停主模型和 mmproj/vocoder 的下载任务（如果存在）
  Future<void> pauseDownload(String modelId) async {
    final task = _downloadTasks[modelId];
    if (task != null && task.canPause) {
      await task.pause();
    }
    // VL 模型：同时暂停 mmproj 下载任务
    final mmprojTask = _downloadTasks['$modelId-mmproj'];
    if (mmprojTask != null && mmprojTask.canPause) {
      await mmprojTask.pause();
    }
    // TTS 模型：同时暂停 vocoder 下载任务
    final vocoderTask = _downloadTasks['$modelId-vocoder'];
    if (vocoderTask != null && vocoderTask.canPause) {
      await vocoderTask.pause();
    }
  }
  
  /// 继续下载
  /// 
  /// 返回下载结果 Future，需要重新设置回调
  /// 对于 VLM 模型，支持两种恢复场景：
  /// 1. 主模型暂停 -> 恢复主模型，完成后继续下载 mmproj
  /// 2. 主模型已完成，mmproj 暂停 -> 直接恢复 mmproj
  /// 对于 TTS 模型，同理支持 vocoder 的恢复
  Future<DownloadResult> resumeDownload({
    required String modelId,
    String? mmprojUrl,
    double? modelSizeGB,
    double? mmprojSizeGB,
    String? vocoderUrl,
    double? vocoderSizeGB,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final hasMmproj = mmprojUrl != null && mmprojUrl.isNotEmpty;
    final hasVocoder = vocoderUrl != null && vocoderUrl.isNotEmpty;
    final totalSize = (modelSizeGB ?? 1.0) 
        + (hasMmproj ? (mmprojSizeGB ?? 0.5) : 0)
        + (hasVocoder ? (vocoderSizeGB ?? 0.3) : 0);
    final modelWeight = (modelSizeGB ?? 1.0) / totalSize;
    final mmprojWeight = hasMmproj ? (mmprojSizeGB ?? 0.5) / totalSize : 0.0;
    final vocoderWeight = hasVocoder ? (vocoderSizeGB ?? 0.3) / totalSize : 0.0;

    // 检查是否有暂停中的 vocoder 任务（主模型已完成，vocoder 被暂停的场景）
    final vocoderTaskId = '$modelId-vocoder';
    final existingVocoderTask = _downloadTasks[vocoderTaskId];
    if (hasVocoder && existingVocoderTask != null && existingVocoderTask.canResume) {
      onStateChanged?.call(DownloadState.downloading);
      onStatus?.call('resumingDownload'.tr);

      existingVocoderTask.onProgress = (p) => onProgress?.call((modelWeight + mmprojWeight) + p * vocoderWeight);
      existingVocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
      existingVocoderTask.onStateChanged = onStateChanged;

      final vocoderResult = await existingVocoderTask.resume();

      if (vocoderResult.success) {
        final modelPath = await getModelPath(modelId);
        return DownloadResult(success: true, filePath: modelPath, sizeBytes: vocoderResult.sizeBytes);
      }
      return DownloadResult(success: false, error: 'vocoderDownloadFailed'.trParams({'error': vocoderResult.error ?? ''}));
    }
    
    // 检查是否有暂停中的 mmproj 任务（主模型已完成，mmproj 被暂停的场景）
    final mmprojTaskId = '$modelId-mmproj';
    final existingMmprojTask = _downloadTasks[mmprojTaskId];
    if (hasMmproj && existingMmprojTask != null && existingMmprojTask.canResume) {
      onStateChanged?.call(DownloadState.downloading);
      onStatus?.call('resumingDownload'.tr);
      
      existingMmprojTask.onProgress = (p) => onProgress?.call(modelWeight + p * mmprojWeight);
      existingMmprojTask.onStatus = (s) => onStatus?.call('visualProjectorPrefix'.trParams({'status': s}));
      existingMmprojTask.onStateChanged = onStateChanged;
      
      final mmprojResult = await existingMmprojTask.resume();
      
      if (mmprojResult.success) {
        final modelPath = await getModelPath(modelId);
        return DownloadResult(
          success: true,
          filePath: modelPath,
          sizeBytes: mmprojResult.sizeBytes,
        );
      }
      return DownloadResult(
        success: false,
        error: 'visualProjectorDownloadFailed'.trParams({'error': mmprojResult.error ?? ''}),
      );
    }
    
    // 常规场景：恢复主模型下载
    final task = _downloadTasks[modelId];
    if (task == null) {
      return DownloadResult(success: false, error: 'downloadTaskNotExist'.tr);
    }
    if (!task.canResume) {
      return DownloadResult(success: false, error: 'downloadResumeNotSupported'.tr);
    }
    
    // 重新设置回调（调整进度以反映总进度）
    final hasExtra = hasMmproj || hasVocoder;
    task.onProgress = hasExtra 
        ? (p) => onProgress?.call(p * modelWeight)
        : onProgress;
    task.onStatus = (s) => onStatus?.call(hasExtra ? 'mainModelPrefix'.trParams({'status': s}) : s);
    task.onStateChanged = onStateChanged;
    
    final result = await task.resume();
    if (!result.success) return result;

    int totalSizeBytes = result.sizeBytes ?? 0;
    double completedWeight = modelWeight;

    // 如果主模型下载成功且需要下载 mmproj
    if (hasMmproj) {
      final modelsDir = await getModelsDirectory();
      final mmprojFileName = '$modelId-mmproj.gguf';
      final mmprojFilePath = path.join(modelsDir, mmprojFileName);
      
      if (!await File(mmprojFilePath).exists()) {
        onStatus?.call('downloadingVisualProjectorStatus'.tr);
        
        final mmprojTask = DownloadTask(
          modelId: mmprojTaskId,
          downloadUrl: mmprojUrl,
          filePath: mmprojFilePath,
        );
        _downloadTasks[mmprojTaskId] = mmprojTask;
        
        mmprojTask.onProgress = (p) => onProgress?.call(completedWeight + p * mmprojWeight);
        mmprojTask.onStatus = (s) => onStatus?.call('visualProjectorPrefix'.trParams({'status': s}));
        mmprojTask.onStateChanged = onStateChanged;
        
        final mmprojResult = await mmprojTask.start();
        
        if (!mmprojResult.success) {
          return DownloadResult(
            success: false,
            error: 'visualProjectorDownloadFailed'.trParams({'error': mmprojResult.error ?? ''}),
            filePath: result.filePath,
            sizeBytes: result.sizeBytes,
          );
        }
        totalSizeBytes += mmprojResult.sizeBytes ?? 0;
      }
      completedWeight += mmprojWeight;
    }

    // 如果主模型（+mmproj）下载成功且需要下载 vocoder
    if (hasVocoder) {
      final modelsDir = await getModelsDirectory();
      // 按模型专属命名保存，避免多个 TTS 模型共享同一文件产生下载/删除冲突
      final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

      // 已存在可用 vocoder（本模型专属文件或旧版共享文件）时跳过下载
      if (await getVocoderPath(modelId, vocoderUrl: vocoderUrl) == null) {
        onStatus?.call('downloadingVocoderStatus'.tr);

        final vocoderTask = DownloadTask(
          modelId: vocoderTaskId,
          downloadUrl: vocoderUrl,
          filePath: vocoderFilePath,
        );
        _downloadTasks[vocoderTaskId] = vocoderTask;

        vocoderTask.onProgress = (p) => onProgress?.call(completedWeight + p * vocoderWeight);
        vocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
        vocoderTask.onStateChanged = onStateChanged;

        final vocoderResult = await vocoderTask.start();

        if (!vocoderResult.success) {
          return DownloadResult(
            success: false,
            error: 'vocoderDownloadFailed'.trParams({'error': vocoderResult.error ?? ''}),
            filePath: result.filePath,
            sizeBytes: totalSizeBytes,
          );
        }
        totalSizeBytes += vocoderResult.sizeBytes ?? 0;
      }
    }

    if (hasExtra) {
      return DownloadResult(
        success: true,
        filePath: result.filePath,
        sizeBytes: totalSizeBytes,
      );
    }
    
    return result;
  }
  
  /// 取消下载
  /// 
  /// 取消后会删除已下载的临时文件
  /// 同时取消主模型和 mmproj/vocoder 的下载任务（如果存在）
  Future<void> cancelDownload(String modelId) async {
    final task = _downloadTasks[modelId];
    if (task != null && task.canCancel) {
      await task.cancel();
      _downloadTasks.remove(modelId);
    }
    // VL 模型：同时取消 mmproj 下载任务
    final mmprojTaskId = '$modelId-mmproj';
    final mmprojTask = _downloadTasks[mmprojTaskId];
    if (mmprojTask != null && mmprojTask.canCancel) {
      await mmprojTask.cancel();
      _downloadTasks.remove(mmprojTaskId);
    }
    // TTS 模型：同时取消 vocoder 下载任务
    final vocoderTaskId = '$modelId-vocoder';
    final vocoderTask = _downloadTasks[vocoderTaskId];
    if (vocoderTask != null && vocoderTask.canCancel) {
      await vocoderTask.cancel();
      _downloadTasks.remove(vocoderTaskId);
    }
  }
  
  /// 获取下载任务状态
  DownloadTask? getDownloadTask(String modelId) {
    return _downloadTasks[modelId];
  }
  
  /// 获取下载状态
  DownloadState? getDownloadState(String modelId) {
    return _downloadTasks[modelId]?.state;
  }
  
  /// 获取所有活跃的下载任务（正在下载或已暂停）
  Map<String, DownloadTask> getActiveDownloadTasks() {
    final active = <String, DownloadTask>{};
    for (final entry in _downloadTasks.entries) {
      final state = entry.value.state;
      if (state == DownloadState.downloading || state == DownloadState.paused) {
        active[entry.key] = entry.value;
      }
    }
    return active;
  }

  // ===== 下载状态持久化 =====

  /// 获取下载状态持久化文件路径
  Future<String> _getDownloadStatePath() async {
    final modelsDir = await getModelsDirectory();
    return path.join(modelsDir, '.download_states.json');
  }

  /// 保存下载状态到磁盘
  Future<void> saveDownloadState({
    required String modelId,
    required String downloadUrl,
    required double progress,
    required int downloadedBytes,
    required int totalBytes,
    String? mmprojUrl,
    double? modelSizeGB,
    double? mmprojSizeGB,
    String? vocoderUrl,
    double? vocoderSizeGB,
  }) async {
    try {
      final statePath = await _getDownloadStatePath();
      final file = File(statePath);

      Map<String, dynamic> states = {};
      if (await file.exists()) {
        final content = await file.readAsString();
        if (content.isNotEmpty) {
          states = json.decode(content) as Map<String, dynamic>;
        }
      }

      states[modelId] = {
        'modelId': modelId,
        'downloadUrl': downloadUrl,
        'progress': progress,
        'downloadedBytes': downloadedBytes,
        'totalBytes': totalBytes,
        'mmprojUrl': mmprojUrl,
        'modelSizeGB': modelSizeGB,
        'mmprojSizeGB': mmprojSizeGB,
        'vocoderUrl': vocoderUrl,
        'vocoderSizeGB': vocoderSizeGB,
        'savedAt': DateTime.now().toIso8601String(),
      };

      await file.writeAsString(json.encode(states));
    } catch (e) {
      _logger.warning('保存下载状态失败', e);
    }
  }

  /// 从磁盘移除指定模型的下载状态
  Future<void> removeDownloadState(String modelId) async {
    try {
      final statePath = await _getDownloadStatePath();
      final file = File(statePath);
      if (!await file.exists()) return;

      final content = await file.readAsString();
      if (content.isEmpty) return;

      final states = json.decode(content) as Map<String, dynamic>;
      states.remove(modelId);
      await file.writeAsString(json.encode(states));
    } catch (e) {
      _logger.warning('移除下载状态失败', e);
    }
  }

  /// 获取所有持久化的中断下载状态
  /// 
  /// 在 controller 初始化时调用，恢复上次进程关闭前未完成的下载
  /// 只返回磁盘上存在 .download 临时文件的条目（说明确实有部分数据）
  Future<List<PersistedDownloadState>> getInterruptedDownloads() async {
    try {
      final statePath = await _getDownloadStatePath();
      final file = File(statePath);
      if (!await file.exists()) return [];

      final content = await file.readAsString();
      if (content.isEmpty) return [];

      final states = json.decode(content) as Map<String, dynamic>;
      final modelsDir = await getModelsDirectory();
      final result = <PersistedDownloadState>[];

      for (final entry in states.entries) {
        final data = entry.value as Map<String, dynamic>;
        final modelId = data['modelId'] as String;

        // 检查模型是否已经下载完成（.gguf 文件存在则无需恢复）
        final ggufPath = path.join(modelsDir, '$modelId.gguf');
        final binPath = path.join(modelsDir, '$modelId.bin');
        if (await File(ggufPath).exists() || await File(binPath).exists()) {
          continue;
        }

        // 检查 .download 临时文件是否存在
        final tempPath = path.join(modelsDir, '$modelId.gguf.download');
        final tempFile = File(tempPath);
        int actualDownloaded = 0;
        if (await tempFile.exists()) {
          final stat = await tempFile.stat();
          actualDownloaded = stat.size;
        }

        // 临时文件不存在也可恢复（从0开始下载），只要有持久化记录
        final totalBytes = data['totalBytes'] as int? ?? 0;
        final realProgress = totalBytes > 0 && actualDownloaded > 0
            ? actualDownloaded / totalBytes
            : data['progress'] as double? ?? 0.0;

        result.add(PersistedDownloadState(
          modelId: modelId,
          downloadUrl: data['downloadUrl'] as String,
          progress: realProgress,
          downloadedBytes: actualDownloaded,
          totalBytes: totalBytes,
          mmprojUrl: data['mmprojUrl'] as String?,
          modelSizeGB: (data['modelSizeGB'] as num?)?.toDouble(),
          mmprojSizeGB: (data['mmprojSizeGB'] as num?)?.toDouble(),
        ));
      }

      return result;
    } catch (e) {
      _logger.warning('读取中断下载状态失败', e);
      return [];
    }
  }

  /// 删除模型（同时删除关联的 mmproj / vocoder 文件）
  Future<bool> deleteModel(String modelId, {String? vocoderUrl}) async {
    final modelPath = await getModelPath(modelId);
    if (modelPath == null) return false;

    try {
      await File(modelPath).delete();
      
      // 删除关联的 mmproj 文件（VL 模型、多模态嵌入模型等）
      final mmprojPath = await getMmprojPath(modelId);
      if (mmprojPath != null) {
        await File(mmprojPath).delete();
      }

      // 删除关联的 vocoder 文件（TTS 模型）
      // 模型专属命名的文件可直接删除；旧版共享命名（URL 原始文件名）的
      // 文件可能被其他已下载的 TTS 模型引用，仅在无其他引用时删除
      final modelsDir = await getModelsDirectory();
      final ownVocoder = File(path.join(modelsDir, '$modelId-vocoder.gguf'));
      if (await ownVocoder.exists()) {
        await ownVocoder.delete();
      }
      if (vocoderUrl != null && vocoderUrl.isNotEmpty) {
        final sharedVocoder =
            File(path.join(modelsDir, _fileNameFromUrl(vocoderUrl)));
        if (await sharedVocoder.exists() &&
            !await _isVocoderSharedByOthers(modelId, vocoderUrl)) {
          await sharedVocoder.delete();
        }
      }

      return true;
    } catch (e) {
      return false;
    }
  }

  /// 检查除 [excludeModelId] 外，是否还有其他已下载的内置模型引用
  /// 同一个按 URL 命名的 vocoder 文件（旧版共享文件的删除保护）
  Future<bool> _isVocoderSharedByOthers(
      String excludeModelId, String vocoderUrl) async {
    final fileName = _fileNameFromUrl(vocoderUrl);
    final builtinModels = await getBuiltinModels();
    for (final model in builtinModels) {
      if (model.id == excludeModelId) continue;
      final url = model.vocoderUrl;
      if (url == null || url.isEmpty) continue;
      if (_fileNameFromUrl(url) != fileName) continue;
      if (await isModelDownloaded(model.id)) return true;
    }
    return false;
  }

  /// 获取模型文件大小（人类可读格式）
  String formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// 校验模型文件（基本校验）
  /// 
  /// 支持 GGUF 格式（llama.cpp）和 GGML 格式（whisper.cpp）
  Future<bool> validateModel(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) return false;

    // 检查文件大小（至少 10MB，whisper tiny 模型约 75MB）
    final stat = await file.stat();
    if (stat.size < 10 * 1024 * 1024) return false;

    // 检查文件魔数
    try {
      final raf = await file.open(mode: FileMode.read);
      final magic = await raf.read(4);
      await raf.close();

      if (magic.length == 4) {
        // GGUF 魔数: "GGUF" (0x47475546) - llama.cpp 模型
        if (magic[0] == 0x47 &&
            magic[1] == 0x47 &&
            magic[2] == 0x55 &&
            magic[3] == 0x46) {
          return true;
        }
        
        // GGML 魔数: "ggml" (0x67676D6C) - whisper.cpp 旧格式模型
        if (magic[0] == 0x67 &&
            magic[1] == 0x67 &&
            magic[2] == 0x6D &&
            magic[3] == 0x6C) {
          return true;
        }
        
        // whisper.cpp 模型的其他魔数变体
        // 有些 whisper 模型使用不同的魔数，这里放宽检查
        // 只要文件足够大且扩展名正确，就认为有效
        if (filePath.endsWith('.gguf') || filePath.endsWith('.bin')) {
          return true;
        }
      }
    } catch (e) {
      // 读取失败，但如果文件存在且足够大，仍然允许导入
      if (filePath.endsWith('.gguf') || filePath.endsWith('.bin')) {
        return true;
      }
    }

    return false;
  }

  /// 从文件名解析模型 ID
  String _parseModelId(String fileName) {
    // 移除扩展名（.gguf 或 .bin）
    var id = fileName;
    if (id.endsWith('.gguf')) {
      id = id.substring(0, id.length - 5);
    } else if (id.endsWith('.bin')) {
      id = id.substring(0, id.length - 4);
    }
    return id;
  }

  /// 获取模型文件名（保留原始扩展名）
  /// 
  /// [modelId] 模型 ID
  /// [originalFileName] 原始文件名（可选，用于保留原始扩展名）
  String _getModelFileName(String modelId, {String? originalFileName}) {
    // 如果已有扩展名，直接返回
    if (modelId.endsWith('.gguf') || modelId.endsWith('.bin')) {
      return modelId;
    }
    // 根据原始文件名决定扩展名
    if (originalFileName != null && originalFileName.endsWith('.bin')) {
      return '$modelId.bin';
    }
    // 默认使用 .gguf
    return '$modelId.gguf';
  }

  /// 导入模型文件
  ///
  /// 将外部模型文件拷贝到模型存储目录，并写入与本地模型结构对齐的完整元数据。
  /// 调用方应在调用前通过 UI 收集 `task / displayName / alias /
  /// inputModalities / outputModalities / capabilities`，并按需附带
  /// `mmprojPath / vocoderPath` 文件路径，这些字段会一起拷贝并持久化。
  ///
  /// [sourcePath] 主模型源文件路径
  /// [task] 任务类型
  /// [customName] 自定义模型 ID（可选，默认根据文件名推导）
  /// [displayName] 显示名（默认空字符串，回退到模型 ID）
  /// [alias] API 别名（默认空字符串，未填写时保持为空）
  /// [inputModalities] / [outputModalities] / [capabilities] 完整模型结构字段
  /// [mmprojSourcePath] 可选：VLM / 多模态嵌入 mmproj 源文件路径
  /// [vocoderSourcePath] 可选：TTS 模型的声码器源文件路径
  /// [onProgress] 拷贝进度回调 (0.0 - 1.0)，覆盖主模型 + 附加文件的总体进度
  Future<ImportResult> importModel({
    required String sourcePath,
    required ModelTask task,
    String? customName,
    String displayName = '',
    String alias = '',
    String description = '',
    String provider = ModelProvider.openai,
    List<Modality> inputModalities = const [Modality.text],
    List<Modality> outputModalities = const [Modality.text],
    ModelCapabilities capabilities = const ModelCapabilities(),
    String? mmprojSourcePath,
    String? vocoderSourcePath,
    void Function(double progress)? onProgress,
    void Function(String statusKey)? onStatus,
  }) async {
    final sourceFile = File(sourcePath);

    if (!await sourceFile.exists()) {
      return ImportResult(success: false, error: 'sourceFileNotExist'.tr);
    }

    // 验证模型文件格式（支持 GGUF 和 GGML）
    final isValid = await validateModel(sourcePath);
    if (!isValid) {
      return ImportResult(success: false, error: 'invalidModelFormat'.tr);
    }

    final modelsDir = await getModelsDirectory();

    final sourceFileName = path.basename(sourcePath);
    final modelId = customName ?? _parseModelId(sourceFileName);
    final targetFileName = _getModelFileName(modelId, originalFileName: sourceFileName);
    final targetPath = path.join(modelsDir, targetFileName);

    if (await File(targetPath).exists()) {
      return ImportResult(
        success: false,
        error: 'modelAlreadyExists'.trParams({'id': modelId}),
      );
    }

    // 估算总字节数（主 + mmproj + vocoder），用于跨文件计算综合进度
    final mainBytes = (await sourceFile.stat()).size;
    int mmprojBytes = 0;
    int vocoderBytes = 0;
    if (mmprojSourcePath != null && mmprojSourcePath.isNotEmpty) {
      mmprojBytes = (await File(mmprojSourcePath).stat()).size;
    }
    if (vocoderSourcePath != null && vocoderSourcePath.isNotEmpty) {
      vocoderBytes = (await File(vocoderSourcePath).stat()).size;
    }
    final totalAllBytes = mainBytes + mmprojBytes + vocoderBytes;
    int copiedTotal = 0;

    Future<bool> copyWithProgress(String src, String dst) async {
      final input = File(src).openRead();
      final output = File(dst).openWrite();
      try {
        await for (final chunk in input) {
          output.add(chunk);
          copiedTotal += chunk.length;
          if (totalAllBytes > 0) {
            onProgress?.call(copiedTotal / totalAllBytes);
          }
        }
        await output.close();
        return true;
      } catch (_) {
        try { await output.close(); } catch (_) {}
        try { final f = File(dst); if (await f.exists()) await f.delete(); } catch (_) {}
        rethrow;
      }
    }

    String? finalMmprojPath;
    String? finalVocoderPath;

    try {
      // 1. 主模型
      onStatus?.call('importingMainModel');
      await copyWithProgress(sourcePath, targetPath);

      // 2. mmproj（仅当显式提供）
      if (mmprojSourcePath != null && mmprojSourcePath.isNotEmpty) {
        onStatus?.call('importingProjectorFile');
        final mmprojTargetName = '$modelId-mmproj.gguf';
        final mmprojTargetPath = path.join(modelsDir, mmprojTargetName);
        if (await File(mmprojTargetPath).exists()) {
          // 清理已拷贝的主模型，避免遗留半成品
          await File(targetPath).delete();
          return ImportResult(
            success: false,
            error: 'projectorFileAlreadyExists'.tr,
          );
        }
        await copyWithProgress(mmprojSourcePath, mmprojTargetPath);
        finalMmprojPath = mmprojTargetPath;
      }

      // 3. vocoder（仅当显式提供）
      if (vocoderSourcePath != null && vocoderSourcePath.isNotEmpty) {
        onStatus?.call('importingVocoderFile');
        final vocoderTargetName = '$modelId-vocoder.gguf';
        final vocoderTargetPath = path.join(modelsDir, vocoderTargetName);
        if (await File(vocoderTargetPath).exists()) {
          await File(targetPath).delete();
          if (finalMmprojPath != null) {
            await File(finalMmprojPath).delete();
          }
          return ImportResult(
            success: false,
            error: 'vocoderFileAlreadyExists'.tr,
          );
        }
        await copyWithProgress(vocoderSourcePath, vocoderTargetPath);
        finalVocoderPath = vocoderTargetPath;
      }

      // 4. 持久化元数据
      await saveImportedModelMeta(
        modelId: modelId,
        task: task,
        filePath: targetPath,
        sizeBytes: mainBytes,
        displayName: displayName,
        alias: alias,
        description: description,
        provider: provider,
        inputModalities: inputModalities,
        outputModalities: outputModalities,
        capabilities: capabilities,
        mmprojPath: finalMmprojPath,
        vocoderPath: finalVocoderPath,
      );

      return ImportResult(
        success: true,
        filePath: targetPath,
        modelId: modelId,
        sizeBytes: mainBytes,
      );
    } catch (e) {
      try { final f = File(targetPath); if (await f.exists()) await f.delete(); } catch (_) {}
      if (finalMmprojPath != null) {
        try { final f = File(finalMmprojPath); if (await f.exists()) await f.delete(); } catch (_) {}
      }
      if (finalVocoderPath != null) {
        try { final f = File(finalVocoderPath); if (await f.exists()) await f.delete(); } catch (_) {}
      }
      return ImportResult(success: false, error: 'copyFileFailed'.trParams({'error': '$e'}));
    }
  }

  /// 保存导入模型的元数据（写入 Hive [HiveStorage.importedModelsBox]）
  Future<void> saveImportedModelMeta({
    required String modelId,
    required ModelTask task,
    required String filePath,
    required int sizeBytes,
    String displayName = '',
    String alias = '',
    String description = '',
    String provider = ModelProvider.openai,
    List<Modality> inputModalities = const [Modality.text],
    List<Modality> outputModalities = const [Modality.text],
    ModelCapabilities capabilities = const ModelCapabilities(),
    String? mmprojPath,
    String? vocoderPath,
  }) async {
    final box = HiveStorage.importedModelsBox;
    await box.put(
      modelId,
      ImportedModelRecord(
        modelId: modelId,
        task: task,
        filePath: filePath,
        sizeBytes: sizeBytes,
        importedAt: DateTime.now().toIso8601String(),
        displayName: displayName,
        alias: alias,
        description: description,
        provider: ModelProvider.normalize(provider),
        inputModalities: inputModalities,
        outputModalities: outputModalities,
        capabilities: capabilities,
        mmprojPath: mmprojPath,
        vocoderPath: vocoderPath,
      ),
    );
  }

  /// 获取所有导入模型的元数据
  Future<Map<String, ImportedModelMeta>> getImportedModelsMeta() async {
    try {
      final box = HiveStorage.importedModelsBox;
      final result = <String, ImportedModelMeta>{};
      for (final modelId in box.keys.cast<String>()) {
        final r = box.get(modelId);
        if (r == null) continue;
        result[modelId] = ImportedModelMeta(
          modelId: r.modelId,
          task: r.task,
          filePath: r.filePath,
          sizeBytes: r.sizeBytes,
          importedAt: DateTime.tryParse(r.importedAt ?? ''),
          displayName: r.displayName,
          alias: r.alias,
          description: r.description,
          provider: r.provider,
          inputModalities: r.inputModalities,
          outputModalities: r.outputModalities,
          capabilities: r.capabilities,
          mmprojPath: r.mmprojPath,
          vocoderPath: r.vocoderPath,
        );
      }
      return result;
    } catch (e) {
      _logger.severe('读取导入模型元数据失败', e);
      return {};
    }
  }

  /// 获取指定模型的上下文长度（--ctx-size），未设置时返回 null 表示使用默认值
  Future<int?> getModelContextSize(String modelId) async {
    return HiveStorage.modelContextSizesBox.get(modelId);
  }

  /// 获取所有模型的 ctx-size 配置
  Future<Map<String, int>> getAllModelContextSizes() async {
    final box = HiveStorage.modelContextSizesBox;
    final out = <String, int>{};
    for (final k in box.keys.cast<String>()) {
      final v = box.get(k);
      if (v != null) out[k] = v;
    }
    return out;
  }

  /// 设置指定模型的上下文长度（--ctx-size），启动时生效
  Future<void> setModelContextSize(String modelId, int contextSize) async {
    await HiveStorage.modelContextSizesBox.put(modelId, contextSize);
  }

  /// 删除导入模型的元数据
  Future<void> removeImportedModelMeta(String modelId) async {
    try {
      await HiveStorage.importedModelsBox.delete(modelId);
    } catch (e) {
      _logger.warning('删除导入模型元数据失败 $modelId: $e');
    }
  }

  // 任务类型到配置文件路径的映射
  static const Map<ModelTask, String> _taskFiles = {
    ModelTask.chat: 'assets/data/models/chat.json',
    ModelTask.embedding: 'assets/data/models/embedding.json',
    ModelTask.asr: 'assets/data/models/asr.json',
    ModelTask.tts: 'assets/data/models/tts.json',
    ModelTask.decision: 'assets/data/models/decision.json',
  };

  // 按任务缓存已加载的内置模型列表
  Map<ModelTask, List<ModelSource>>? _builtinModelsCacheByTask;
  
  // 合并后的所有模型缓存
  List<ModelSource>? _builtinModelsCache;
  
  /// 获取指定任务类型的内置模型列表
  ///
  /// 从对应的 assets/data/models/<task>.json 加载模型配置；首次加载后缓存。
  Future<List<ModelSource>> getBuiltinModelsByTask(ModelTask task) async {
    _builtinModelsCacheByTask ??= {};

    if (_builtinModelsCacheByTask!.containsKey(task)) {
      return _builtinModelsCacheByTask![task]!;
    }

    final filePath = _taskFiles[task];
    if (filePath == null) {
      _logger.warning('未知的任务类型: $task');
      return [];
    }

    try {
      final jsonString = await RuntimeEnv.loadAsset(filePath);
      final jsonData = json.decode(jsonString) as Map<String, dynamic>;
      final mirror = jsonData['mirror'] as String? ?? 'https://hf-mirror.com';
      final modelsJson = jsonData['models'] as List<dynamic>;
      final models = modelsJson
          .map((m) => ModelSource.fromJson(m as Map<String, dynamic>, mirror: mirror))
          .toList();
      _builtinModelsCacheByTask![task] = models;
      return models;
    } catch (e) {
      _logger.severe('加载 $task 任务类型内置模型失败', e);
      return [];
    }
  }

  /// 获取所有内置模型列表
  ///
  /// 合并加载所有任务类型的模型配置文件，首次加载后会缓存结果。
  Future<List<ModelSource>> getBuiltinModels() async {
    if (_builtinModelsCache != null) {
      return _builtinModelsCache!;
    }

    try {
      final allModels = <ModelSource>[];
      for (final task in _taskFiles.keys) {
        final models = await getBuiltinModelsByTask(task);
        allModels.addAll(models);
      }
      _builtinModelsCache = allModels;
      return allModels;
    } catch (e) {
      _logger.severe('加载内置模型失败', e);
      return [];
    }
  }

  /// 清除内置模型缓存（用于热重载或更新后刷新）
  void clearBuiltinModelsCache() {
    _builtinModelsCache = null;
    _builtinModelsCacheByTask = null;
  }

  /// 获取过滤和排序后的模型列表
  /// 
  /// 根据系统能力过滤不兼容的模型，并按推荐分数排序
  /// 
  /// 参数:
  ///   systemInfo: 系统信息（可选，为空时自动获取）
  /// 
  /// 返回: 过滤和排序后的 ModelSource 列表
  Future<List<ModelSource>> getFilteredAndSortedModels({
    SystemInfo? systemInfo,
  }) async {
    // 1. 获取系统信息
    systemInfo ??= await SystemInfoService.instance.getSystemInfo();
    final capability = SystemCapability.fromSystemInfo(systemInfo);
    
    // 2. 获取内置模型列表（异步）
    final allModels = await getBuiltinModels();
    
    // 3. 过滤：只保留内存足够的模型
    final filtered = allModels.where((m) => m.minRAMGB <= capability.ramGB).toList();
    
    // 4. 计算推荐分数并排序
    final scored = filtered.map((m) {
      final score = _calculateRecommendationScore(m, capability);
      return _ScoredModel(model: m, score: score);
    }).toList();
    
    // 按分数降序排序
    scored.sort((a, b) => b.score.compareTo(a.score));
    
    // 打印推荐分数日志（明细级：该方法被模型列表接口高频调用，避免 INFO 刷屏）
    _logger.fine('系统内存: ${capability.ramGB.toStringAsFixed(1)} GB, Backend: ${capability.backend.displayName}');
    _logger.fine('过滤后 ${scored.length}/${allModels.length} 个模型，按推荐分数排序:');
    for (int i = 0; i < scored.length; i++) {
      final s = scored[i];
      _logger.fine('  ${i + 1}. ${s.model.name} (${s.model.parameters}, ${s.model.quantization}): ${s.score.toStringAsFixed(1)} 分');
    }
    
    return scored.map((s) => s.model).toList();
  }

  /// 获取全量内置模型（不按系统内存过滤，不按评分排序）
  /// 
  /// 按模型类型分组后按名称排序，不依赖本机性能或评分
  Future<List<ModelSource>> getAllSortedModels() async {
    final allModels = await getBuiltinModels();

    // 按任务类型分组后按名称排序
    allModels.sort((a, b) {
      final typeCompare = a.task.index.compareTo(b.task.index);
      if (typeCompare != 0) return typeCompare;
      return a.name.compareTo(b.name);
    });

    _logger.fine('全量模型 ${allModels.length} 个，按类型和名称排序');

    return allModels;
  }

  /// 计算模型推荐分数
  /// 
  /// 评分原则：在能运行的前提下，性能越强的模型排在前面
  /// - 模型能力分（40分）：参数量越大越好
  /// - 量化质量分（25分）：量化精度越高越好
  /// - 内存安全分（20分）：有足够余量保证流畅运行
  /// - 加速支持分（15分）：Metal/CUDA 等硬件加速
  double _calculateRecommendationScore(ModelSource model, SystemCapability capability) {
    double score = 0;
    
    // 估算实际内存占用
    final estimatedRAM = MemoryEstimator.estimate(
      paramsB: model.paramsB,
      quantization: model.quantization,
    );
    final ramMargin = capability.ramGB - estimatedRAM;
    
    // 如果内存不足，直接返回低分
    if (ramMargin < 2.0) {
      return 10.0;
    }
    
    // 1. 模型能力分（40分）- 参数量越大越好，体现模型性能
    // 使用对数缩放，避免超大模型分数过高
    // 1.7B -> ~8分, 4B -> ~16分, 8B -> ~24分, 14B -> ~30分, 32B -> ~36分, 72B -> ~40分
    final paramsScore = (10 * math.log(1 + (model.paramsB).clamp(1, 100)) / math.ln2).clamp(0, 40);
    score += paramsScore;
    
    // 2. 量化质量分（25分）- 精度越高越好
    double quantScore = 0;
    switch (model.quantization) {
      case 'FP16':
      case 'FP32':
        quantScore = 25;
        break;
      case 'Q8_0':
        quantScore = 22;
        break;
      case 'Q6_K':
        quantScore = 18;
        break;
      case 'Q5_K_M':
      case 'Q5_K_S':
        quantScore = 15;
        break;
      case 'Q4_K_M':
        quantScore = 12;
        break;
      case 'Q4_K_S':
      case 'Q4_0':
      case 'Q4_1':
        quantScore = 10;
        break;
      case 'Q3_K_M':
      case 'Q3_K_S':
        quantScore = 6;
        break;
      case 'Q2_K':
        quantScore = 3;
        break;
      default:
        quantScore = 10;
    }
    score += quantScore;
    
    // 3. 内存安全分（20分）- 有足够余量即可
    // 余量 >= 30% 满分，余量越少分数越低
    final ramMarginRatio = ramMargin / capability.ramGB;
    double ramScore = 0;
    if (ramMarginRatio >= 0.3) {
      ramScore = 20;
    } else if (ramMarginRatio >= 0.2) {
      ramScore = 16;
    } else if (ramMarginRatio >= 0.1) {
      ramScore = 12;
    } else if (ramMarginRatio >= 0.05) {
      ramScore = 8;
    } else {
      ramScore = 4;
    }
    score += ramScore;
    
    // 4. 加速支持分（15分）
    double accelScore = 0;
    if (capability.backend == Backend.metal) {
      accelScore = 15; // Metal 加速（Apple Silicon）
    } else if (capability.backend == Backend.cuda) {
      accelScore = 15; // CUDA 加速
    } else if (capability.hasSIMD) {
      accelScore = 8; // SIMD 加速
    } else {
      accelScore = 3; // 纯 CPU
    }
    score += accelScore;
    
    return score;
  }

}

/// 带分数的模型（内部使用）
class _ScoredModel {
  final ModelSource model;
  final double score;
  
  _ScoredModel({required this.model, required this.score});
}

/// 本地模型信息
class LocalModelInfo {
  final String filePath;
  final String fileName;
  final int sizeBytes;
  final DateTime modifiedTime;
  final String modelId;

  const LocalModelInfo({
    required this.filePath,
    required this.fileName,
    required this.sizeBytes,
    required this.modifiedTime,
    required this.modelId,
  });

  String get sizeDisplay {
    return ModelRepository.instance.formatFileSize(sizeBytes);
  }
}

/// 下载结果
class DownloadResult {
  final bool success;
  final String? error;
  final String? filePath;
  final int? sizeBytes;
  final bool cancelled;  // 是否被用户取消

  const DownloadResult({
    required this.success,
    this.error,
    this.filePath,
    this.sizeBytes,
    this.cancelled = false,
  });
}

/// 导入结果
class ImportResult {
  final bool success;
  final String? error;
  final String? filePath;
  final String? modelId;
  final int? sizeBytes;

  const ImportResult({
    required this.success,
    this.error,
    this.filePath,
    this.modelId,
    this.sizeBytes,
  });
}

/// 导入模型元数据
///
/// 字段镜像 [ImportedModelRecord]，所有附加配置项（input/output 模态、
/// 能力、displayName/alias、mmproj/vocoder 文件路径）一并保留，
/// 便于 [ModelInfo] 在重新加载时还原完整结构。
class ImportedModelMeta {
  final String modelId;
  final ModelTask task;
  final String filePath;
  final int sizeBytes;
  final DateTime? importedAt;
  final String displayName;
  final String alias;
  final String description;
  final String provider;
  final List<Modality> inputModalities;
  final List<Modality> outputModalities;
  final ModelCapabilities capabilities;
  final String? mmprojPath;
  final String? vocoderPath;

  const ImportedModelMeta({
    required this.modelId,
    required this.task,
    required this.filePath,
    required this.sizeBytes,
    this.importedAt,
    this.displayName = '',
    this.alias = '',
    this.description = '',
    this.provider = ModelProvider.openai,
    this.inputModalities = const [Modality.text],
    this.outputModalities = const [Modality.text],
    this.capabilities = const ModelCapabilities(),
    this.mmprojPath,
    this.vocoderPath,
  });
}

/// 持久化的下载状态（用于进程重启后恢复）
class PersistedDownloadState {
  final String modelId;
  final String downloadUrl;
  final double progress;
  final int downloadedBytes;
  final int totalBytes;
  final String? mmprojUrl;
  final double? modelSizeGB;
  final double? mmprojSizeGB;

  const PersistedDownloadState({
    required this.modelId,
    required this.downloadUrl,
    required this.progress,
    required this.downloadedBytes,
    required this.totalBytes,
    this.mmprojUrl,
    this.modelSizeGB,
    this.mmprojSizeGB,
  });
}

/// 模型下载源
class ModelSource {
  final String id;
  final String name;
  final String description;
  final String descriptionZh;
  final String parameters;
  final String quantization;
  final double sizeGB;
  final String downloadUrl;
  final String? repoId;

  final double paramsB;     // 参数量（B）
  final double minRAMGB;    // 最小运行内存

  /// 模型任务类型（取代旧的 `type` 字段）
  final ModelTask task;

  /// 提供方（如 Alibaba / OpenAI / Meta），可空字符串
  final String provider;

  /// 输入模态
  final List<Modality> inputModalities;

  /// 输出模态
  final List<Modality> outputModalities;

  /// 模型能力（vision / tool_call / stream）
  final ModelCapabilities capabilities;

  /// 上下文长度（来自 JSON `context_size`），默认 4096
  final int contextSize;

  /// 单次最大输出 token 数的上限（来自 JSON `max_output_tokens`），暂不支持用户修改。
  ///
  /// 只有 chat 模型才会配置：可手工改成模型官方的最大生成长度，对外值是它与
  /// 按当前上下文推算的默认值的较小者（见 `localMaxOutputTokens`）。
  /// embedding / asr / tts / decision 不生成文本，不配置、不对外返回；
  /// 未配置为 null，不再默认等于 [contextSize]。
  final int? maxOutputTokens;

  // VLM 模型的多模态投影器（mmproj）
  final String? mmprojUrl;
  final double? mmprojSizeGB;

  // TTS 模型的声码器（vocoder）
  final String? vocoderUrl;
  final double? vocoderSizeGB;

  const ModelSource({
    required this.id,
    required this.name,
    required this.description,
    required this.descriptionZh,
    required this.parameters,
    required this.quantization,
    required this.sizeGB,
    required this.downloadUrl,
    this.repoId,
    required this.paramsB,
    required this.minRAMGB,
    this.task = ModelTask.chat,
    this.provider = '',
    this.inputModalities = const [Modality.text],
    this.outputModalities = const [Modality.text],
    this.capabilities = const ModelCapabilities(),
    this.contextSize = 4096,
    this.maxOutputTokens,
    this.mmprojUrl,
    this.mmprojSizeGB,
    this.vocoderUrl,
    this.vocoderSizeGB,
  });

  /// 是否需要 mmproj 文件（VLM 模型）
  bool get needsMmproj => mmprojUrl != null && mmprojUrl!.isNotEmpty;

  /// 是否需要 vocoder 文件（TTS 模型）
  bool get needsVocoder => vocoderUrl != null && vocoderUrl!.isNotEmpty;

  /// 总下载大小（主模型 + mmproj + vocoder）
  double get totalSizeGB => sizeGB + (mmprojSizeGB ?? 0) + (vocoderSizeGB ?? 0);

  /// 从 JSON 创建 ModelSource
  factory ModelSource.fromJson(Map<String, dynamic> json, {String? mirror}) {
    String downloadUrl = json['downloadUrl'] as String;
    if (mirror != null) {
      downloadUrl = downloadUrl.replaceAll('{mirror}', mirror);
    }

    String? mmprojUrl = json['mmprojUrl'] as String?;
    if (mmprojUrl != null && mirror != null) {
      mmprojUrl = mmprojUrl.replaceAll('{mirror}', mirror);
    }

    String? vocoderUrl = json['vocoderUrl'] as String?;
    if (vocoderUrl != null && mirror != null) {
      vocoderUrl = vocoderUrl.replaceAll('{mirror}', mirror);
    }

    // 旧版本 schema 把视觉能力放在 `capabilities.vision`，新版本通过
    // input modalities 里是否含 image 表达。这里在解析时合并：任一来源声明
    // vision，都补一个 Modality.image 到输入侧，保持与新模型语义一致。
    final capabilitiesJson = json['capabilities'] as Map<String, dynamic>?;
    final legacyVision = ModelCapabilities.readLegacyVision(capabilitiesJson);
    final inputs = _parseModalities(json['input'] as List<dynamic>?);
    final mergedInputs = legacyVision && !inputs.contains(Modality.image)
        ? [...inputs, Modality.image]
        : inputs;

    final contextSize = (json['context_size'] as num?)?.toInt() ?? 4096;

    return ModelSource(
      id: json['id'] as String,
      name: json['name'] as String,
      description: json['description'] as String,
      descriptionZh: json['descriptionZh'] as String? ?? json['description'] as String,
      parameters: json['parameters'] as String,
      quantization: json['quantization'] as String,
      sizeGB: (json['sizeGB'] as num).toDouble(),
      downloadUrl: downloadUrl,
      repoId: json['repoId'] as String?,
      paramsB: (json['paramsB'] as num).toDouble(),
      minRAMGB: (json['minRAMGB'] as num).toDouble(),
      task: _parseTask(json['task'] as String? ?? json['type'] as String?),
      provider: json['provider'] as String? ?? '',
      inputModalities: mergedInputs,
      outputModalities: _parseModalities(json['output'] as List<dynamic>?),
      capabilities: ModelCapabilities.fromJson(capabilitiesJson),
      contextSize: contextSize,
      maxOutputTokens: (json['max_output_tokens'] as num?)?.toInt(),
      mmprojUrl: mmprojUrl,
      mmprojSizeGB: (json['mmprojSizeGB'] as num?)?.toDouble(),
      vocoderUrl: vocoderUrl,
      vocoderSizeGB: (json['vocoderSizeGB'] as num?)?.toDouble(),
    );
  }

  /// 解析任务类型字符串（兼容旧 ModelTask 字符串）
  static ModelTask _parseTask(String? taskStr) {
    if (taskStr == null) return ModelTask.chat;
    switch (taskStr) {
      case 'chat':
        return ModelTask.chat;
      case 'embedding':
      case 'rerank':
        return ModelTask.embedding;
      case 'asr':
      case 'audioTextToText':
        return ModelTask.asr;
      case 'tts':
      case 'textToSpeech':
        return ModelTask.tts;
      case 'decision':
      case 'systemone':
        return ModelTask.decision;
      case 'textGeneration':
      case 'imageTextToText':
      case 'completion':
      case 'image_understanding':
      case 'image_generation':
      case 'video_generation':
        return ModelTask.chat;
      default:
        return ModelTask.chat;
    }
  }

  /// 解析模态列表
  static List<Modality> _parseModalities(List<dynamic>? list) {
    if (list == null || list.isEmpty) return const [Modality.text];
    return list
        .map((e) => Modality.fromString(e as String?))
        .whereType<Modality>()
        .toList();
  }

  String get sizeDisplay => '${sizeGB.toStringAsFixed(1)} GB';
  
  /// 估算运行时内存占用（GB）
  double get estimatedRAM => MemoryEstimator.estimate(
    paramsB: paramsB,
    quantization: quantization,
  );
  
  /// 模型别名（用于 API）
  /// 从 id 中提取，去除量化后缀（如 -q4_k_m, -q8_0, _q4_k_m, _q8_0 等）
  String get alias {
    // 匹配常见的量化后缀模式
    final quantPatterns = [
      RegExp(r'[-_](q[0-9]+_[0-9a-z_]+)$', caseSensitive: false),  // -q4_k_m, _q8_0
      RegExp(r'[-_](q[0-9]+)$', caseSensitive: false),              // -q4, _q8
      RegExp(r'[-_](fp16|fp32|f16|f32)$', caseSensitive: false),   // -fp16, _f16
      RegExp(r'[-_](gguf)$', caseSensitive: false),                 // -gguf
    ];
    
    String result = id;
    for (final pattern in quantPatterns) {
      result = result.replaceAll(pattern, '');
    }
    return result;
  }
  
  /// 显示名称（界面显示用）
  String get displayName => alias;
}

/// 目录不可访问异常
class DirectoryNotAccessibleException implements Exception {
  final String directoryPath;
  
  const DirectoryNotAccessibleException(this.directoryPath);
  
  @override
  String toString() => 'DirectoryNotAccessibleException: $directoryPath is not accessible';
}
