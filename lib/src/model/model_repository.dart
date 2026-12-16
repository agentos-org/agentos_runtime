import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;

import 'compatibility/compatibility_evaluator.dart';
import 'compatibility/memory_estimator.dart';
import 'model_mirrors.dart';
import 'model_provider.dart';
import '../host/runtime_host.dart';
import '../i18n/runtime_i18n.dart';
import '../storage/hive_storage.dart';
import '../storage/model_records.dart';
import '../system/system_capability.dart';
import '../system/system_info_service.dart';
import '../logging/app_logger.dart';

/// Model task type enum (replaces the old ModelTask)
///
/// Describes the "task" a model performs rather than the "input/output format":
/// - chat: conversation (including plain-text and multimodal vision chat; the vision capability is distinguished by [ModelCapabilities.vision])
/// - embedding: vector embedding
/// - asr: speech recognition (Audio -> Text)
/// - tts: speech synthesis (Text -> Audio)
/// - decision: decision model (llama.cpp `/v1/systemone`, one forward pass returns the probability of a typed question)
///
/// Each task has a preferred port that is tried first at startup; if it is occupied, the OS assigns an available port at random.
enum ModelTask {
  chat('Chat', '对话', 52100),
  embedding('Embedding', '向量嵌入', 52200),
  asr('ASR', '语音识别', 52300),
  tts('TTS', '语音合成', 52400),
  decision('Decision', '决策', 52500),
  image('Image Generation', '图像生成', 0),
  video('Video Generation', '视频生成', 0),
  music('Music Generation', '音乐生成', 0),
  realtime('Realtime', '实时', 0);

  final String displayName;
  final String displayNameCN;

  /// Preferred local service port. A zero value means no reserved port.
  final int preferredPort;

  const ModelTask(this.displayName, this.displayNameCN, this.preferredPort);

  Modality? get mediaOutput => switch (this) {
    ModelTask.image => Modality.image,
    ModelTask.video => Modality.video,
    ModelTask.music => Modality.audio,
    _ => null,
  };

  bool get isMediaGeneration => mediaOutput != null;

  bool get supportsLocalModel => !isMediaGeneration && this != realtime;

  /// Return the localized task name according to the current locale
  String get localizedDisplayName {
    switch (this) {
      case ModelTask.chat:
        return 'modelTaskChat'.tr;
      case ModelTask.realtime:
        return 'modelTaskRealtime'.tr;
      case ModelTask.embedding:
        return 'modelTaskEmbedding'.tr;
      case ModelTask.asr:
        return 'modelTaskAsr'.tr;
      case ModelTask.tts:
        return 'modelTaskTts'.tr;
      case ModelTask.decision:
        return 'modelTaskDecision'.tr;
      case ModelTask.image:
        return 'modelTaskImage'.tr;
      case ModelTask.video:
        return 'modelTaskVideo'.tr;
      case ModelTask.music:
        return 'modelTaskMusic'.tr;
    }
  }
}

/// Data modality enum (the data type of the input/output side)
enum Modality {
  text('text', '文本'),
  image('image', '图像'),
  audio('audio', '音频'),
  video('video', '视频'),

  /// Decision output ("decisions" in `architecture.output_modalities` of llama.cpp `/v1/models`)
  decisions('decisions', '决策');

  final String value;
  final String displayNameCN;

  const Modality(this.value, this.displayNameCN);

  /// Return the localized modality name according to the current locale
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

  /// Parse from a string (compatible with enum.name and an explicit value)
  static Modality? fromString(String? s) {
    if (s == null) return null;
    for (final m in values) {
      if (m.value == s || m.name == s) return m;
    }
    return null;
  }
}

/// Model capability description
///
/// Describes the capability flags under the chat task that are orthogonal to the IO shape (tool calling, streaming output, deep thinking, etc.).
///
/// Note: the vision capability is **not here** - it is expressed by whether [Modality.image] (and in the future
/// [Modality.video]) appears in `inputModalities`; see the
/// `ModelInfo.hasVision` getter. This avoids duplicating the semantics of `inputModalities`.
class ModelCapabilities {
  /// Whether streaming output is supported
  final bool stream;

  /// Whether tool calling (function calling) is supported
  final bool toolCall;

  /// Whether deep thinking / reasoning is supported (reasoning, corresponding to `deepThink` of the remote DTO)
  ///
  /// On by default: the UI and persistence both take "the model supports deep thinking" as the baseline,
  /// and it is only turned off when JSON / DTO / the user explicitly declares `false`.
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

  /// Old JSON may still contain a `vision` field; this method is used to backfill it into
  /// `inputModalities` (used together with [ModelSource.fromJson] /
  /// [ModelInfo.fromRemoteJson]).
  static bool readLegacyVision(Map<String, dynamic>? json) {
    if (json == null) return false;
    return json['vision'] as bool? ?? false;
  }
}

/// Download state enum
enum DownloadState {
  idle,        // Idle / not started
  downloading, // Downloading
  paused,      // Paused
  completed,   // Completed
  failed,      // Failed
  cancelled,   // Cancelled
}

/// Download task class
/// Manages the download of a single model file, supporting pause, resume and cancel
///
/// Transient network failures (DNS lookup / connection errors, TLS handshake errors, timeouts, a connection that
/// stalls or drops mid-body, HTTP 429 / 5xx) are retried automatically with increasing delays. Every retry continues
/// from the `.download` temporary file with a Range request, so nothing is downloaded twice. Permanent failures
/// (such as HTTP 404 / 403 or a full disk) fail right away.
///
/// A file may be offered by several sources ([downloadUrl] plus [fallbackUrls]). A source is given up when its retry
/// budget is used up without meaningful progress, or on a permanent error of that source; the task then continues the
/// same temporary file from the next source (wrapping around). The download only fails when every source failed one
/// after another, and the error names all of them. See [ModelMirrors] for how the alternatives are derived.
class DownloadTask {
  /// Delays before the successive automatic retries of one source; its length is the maximum number of consecutive
  /// retries on that source.
  ///
  /// The counter is refilled once an attempt moves [meaningfulProgressBytes], so a long download survives many
  /// separated hiccups, while a source that stays down is given up after about 17 seconds (three retries).
  static const List<Duration> defaultRetryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
  ];

  /// Longest wait for the response headers or for the next chunk of data before the attempt counts as stalled
  static const Duration defaultStallTimeout = Duration(seconds: 60);

  /// Bytes one attempt must deliver before the failure counters are reset.
  ///
  /// Resetting on the very first chunk would let a source that sends a few kilobytes and then drops the connection
  /// restart its budget forever, so such a source would never be failed over. 256 KiB is a few seconds of data on
  /// even a slow link, yet far above what a source that is merely hiccuping delivers before it drops.
  static const int defaultMeaningfulProgressBytes = 256 * 1024;

  final String modelId;

  /// Primary source of the file (the first entry of the source list)
  final String downloadUrl;
  final String filePath;
  final String tempPath;

  final List<Duration> _retryDelays;
  final Duration _stallTimeout;
  final int _meaningfulProgressBytes;

  /// All sources in priority order: [downloadUrl] first, then the distinct fallback URLs
  final List<String> _sources;

  /// Index into [_sources] of the source in use; kept across pause / resume so a working source stays in use
  int _sourceIndex = 0;

  /// Number of sources that failed one after another without meaningful progress
  int _failedSources = 0;

  /// Last failure message of each source index, reported when every source failed
  final Map<int, String> _sourceErrors = {};

  /// Bytes received by the current attempt
  int _attemptBytes = 0;

  DownloadState _state = DownloadState.idle;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  String? _error;

  /// Number of consecutive automatic retries used so far on the current source
  int _retryCount = 0;

  /// Identifies the current chain of attempts. [start] bumps it, so a delayed retry or a late callback that belongs
  /// to an older chain (the task was paused and restarted in the meantime) can tell it has been superseded.
  int _generation = 0;

  HttpClient? _httpClient;
  IOSink? _fileSink;
  StreamSubscription? _subscription;
  Completer<DownloadResult>? _completer;
  
  // Callbacks
  void Function(double progress)? onProgress;
  void Function(String status)? onStatus;
  void Function(DownloadState state)? onStateChanged;
  
  /// [fallbackUrls] are other sources of the same file, tried in order when [downloadUrl] keeps failing;
  /// [initialSourceIndex] picks the source to begin with (an index into `[downloadUrl, ...fallbackUrls]`, so a model
  /// made of several files can start its next file on the source that just worked).
  ///
  /// [retryDelays] / [stallTimeout] / [meaningfulProgressBytes] override the defaults (mainly for tests).
  DownloadTask({
    required this.modelId,
    required this.downloadUrl,
    List<String> fallbackUrls = const [],
    int initialSourceIndex = 0,
    required this.filePath,
    List<Duration>? retryDelays,
    Duration? stallTimeout,
    int? meaningfulProgressBytes,
  })  : tempPath = '$filePath.download',
        _retryDelays = retryDelays ?? defaultRetryDelays,
        _stallTimeout = stallTimeout ?? defaultStallTimeout,
        _meaningfulProgressBytes =
            meaningfulProgressBytes ?? defaultMeaningfulProgressBytes,
        _sources = <String>{downloadUrl, ...fallbackUrls}.toList(growable: false) {
    _sourceIndex = initialSourceIndex.clamp(0, _sources.length - 1);
  }

  /// Index of the source in use (0 is the primary [downloadUrl])
  int get sourceIndex => _sourceIndex;

  /// URL of the source in use
  String get currentUrl => _sources[_sourceIndex];

  /// Host of the source in use (what a status text or a log line should name)
  String get currentHost => _hostOf(_sources[_sourceIndex]);

  /// Number of sources this task can use
  int get sourceCount => _sources.length;
  
  /// Current state
  DownloadState get state => _state;
  
  /// Number of bytes downloaded
  int get downloadedBytes => _downloadedBytes;
  
  /// Total number of bytes
  int get totalBytes => _totalBytes;
  
  /// Download progress (0.0 - 1.0)
  double get progress => _totalBytes > 0 ? _downloadedBytes / _totalBytes : 0.0;
  
  /// Error message
  String? get error => _error;
  
  /// Whether it can be paused
  bool get canPause => _state == DownloadState.downloading;
  
  /// Whether it can be resumed
  bool get canResume => _state == DownloadState.paused;
  
  /// Whether it can be cancelled
  bool get canCancel => _state == DownloadState.downloading || _state == DownloadState.paused;
  
  void _setState(DownloadState newState) {
    _state = newState;
    onStateChanged?.call(newState);
  }
  
  /// Start the download
  Future<DownloadResult> start() async {
    if (_state == DownloadState.downloading) {
      return DownloadResult(success: false, error: 'downloadAlreadyInProgress'.tr);
    }
    
    _completer = Completer<DownloadResult>();
    _error = null;
    _retryCount = 0;
    _failedSources = 0;
    _sourceErrors.clear();
    final generation = ++_generation;
    
    _setState(DownloadState.downloading);
    onStatus?.call('connectingServer'.tr);
    
    await _attempt(generation);
    
    return _completer!.future;
  }

  /// Whether [e] is a short-lived network problem that is worth retrying
  static bool _isTransientError(Object e) {
    if (e is SocketException || e is TlsException || e is TimeoutException) {
      return true;
    }
    // HttpException covers "connection closed before full header / while receiving data"; a redirect loop or an
    // exceeded redirect limit will not fix itself
    if (e is HttpException) return !e.message.contains('Redirect');
    return false;
  }

  /// Whether [e] says this source cannot be reached securely: a TLS handshake or certificate failure
  ///
  /// It comes from the path to that host (a blocked or intercepted CDN, an untrusted certificate chain, a wrong
  /// system clock) and repeats until something outside the app changes, so waiting and retrying the same source only
  /// wastes time when another source is available.
  static bool _isSourceLevelError(Object e) => e is TlsException;

  /// Whether the response is a web page (never the case for a model file)
  static bool _isHtmlResponse(HttpClientResponse response) {
    try {
      return response.headers.contentType?.mimeType == 'text/html';
    } catch (_) {
      // An unparsable Content-Type header is not a reason to reject the download
      return false;
    }
  }

  /// Host name of a source URL, used in status texts and error messages
  static String _hostOf(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? url : host;
  }

  /// Run one download attempt: connect, then stream the body into the temporary file
  ///
  /// Returns once the attempt has been set up (the body keeps streaming in the background). The final outcome is
  /// delivered through [_completer]; failures go through [_onAttemptFailed], which decides whether to retry.
  Future<void> _attempt(int generation) async {
    try {
      _attemptBytes = 0;

      // Check whether a partially downloaded file exists (resumable download)
      final tempFile = File(tempPath);
      if (await tempFile.exists()) {
        final stat = await tempFile.stat();
        _downloadedBytes = stat.size;
      } else {
        _downloadedBytes = 0;
      }
      
      _httpClient = HttpClient();
      _httpClient!.connectionTimeout = const Duration(seconds: 30);
      _httpClient!.userAgent = 'AgentOS-Desktop/1.0 (Flutter)';
      
      final request = await _httpClient!.getUrl(Uri.parse(_sources[_sourceIndex]));
      request.headers.set('Accept', '*/*');
      request.followRedirects = true;
      request.maxRedirects = 5;
      
      // Resumable download: set the Range header
      if (_downloadedBytes > 0) {
        request.headers.set('Range', 'bytes=$_downloadedBytes-');
        onStatus?.call('resumingDownload'.tr);
      }
      
      final response = await request.close().timeout(_stallTimeout);
      
      // Paused / cancelled / restarted while connecting: drop this connection and leave the state alone
      if (generation != _generation || _state != DownloadState.downloading) {
        try {
          (await response.detachSocket()).destroy();
        } catch (_) {}
        return;
      }
      
      // A mirror may answer with a web page (notice, interstitial, error page) and a success status. A model file is
      // never HTML, and writing the page into the temporary file would corrupt the model.
      if ((response.statusCode == 200 || response.statusCode == 206) &&
          _isHtmlResponse(response)) {
        try {
          (await response.detachSocket()).destroy();
        } catch (_) {}
        await _onAttemptFailed(
          generation,
          'downloadFailedError'.trParams({
            'error': 'the server returned a web page instead of the file',
          }),
          transient: false,
        );
        return;
      }

      // Check the response status
      if (response.statusCode == 200) {
        // Full download
        _totalBytes = response.contentLength;
        _downloadedBytes = 0; // The server does not support resuming, start over
        _fileSink = tempFile.openWrite(mode: FileMode.write);
      } else if (response.statusCode == 206) {
        // Partial content (resume succeeded)
        final contentRange = response.headers.value('content-range');
        if (contentRange != null) {
          // Format: bytes start-end/total
          final match = RegExp(r'bytes \d+-\d+/(\d+)').firstMatch(contentRange);
          if (match != null) {
            final total = int.parse(match.group(1)!);
            // The partial file came from a source that reported another size: this source serves another revision
            // of the file, and its bytes cannot continue the partial file
            if (_totalBytes > 0 && total != _totalBytes) {
              try {
                (await response.detachSocket()).destroy();
              } catch (_) {}
              await _onAttemptFailed(
                generation,
                'downloadFailedError'.trParams({
                  'error':
                      'file size differs between sources (expected $_totalBytes bytes, this source has $total bytes)',
                }),
                transient: false,
              );
              return;
            }
            _totalBytes = total;
          }
        }
        _fileSink = tempFile.openWrite(mode: FileMode.append);
      } else {
        final code = response.statusCode;
        // The body of an error response is not needed: drop the connection instead of reading it
        try {
          (await response.detachSocket()).destroy();
        } catch (_) {}
        await _onAttemptFailed(
          generation,
          'httpError'.trParams({'code': '$code'}),
          // Rate limiting and server-side errors are usually short-lived; 4xx such as 404 / 403 will not fix themselves
          transient: code == 429 || code >= 500,
        );
        return;
      }
      
      onStatus?.call('downloadingDots'.tr);
      
      // A connection that delivers no data for [_stallTimeout] becomes a transient error, so it gets retried
      // instead of hanging forever
      final body = response.timeout(_stallTimeout, onTimeout: (sink) {
        sink.addError(
          TimeoutException('No data received for ${_stallTimeout.inSeconds}s'),
        );
        sink.close();
      });
      
      // Listen to the data stream
      _subscription = body.listen(
        (chunk) {
          if (generation != _generation || _state != DownloadState.downloading) return;
          
          _fileSink?.add(chunk);
          _downloadedBytes += chunk.length;
          _attemptBytes += chunk.length;
          // Real progress was made: only failures without it count towards the retry limit and towards giving up on
          // a source (a trickle of a few bytes before every drop does not)
          if (_attemptBytes >= _meaningfulProgressBytes) {
            _retryCount = 0;
            _failedSources = 0;
          }
          
          if (_totalBytes > 0) {
            onProgress?.call(progress);
          }
        },
        onDone: () async {
          // Belongs to an older chain: the newer attempt owns the sink and the client now
          if (generation != _generation) return;
          
          await _fileSink?.close();
          _fileSink = null;
          _httpClient?.close();
          _httpClient = null;
          
          if (_state != DownloadState.downloading) return;
          
          // The connection ended before all bytes arrived. Finishing now would turn a truncated file into the
          // model, so continue it with a Range request instead.
          if (_totalBytes > 0 && _downloadedBytes < _totalBytes) {
            await _onAttemptFailed(
              generation,
              'downloadFailedError'.trParams({
                'error':
                    'connection closed after $_downloadedBytes of $_totalBytes bytes',
              }),
              transient: true,
            );
            return;
          }
          
          // Download finished, rename the file
          await _finishDownload();
        },
        onError: (Object e) {
          unawaited(_onAttemptFailed(
            generation,
            'downloadFailedError'.trParams({'error': '$e'}),
            transient: _isTransientError(e),
            preferNextSource: _isSourceLevelError(e),
          ));
        },
        cancelOnError: true,
      );
      
    } catch (e) {
      await _onAttemptFailed(
        generation,
        'downloadFailedError'.trParams({'error': '$e'}),
        transient: _isTransientError(e),
        preferNextSource: _isSourceLevelError(e),
      );
    }
  }

  /// Handle a failed attempt
  ///
  /// 1. A transient failure with retries left on the current source: retry it after a delay.
  /// 2. Otherwise the current source is given up (retry budget used up, or a permanent error of that source): continue
  ///    the same temporary file from the next source, wrapping around, as long as some source has not yet failed in
  ///    this round.
  /// 3. Only when every source failed one after another does the task fail.
  ///
  /// [message] describes this failure; it becomes (part of) the error reported when the task finally gives up.
  /// With [preferNextSource] (a failure of the path to the source, see [_isSourceLevelError]) step 1 is skipped when
  /// another source exists; a task with a single source still retries it.
  Future<void> _onAttemptFailed(
    int generation,
    String message, {
    required bool transient,
    bool preferNextSource = false,
  }) async {
    // A newer start() or a pause() / cancel() took over: whatever this attempt reports is obsolete
    if (generation != _generation || _state != DownloadState.downloading) return;
    
    await _cleanup();

    _sourceErrors[_sourceIndex] = message;
    
    final retrySameSource = transient &&
        _retryCount < _retryDelays.length &&
        !(preferNextSource && _sources.length > 1);
    if (retrySameSource) {
      final delay = _retryDelays[_retryCount];
      _retryCount++;
      onStatus?.call('downloadRetrying'.trParams({
        'seconds': '${delay.inSeconds}',
        'current': '$_retryCount',
        'max': '${_retryDelays.length}',
      }));
      
      await Future.delayed(delay);
      // Paused, cancelled or restarted while waiting: the retry is no longer wanted
      if (generation != _generation || _state != DownloadState.downloading) return;
      
      await _attempt(generation);
      return;
    }

    // The current source is exhausted
    _failedSources++;
    if (_failedSources < _sources.length) {
      final failedHost = _hostOf(_sources[_sourceIndex]);
      _sourceIndex = (_sourceIndex + 1) % _sources.length;
      _retryCount = 0;
      final nextHost = _hostOf(_sources[_sourceIndex]);
      ModelRepository._logger.warning(
        '模型 $modelId 下载源 $failedHost 不可用 ($message)，切换到备用源 $nextHost '
        '(${_sourceIndex + 1}/${_sources.length})，已下载 $_downloadedBytes 字节',
      );
      onStatus?.call('downloadSwitchingSource'.trParams({
        'host': nextHost,
        'current': '${_sourceIndex + 1}',
        'total': '${_sources.length}',
      }));

      await _attempt(generation);
      return;
    }

    _setState(DownloadState.failed);
    _error = _sources.length == 1
        ? message
        : 'downloadAllSourcesFailed'.trParams({
            'sources': _sources.map(_hostOf).join(', '),
            'error': message,
          });
    ModelRepository._logger.severe(
      '模型 $modelId 所有下载源均失败: '
      '${[for (final e in _sourceErrors.entries) '${_hostOf(_sources[e.key])}: ${e.value}'].join(' | ')}',
    );
    if (!_completer!.isCompleted) {
      _completer!.complete(DownloadResult(success: false, error: _error));
    }
  }
  
  /// Pause the download
  Future<void> pause() async {
    if (_state != DownloadState.downloading) return;
    
    _setState(DownloadState.paused);
    onStatus?.call('downloadPaused'.tr);
    
    // Pause the subscription without closing the connection, keeping the downloaded data
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.flush();
    await _fileSink?.close();
    _fileSink = null;
    
    _httpClient?.close();
    _httpClient = null;
  }
  
  /// Resume the download
  Future<DownloadResult> resume() async {
    if (_state != DownloadState.paused) {
      return DownloadResult(success: false, error: 'downloadResumeNotSupported'.tr);
    }
    
    // Restart the download (resumes automatically)
    return start();
  }
  
  /// Cancel the download and delete the file
  Future<void> cancel() async {
    if (_state != DownloadState.downloading && _state != DownloadState.paused) {
      return;
    }
    
    _setState(DownloadState.cancelled);
    onStatus?.call('downloadCancelled'.tr);
    
    // Stop the download
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.close();
    _fileSink = null;
    
    _httpClient?.close();
    _httpClient = null;
    
    // Delete the temporary file
    try {
      final tempFile = File(tempPath);
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
    } catch (_) {}
    
    // Complete the Future
    if (_completer != null && !_completer!.isCompleted) {
      _completer!.complete(DownloadResult(
        success: false,
        error: 'downloadCancelled'.tr,
        cancelled: true,
      ));
    }
  }
  
  /// Finish the download and rename the temporary file
  Future<void> _finishDownload() async {
    onStatus?.call('savingFile'.tr);
    
    try {
      final tempFile = File(tempPath);
      final targetFile = File(filePath);
      
      // If the target file already exists, delete it first
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      
      // Try to rename; if that fails, copy and then delete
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
  
  /// Clean up resources
  Future<void> _cleanup() async {
    await _subscription?.cancel();
    _subscription = null;
    
    await _fileSink?.close();
    _fileSink = null;
    
    // Abort the connection instead of waiting for it: a failed / stalled attempt must not block the retry
    _httpClient?.close(force: true);
    _httpClient = null;
  }
  
  /// Dispose the task
  Future<void> dispose() async {
    await _cleanup();
  }
}

/// Model repository service
/// Manages the storage, download and deletion of GGUF models
class ModelRepository {
  static ModelRepository? _instance;
  static ModelRepository get instance => _instance ??= ModelRepository._();

  static final Logger _logger = AppLogger.modelRepository;

  ModelRepository._();

  String? _modelsDir;

  /// Custom model directory set by the user (null means use the default path)
  String? _customModelsDir;

  // Compatibility evaluator
  final CompatibilityEvaluator _evaluator = CompatibilityEvaluator();
  
  // Download task management
  final Map<String, DownloadTask> _downloadTasks = {};

  /// Whether the custom directory fell back to the default directory because it is inaccessible
  bool _customDirDegraded = false;

  /// Whether the custom directory is in a degraded state (falls back to the default directory when an external disk is unreachable)
  bool get isCustomDirDegraded => _customDirDegraded;

  /// Get the model storage directory
  ///
  /// When a custom directory is set, it verifies that the directory is accessible (with retries).
  /// If the custom directory is inaccessible, it falls back to the default directory so the app keeps working,
  /// and marks the degraded state for the UI layer to show a hint.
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

  /// Check whether the directory is accessible (exists and writable), with a retry mechanism for external disks
  ///
  /// External disks (such as USB) may be briefly unreachable early in macOS startup,
  /// and retrying with increasing intervals avoids a false judgment.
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

  /// Get the default model directory path (not affected by the custom setting)
  Future<String> getDefaultModelsDirectory() async {
    final defaultDir = path.join(RuntimeEnv.dataDir, 'models');
    final dir = Directory(defaultDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return defaultDir;
  }

  /// Set the custom model directory
  ///
  /// Passing null or an empty string restores the default path.
  /// The model list must be re-initialized after calling this.
  void setCustomModelsDirectory(String? dirPath) {
    _customModelsDir = (dirPath != null && dirPath.isNotEmpty) ? dirPath : null;
    _modelsDir = null;
    _customDirDegraded = false;
  }

  /// Get the current custom directory path (null means the default is used)
  String? get customModelsDir => _customModelsDir;

  /// Get all local models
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
        
        // Excludes macOS Apple Double resource fork files, and mmproj and vocoder auxiliary files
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

    // Sort by modification time
    models.sort((a, b) => b.modifiedTime.compareTo(a.modifiedTime));

    return models;
  }

  /// Check whether the model has been downloaded
  Future<bool> isModelDownloaded(String modelId) async {
    final modelsDir = await getModelsDirectory();
    final fileName = _getModelFileName(modelId);
    final filePath = path.join(modelsDir, fileName);
    return File(filePath).exists();
  }

  /// Get the model file path
  Future<String?> getModelPath(String modelId) async {
    final modelsDir = await getModelsDirectory();
    
    // Try the .gguf extension first
    final ggufPath = path.join(modelsDir, '$modelId.gguf');
    if (await File(ggufPath).exists()) {
      return ggufPath;
    }
    
    // Then try the .bin extension
    final binPath = path.join(modelsDir, '$modelId.bin');
    if (await File(binPath).exists()) {
      return binPath;
    }
    
    return null;
  }
  
  /// Get the mmproj file path (VLM models)
  Future<String?> getMmprojPath(String modelId) async {
    final modelsDir = await getModelsDirectory();
    final mmprojPath = path.join(modelsDir, '$modelId-mmproj.gguf');
    if (await File(mmprojPath).exists()) {
      return mmprojPath;
    }
    return null;
  }
  
  /// Check whether the mmproj file has been downloaded
  Future<bool> isMmprojDownloaded(String modelId) async {
    final mmprojPath = await getMmprojPath(modelId);
    return mmprojPath != null;
  }

  /// File-name suffix of the external per-layer embedding (PLE / "engram") table stored next to a model file.
  ///
  /// Some GGUF releases (such as the unsloth Qwen4 quantizations) ship as "weights + PLE table": the second GGUF
  /// holds only the table. The model file is stored as `<modelId>.gguf`, so llama.cpp cannot find the table by its
  /// `-0000X-of-0000N` split naming and it is passed explicitly with `--ple` instead (see `LlamaServiceInstance`).
  ///
  /// The suffix deliberately does not end in `.gguf`, so that nothing that scans the model directory for `.gguf`
  /// files (such as [getLocalModels]) mistakes the table for a standalone model.
  static const String pleFileSuffix = '-ple.gguf_file';

  /// Conventional location of the PLE table that belongs to [modelFilePath] (`<name>.gguf` -> `<name>-ple.gguf_file`).
  static String plePathForModelFile(String modelFilePath) {
    final dir = path.dirname(modelFilePath);
    final base = path.basenameWithoutExtension(modelFilePath);
    return path.join(dir, '$base$pleFileSuffix');
  }

  /// Get the PLE table file path (models split into weights + PLE table); null when it has not been downloaded
  Future<String?> getPlePath(String modelId) async {
    final modelsDir = await getModelsDirectory();
    final plePath = path.join(modelsDir, '$modelId$pleFileSuffix');
    if (await File(plePath).exists()) {
      return plePath;
    }
    return null;
  }

  /// Check whether the PLE table file has been downloaded
  Future<bool> isPleDownloaded(String modelId) async {
    return await getPlePath(modelId) != null;
  }

  /// Get the vocoder file path (TTS models)
  ///
  /// Look up by the model-specific name `$modelId-vocoder.gguf` first (downloads and imports use
  /// this name uniformly, which avoids several TTS models sharing one URL-named file, so concurrent downloads
  /// cannot corrupt the file and deleting a model cannot remove a vocoder someone else is using); when not found, fall back to the original file name
  /// parsed from [vocoderUrl] (compatible with shared files downloaded by old versions).
  /// Returns null when neither is found.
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

  /// Check whether the vocoder file has been downloaded
  Future<bool> isVocoderDownloaded(String modelId, {String? vocoderUrl}) async {
    final vocoderPath = await getVocoderPath(modelId, vocoderUrl: vocoderUrl);
    return vocoderPath != null;
  }

  /// Extract the file name from the download URL
  static String _fileNameFromUrl(String url) {
    final uri = Uri.parse(url);
    return Uri.decodeComponent(uri.pathSegments.last);
  }

  /// Decide whether the file is a vocoder file
  static bool isVocoderFile(String fileName) {
    final lowerName = fileName.toLowerCase();
    return lowerName.contains('vocoder') ||
           lowerName.contains('tokenizer') && lowerName.contains('tts');
  }
  
  /// Import an mmproj file (VLM models)
  /// 
  /// [sourcePath] path of the mmproj source file
  /// [modelId] ID of the associated main model
  /// [onProgress] copy progress callback
  Future<ImportResult> importMmproj({
    required String sourcePath,
    required String modelId,
    void Function(double progress)? onProgress,
  }) async {
    final sourceFile = File(sourcePath);
    
    // Check whether the source file exists
    if (!await sourceFile.exists()) {
      return ImportResult(success: false, error: 'sourceFileNotExist'.tr);
    }
    
    // Get the target directory
    final modelsDir = await getModelsDirectory();
    final targetFileName = '$modelId-mmproj.gguf';
    final targetPath = path.join(modelsDir, targetFileName);
    
    // Check whether the target file already exists
    if (await File(targetPath).exists()) {
      return ImportResult(
        success: false, 
        error: 'projectorFileAlreadyExists'.tr,
      );
    }
    
    try {
      // Get the source file size
      final stat = await sourceFile.stat();
      final totalBytes = stat.size;
      
      // Copy the file (with progress)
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
      // Clean up any incomplete file that may have been created
      try {
        final targetFile = File(targetPath);
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      
      return ImportResult(success: false, error: 'copyFileFailed'.trParams({'error': '$e'}));
    }
  }
  
  /// Decide whether the file is an mmproj file
  static bool isMmprojFile(String fileName) {
    final lowerName = fileName.toLowerCase();
    return lowerName.contains('mmproj') || 
           lowerName.contains('mm-proj') ||
           lowerName.contains('vision-proj') ||
           lowerName.contains('clip');
  }

  /// Create a download task for [url] that can fail over to the other sources [ModelMirrors] knows for it.
  ///
  /// [preferredHost] starts the task on the source with that host when it is one of the candidates, so that the next
  /// file of a model begins on the source that just served the previous file instead of retrying a failing one.
  DownloadTask _newDownloadTask({
    required String modelId,
    required String url,
    required String filePath,
    String? preferredHost,
  }) {
    final sources = ModelMirrors.candidateUrls(url);
    var sourceIndex = 0;
    if (preferredHost != null) {
      final index = sources.indexWhere((s) => Uri.tryParse(s)?.host == preferredHost);
      if (index > 0) sourceIndex = index;
    }
    return DownloadTask(
      modelId: modelId,
      downloadUrl: sources.first,
      fallbackUrls: sources.sublist(1),
      initialSourceIndex: sourceIndex,
      filePath: filePath,
    );
  }

  /// Download a model
  /// 
  /// [modelId] model ID
  /// [downloadUrl] download address (when it is a Hugging Face style URL, the backup sources of [ModelMirrors] are
  /// used automatically if it keeps failing)
  /// [mmprojUrl] download address of the mmproj file (needed by VLM models)
  /// [modelSizeGB] size of the main model (used to compute the total progress)
  /// [mmprojSizeGB] size of the mmproj file (used to compute the total progress)
  /// [vocoderUrl] download address of the vocoder file (needed by TTS models)
  /// [vocoderSizeGB] size of the vocoder file (used to compute the total progress)
  /// [pleUrl] download address of the external PLE (engram) table (needed by models split into weights + table)
  /// [pleSizeGB] size of the PLE table (used to compute the total progress)
  /// [onProgress] progress callback (0.0 - 1.0)
  /// [onStatus] status callback
  /// [onStateChanged] download state change callback
  ///
  /// The PLE table is downloaded **before** the main model. The main model file is the only marker of "downloaded"
  /// (see [isModelDownloaded] / [getInterruptedDownloads]), so downloading the table first guarantees that a model
  /// that exists locally also has its table, instead of a model that looks downloaded but cannot start.
  Future<DownloadResult> downloadModel({
    required String modelId,
    required String downloadUrl,
    String? mmprojUrl,
    double? modelSizeGB,
    double? mmprojSizeGB,
    String? vocoderUrl,
    double? vocoderSizeGB,
    String? pleUrl,
    double? pleSizeGB,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final modelsDir = await getModelsDirectory();
    final fileName = _getModelFileName(modelId);
    final filePath = path.join(modelsDir, fileName);

    // Make sure the directory exists
    final dir = Directory(modelsDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    // Compute the total size and the weight of each part (used for the progress calculation)
    final hasMmproj = mmprojUrl != null && mmprojUrl.isNotEmpty;
    final hasVocoder = vocoderUrl != null && vocoderUrl.isNotEmpty;
    final hasPle = pleUrl != null && pleUrl.isNotEmpty;
    final totalSize = (modelSizeGB ?? 1.0) 
        + (hasMmproj ? (mmprojSizeGB ?? 0.5) : 0)
        + (hasVocoder ? (vocoderSizeGB ?? 0.3) : 0)
        + (hasPle ? (pleSizeGB ?? 1.0) : 0);
    final modelWeight = (modelSizeGB ?? 1.0) / totalSize;
    final mmprojWeight = hasMmproj ? (mmprojSizeGB ?? 0.5) / totalSize : 0.0;
    final vocoderWeight = hasVocoder ? (vocoderSizeGB ?? 0.3) / totalSize : 0.0;
    final pleWeight = hasPle ? (pleSizeGB ?? 1.0) / totalSize : 0.0;

    // Models split into weights + PLE table: download the table first (skipped when it is already complete)
    int totalSizeBytes = 0;
    double completedWeight = 0.0;
    // Host of the source that served the previous file of this model: the next file starts there, so a source that
    // just failed over is not tried (and waited for) again for every file
    String? preferredHost;
    if (hasPle) {
      final pleResult = await _downloadPleTable(
        modelId: modelId,
        pleUrl: pleUrl,
        weight: pleWeight,
        onProgress: onProgress,
        onStatus: onStatus,
        onStateChanged: onStateChanged,
      );
      if (!pleResult.success) return pleResult;
      totalSizeBytes += pleResult.sizeBytes ?? 0;
      completedWeight += pleWeight;
      preferredHost = _downloadTasks['$modelId-ple']?.currentHost;
    }
    // Progress offset of the main model: everything downloaded before it
    final mainOffset = completedWeight;

    // Create or get the download task
    var task = _downloadTasks[modelId];
    if (task == null || task.state == DownloadState.completed || 
        task.state == DownloadState.cancelled || task.state == DownloadState.failed) {
      task = _newDownloadTask(
        modelId: modelId,
        url: downloadUrl,
        filePath: filePath,
        preferredHost: preferredHost,
      );
      _downloadTasks[modelId] = task;
    }
    
    // Set the callbacks (progress is adjusted to reflect the total progress)
    final hasExtra = hasMmproj || hasVocoder || hasPle;
    task.onProgress = hasExtra 
        ? (p) => onProgress?.call(mainOffset + p * modelWeight)
        : onProgress;
    task.onStatus = (s) => onStatus?.call(hasExtra ? 'mainModelPrefix'.trParams({'status': s}) : s);
    task.onStateChanged = onStateChanged;
    
    // Start downloading the main model
    final result = await task.start();
    if (!result.success) return result;

    totalSizeBytes += result.sizeBytes ?? 0;
    completedWeight = mainOffset + modelWeight;
    preferredHost = task.currentHost;

    // After the main model downloads successfully, download the mmproj right away (VLM models)
    if (hasMmproj) {
      onStatus?.call('downloadingVisualProjectorStatus'.tr);
      
      final mmprojFileName = '$modelId-mmproj.gguf';
      final mmprojFilePath = path.join(modelsDir, mmprojFileName);
      
      final mmprojTaskId = '$modelId-mmproj';
      final mmprojTask = _newDownloadTask(
        modelId: mmprojTaskId,
        url: mmprojUrl,
        filePath: mmprojFilePath,
        preferredHost: preferredHost,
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
      preferredHost = mmprojTask.currentHost;
    }

    // After the main model (+mmproj) downloads successfully, download the vocoder right away (TTS models)
    // Skip the download when a usable vocoder already exists (the model-specific file or the shared file of an old version),
    // to avoid downloading again and overwriting a file that another model is using
    if (hasVocoder &&
        await getVocoderPath(modelId, vocoderUrl: vocoderUrl) == null) {
      onStatus?.call('downloadingVocoderStatus'.tr);

      // Save under the model-specific name, to avoid download/delete conflicts when several TTS models share one file
      final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

      final vocoderTaskId = '$modelId-vocoder';
      final vocoderTask = _newDownloadTask(
        modelId: vocoderTaskId,
        url: vocoderUrl,
        filePath: vocoderFilePath,
        preferredHost: preferredHost,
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

  /// Download the external PLE (engram) table of a model (the stage that runs before the main model download)
  ///
  /// - Already present (complete file): returns success right away, so a retry never downloads it twice
  /// - Resumable: an interrupted download continues from the `.download` temporary file
  /// - [weight] is the share of the table in the total progress (the table is reported in `[0, weight]`)
  /// - The task's own `completed` state is not forwarded: the model is not done yet, and reporting it would flash a
  ///   "completed" state before the main model starts
  /// - A cancelled result is returned unchanged so that callers still see `cancelled`; real failures are wrapped
  Future<DownloadResult> _downloadPleTable({
    required String modelId,
    required String pleUrl,
    required double weight,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final modelsDir = await getModelsDirectory();
    final plePath = path.join(modelsDir, '$modelId$pleFileSuffix');

    final existing = File(plePath);
    if (await existing.exists()) {
      return DownloadResult(
        success: true,
        filePath: plePath,
        sizeBytes: await existing.length(),
      );
    }

    onStatus?.call('downloadingEngramStatus'.tr);

    // Reuse a task that is still in flight (paused / downloading) like the main model does, so that a retry resumes
    // it instead of opening a second writer on the same temporary file
    final pleTaskId = '$modelId-ple';
    var pleTask = _downloadTasks[pleTaskId];
    if (pleTask == null ||
        pleTask.state == DownloadState.completed ||
        pleTask.state == DownloadState.cancelled ||
        pleTask.state == DownloadState.failed) {
      pleTask = _newDownloadTask(
        modelId: pleTaskId,
        url: pleUrl,
        filePath: plePath,
      );
      _downloadTasks[pleTaskId] = pleTask;
    }

    pleTask.onProgress = (p) => onProgress?.call(p * weight);
    pleTask.onStatus = (s) => onStatus?.call('engramPrefix'.trParams({'status': s}));
    pleTask.onStateChanged = (state) {
      if (state != DownloadState.completed) onStateChanged?.call(state);
    };

    final result = await pleTask.start();
    if (result.success || result.cancelled) return result;
    return DownloadResult(
      success: false,
      error: 'engramDownloadFailed'.trParams({'error': result.error ?? ''}),
    );
  }
  
  /// Download only the mmproj file (used when the main model exists but the mmproj is missing)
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
    
    // Check whether the mmproj already exists
    if (await File(mmprojFilePath).exists()) {
      return DownloadResult(success: true, filePath: mmprojFilePath);
    }
    
    onStatus?.call('downloadingVisualProjectorStatus'.tr);
    
    // Create a new mmproj download task (the connection of the old task has been closed)
    final mmprojTaskId = '$modelId-mmproj';
    final mmprojTask = _newDownloadTask(
      modelId: mmprojTaskId,
      url: mmprojUrl,
      filePath: mmprojFilePath,
    );
    _downloadTasks[mmprojTaskId] = mmprojTask;
    
    mmprojTask.onProgress = onProgress;
    mmprojTask.onStatus = (s) => onStatus?.call('visualProjectorPrefix'.trParams({'status': s}));
    mmprojTask.onStateChanged = onStateChanged;
    
    // Download the mmproj (automatically detects the .download temporary file to resume)
    return mmprojTask.start();
  }

  /// Download only the vocoder file (used when the main model exists but the vocoder is missing)
  Future<DownloadResult> downloadVocoderOnly({
    required String modelId,
    required String vocoderUrl,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    // Return directly if a usable vocoder (the model-specific file or the shared file of an old version) already exists
    final existingVocoder =
        await getVocoderPath(modelId, vocoderUrl: vocoderUrl);
    if (existingVocoder != null) {
      return DownloadResult(success: true, filePath: existingVocoder);
    }

    final modelsDir = await getModelsDirectory();
    // Save under the model-specific name, to avoid download/delete conflicts when several TTS models share one file
    final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

    onStatus?.call('downloadingVocoderStatus'.tr);

    final vocoderTaskId = '$modelId-vocoder';
    final vocoderTask = _newDownloadTask(
      modelId: vocoderTaskId,
      url: vocoderUrl,
      filePath: vocoderFilePath,
    );
    _downloadTasks[vocoderTaskId] = vocoderTask;

    vocoderTask.onProgress = onProgress;
    vocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
    vocoderTask.onStateChanged = onStateChanged;

    return vocoderTask.start();
  }
  
  /// Pause the download
  /// 
  /// Pause the download tasks of the main model and the mmproj/vocoder/PLE table together (if they exist)
  Future<void> pauseDownload(String modelId) async {
    final task = _downloadTasks[modelId];
    if (task != null && task.canPause) {
      await task.pause();
    }
    // Models split into weights + PLE table: also pause the table download task
    final pleTask = _downloadTasks['$modelId-ple'];
    if (pleTask != null && pleTask.canPause) {
      await pleTask.pause();
    }
    // VL model: also pause the mmproj download task
    final mmprojTask = _downloadTasks['$modelId-mmproj'];
    if (mmprojTask != null && mmprojTask.canPause) {
      await mmprojTask.pause();
    }
    // TTS model: also pause the vocoder download task
    final vocoderTask = _downloadTasks['$modelId-vocoder'];
    if (vocoderTask != null && vocoderTask.canPause) {
      await vocoderTask.pause();
    }
  }
  
  /// Resume the download
  /// 
  /// Returns the Future of the download result; the callbacks must be set again
  /// For VLM models, two resume scenarios are supported:
  /// 1. main model paused -> resume the main model, then continue downloading the mmproj after it finishes
  /// 2. main model finished, mmproj paused -> resume the mmproj directly
  /// For TTS models, resuming the vocoder is supported in the same way
  ///
  /// For models split into weights + PLE table, [pleUrl] / [pleSizeGB] only keep the progress weights consistent with
  /// [downloadModel] (the table is downloaded before the main model, so it is already complete whenever the main
  /// model task exists). A paused table download has no main model task yet, and is resumed by calling
  /// [downloadModel] again (it continues from the `.download` temporary file), which is what the callers do
  /// whenever [getDownloadTask] returns no resumable task.
  Future<DownloadResult> resumeDownload({
    required String modelId,
    String? mmprojUrl,
    double? modelSizeGB,
    double? mmprojSizeGB,
    String? vocoderUrl,
    double? vocoderSizeGB,
    String? pleUrl,
    double? pleSizeGB,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
    void Function(DownloadState state)? onStateChanged,
  }) async {
    final hasMmproj = mmprojUrl != null && mmprojUrl.isNotEmpty;
    final hasVocoder = vocoderUrl != null && vocoderUrl.isNotEmpty;
    final hasPle = pleUrl != null && pleUrl.isNotEmpty;
    final totalSize = (modelSizeGB ?? 1.0) 
        + (hasMmproj ? (mmprojSizeGB ?? 0.5) : 0)
        + (hasVocoder ? (vocoderSizeGB ?? 0.3) : 0)
        + (hasPle ? (pleSizeGB ?? 1.0) : 0);
    final modelWeight = (modelSizeGB ?? 1.0) / totalSize;
    final mmprojWeight = hasMmproj ? (mmprojSizeGB ?? 0.5) / totalSize : 0.0;
    final vocoderWeight = hasVocoder ? (vocoderSizeGB ?? 0.3) / totalSize : 0.0;
    final pleWeight = hasPle ? (pleSizeGB ?? 1.0) / totalSize : 0.0;

    // Check whether there is a paused vocoder task (the scenario where the main model has finished and the vocoder was paused)
    final vocoderTaskId = '$modelId-vocoder';
    final existingVocoderTask = _downloadTasks[vocoderTaskId];
    if (hasVocoder && existingVocoderTask != null && existingVocoderTask.canResume) {
      onStateChanged?.call(DownloadState.downloading);
      onStatus?.call('resumingDownload'.tr);

      existingVocoderTask.onProgress = (p) => onProgress?.call((pleWeight + modelWeight + mmprojWeight) + p * vocoderWeight);
      existingVocoderTask.onStatus = (s) => onStatus?.call('vocoderPrefix'.trParams({'status': s}));
      existingVocoderTask.onStateChanged = onStateChanged;

      final vocoderResult = await existingVocoderTask.resume();

      if (vocoderResult.success) {
        final modelPath = await getModelPath(modelId);
        return DownloadResult(success: true, filePath: modelPath, sizeBytes: vocoderResult.sizeBytes);
      }
      return DownloadResult(success: false, error: 'vocoderDownloadFailed'.trParams({'error': vocoderResult.error ?? ''}));
    }
    
    // Check whether there is a paused mmproj task (the scenario where the main model has finished and the mmproj was paused)
    final mmprojTaskId = '$modelId-mmproj';
    final existingMmprojTask = _downloadTasks[mmprojTaskId];
    if (hasMmproj && existingMmprojTask != null && existingMmprojTask.canResume) {
      onStateChanged?.call(DownloadState.downloading);
      onStatus?.call('resumingDownload'.tr);
      
      existingMmprojTask.onProgress = (p) => onProgress?.call(pleWeight + modelWeight + p * mmprojWeight);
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
    
    // Normal scenario: resume the main model download
    final task = _downloadTasks[modelId];
    if (task == null) {
      return DownloadResult(success: false, error: 'downloadTaskNotExist'.tr);
    }
    if (!task.canResume) {
      return DownloadResult(success: false, error: 'downloadResumeNotSupported'.tr);
    }
    
    // Set the callbacks again (progress is adjusted to reflect the total progress)
    final hasExtra = hasMmproj || hasVocoder || hasPle;
    task.onProgress = hasExtra 
        ? (p) => onProgress?.call(pleWeight + p * modelWeight)
        : onProgress;
    task.onStatus = (s) => onStatus?.call(hasExtra ? 'mainModelPrefix'.trParams({'status': s}) : s);
    task.onStateChanged = onStateChanged;
    
    final result = await task.resume();
    if (!result.success) return result;

    int totalSizeBytes = result.sizeBytes ?? 0;
    if (hasPle) {
      // The PLE table was downloaded before the main model: count it in the total size like the other parts
      final plePath = await getPlePath(modelId);
      if (plePath != null) totalSizeBytes += await File(plePath).length();
    }
    double completedWeight = pleWeight + modelWeight;

    // If the main model downloaded successfully and the mmproj must be downloaded
    if (hasMmproj) {
      final modelsDir = await getModelsDirectory();
      final mmprojFileName = '$modelId-mmproj.gguf';
      final mmprojFilePath = path.join(modelsDir, mmprojFileName);
      
      if (!await File(mmprojFilePath).exists()) {
        onStatus?.call('downloadingVisualProjectorStatus'.tr);
        
        final mmprojTask = _newDownloadTask(
          modelId: mmprojTaskId,
          url: mmprojUrl,
          filePath: mmprojFilePath,
          preferredHost: task.currentHost,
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

    // If the main model (+mmproj) downloaded successfully and the vocoder must be downloaded
    if (hasVocoder) {
      final modelsDir = await getModelsDirectory();
      // Save under the model-specific name, to avoid download/delete conflicts when several TTS models share one file
      final vocoderFilePath = path.join(modelsDir, '$modelId-vocoder.gguf');

      // Skip the download when a usable vocoder already exists (the model-specific file or the shared file of an old version)
      if (await getVocoderPath(modelId, vocoderUrl: vocoderUrl) == null) {
        onStatus?.call('downloadingVocoderStatus'.tr);

        final vocoderTask = _newDownloadTask(
          modelId: vocoderTaskId,
          url: vocoderUrl,
          filePath: vocoderFilePath,
          preferredHost: task.currentHost,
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
  
  /// Cancel the download
  /// 
  /// After cancelling, the downloaded temporary files are deleted
  /// Cancel the download tasks of the main model and the mmproj/vocoder/PLE table together (if they exist)
  Future<void> cancelDownload(String modelId) async {
    final task = _downloadTasks[modelId];
    if (task != null && task.canCancel) {
      await task.cancel();
      _downloadTasks.remove(modelId);
    }
    // Models split into weights + PLE table: also cancel the table download task
    final pleTaskId = '$modelId-ple';
    final pleTask = _downloadTasks[pleTaskId];
    if (pleTask != null && pleTask.canCancel) {
      await pleTask.cancel();
      _downloadTasks.remove(pleTaskId);
    }
    // VL model: also cancel the mmproj download task
    final mmprojTaskId = '$modelId-mmproj';
    final mmprojTask = _downloadTasks[mmprojTaskId];
    if (mmprojTask != null && mmprojTask.canCancel) {
      await mmprojTask.cancel();
      _downloadTasks.remove(mmprojTaskId);
    }
    // TTS model: also cancel the vocoder download task
    final vocoderTaskId = '$modelId-vocoder';
    final vocoderTask = _downloadTasks[vocoderTaskId];
    if (vocoderTask != null && vocoderTask.canCancel) {
      await vocoderTask.cancel();
      _downloadTasks.remove(vocoderTaskId);
    }

    // The PLE table is downloaded before the main model: when the main model is not complete, a table that has
    // already finished is only a leftover of this cancelled download, so delete it as well (the user asked for the
    // downloaded data to be discarded). When the main model exists (e.g. only the mmproj was being downloaded)
    // the table belongs to a complete model and must stay.
    if (!await isModelDownloaded(modelId)) {
      final plePath = await getPlePath(modelId);
      if (plePath != null) {
        try {
          await File(plePath).delete();
        } catch (e) {
          _logger.warning('删除已取消下载的 PLE 文件失败: $plePath', e);
        }
      }
    }
  }
  
  /// Get the download task status
  DownloadTask? getDownloadTask(String modelId) {
    return _downloadTasks[modelId];
  }
  
  /// Get the download state
  DownloadState? getDownloadState(String modelId) {
    return _downloadTasks[modelId]?.state;
  }
  
  /// Get all active download tasks (downloading or paused)
  Map<String, DownloadTask> getActiveDownloadTasks() {
    final active = <String, DownloadTask>{};
    for (final entry in _downloadTasks.entries) {
      final state = entry.value.state;
      if (state == DownloadState.downloading || state == DownloadState.paused) {
        active[entry.key] = entry.value;
      }
    }

    // A model that is still downloading its PLE table has no main model task yet (the table is downloaded first).
    // Expose the table task under the model id as well, so that views keyed by the model id (the model list, the
    // headless API) see the model as downloading / paused instead of idle during this long stage.
    for (final entry in _downloadTasks.entries) {
      final task = entry.value;
      if (!task.filePath.endsWith(pleFileSuffix)) continue;
      if (task.state != DownloadState.downloading &&
          task.state != DownloadState.paused) {
        continue;
      }
      final modelId = entry.key.substring(0, entry.key.length - '-ple'.length);
      active.putIfAbsent(modelId, () => task);
    }
    return active;
  }

  // ===== Download state persistence =====

  /// Get the path of the download state persistence file
  Future<String> _getDownloadStatePath() async {
    final modelsDir = await getModelsDirectory();
    return path.join(modelsDir, '.download_states.json');
  }

  /// Save the download state to disk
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
    String? pleUrl,
    double? pleSizeGB,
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
        'pleUrl': pleUrl,
        'pleSizeGB': pleSizeGB,
        'savedAt': DateTime.now().toIso8601String(),
      };

      await file.writeAsString(json.encode(states));
    } catch (e) {
      _logger.warning('保存下载状态失败', e);
    }
  }

  /// Remove the download state of the given model from disk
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

  /// Get all persisted interrupted download states
  /// 
  /// Called when the controller initializes, to resume downloads that were unfinished before the process last shut down
  /// Only return entries whose .download temporary file exists on disk (meaning there is indeed partial data)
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

        // Check whether the model has already been downloaded (if the .gguf file exists there is no need to resume)
        final ggufPath = path.join(modelsDir, '$modelId.gguf');
        final binPath = path.join(modelsDir, '$modelId.bin');
        if (await File(ggufPath).exists() || await File(binPath).exists()) {
          continue;
        }

        // Check whether the .download temporary file exists
        final tempPath = path.join(modelsDir, '$modelId.gguf.download');
        final tempFile = File(tempPath);
        int actualDownloaded = 0;
        if (await tempFile.exists()) {
          final stat = await tempFile.stat();
          actualDownloaded = stat.size;
        }

        // It can still be resumed when the temporary file does not exist (download from 0) as long as there is a persisted record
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

  /// Delete a model (also deletes the associated mmproj / vocoder / PLE table files)
  Future<bool> deleteModel(String modelId, {String? vocoderUrl}) async {
    final modelPath = await getModelPath(modelId);
    if (modelPath == null) return false;

    try {
      await File(modelPath).delete();
      
      // Delete the associated mmproj file (VL models, multimodal embedding models, etc.)
      final mmprojPath = await getMmprojPath(modelId);
      if (mmprojPath != null) {
        await File(mmprojPath).delete();
      }

      // Delete the associated PLE table file (models split into weights + table, such as unsloth Qwen4)
      final plePath = await getPlePath(modelId);
      if (plePath != null) {
        await File(plePath).delete();
      }

      // Delete the associated vocoder file (TTS models)
      // Files with the model-specific name can be deleted directly; files with the old shared name (the original URL file name)
      // may be referenced by other downloaded TTS models, so they are only deleted when there are no other references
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

  /// Check whether, besides [excludeModelId], any other downloaded built-in model references
  /// the same URL-named vocoder file (deletion protection for the shared file of old versions)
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

  /// Get the model file size (human-readable format)
  String formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// Validate the model file (basic validation)
  /// 
  /// Supports the GGUF format (llama.cpp) and the GGML format (whisper.cpp)
  Future<bool> validateModel(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) return false;

    // Check the file size (at least 10MB; the whisper tiny model is about 75MB)
    final stat = await file.stat();
    if (stat.size < 10 * 1024 * 1024) return false;

    // Check the file magic number
    try {
      final raf = await file.open(mode: FileMode.read);
      final magic = await raf.read(4);
      await raf.close();

      if (magic.length == 4) {
        // GGUF magic number: "GGUF" (0x47475546) - llama.cpp models
        if (magic[0] == 0x47 &&
            magic[1] == 0x47 &&
            magic[2] == 0x55 &&
            magic[3] == 0x46) {
          return true;
        }
        
        // GGML magic number: "ggml" (0x67676D6C) - old-format whisper.cpp models
        if (magic[0] == 0x67 &&
            magic[1] == 0x67 &&
            magic[2] == 0x6D &&
            magic[3] == 0x6C) {
          return true;
        }
        
        // Other magic number variants of whisper.cpp models
        // Some whisper models use different magic numbers, so the check is relaxed here
        // As long as the file is large enough and has the right extension, it is considered valid
        if (filePath.endsWith('.gguf') || filePath.endsWith('.bin')) {
          return true;
        }
      }
    } catch (e) {
      // Reading failed, but if the file exists and is large enough, importing is still allowed
      if (filePath.endsWith('.gguf') || filePath.endsWith('.bin')) {
        return true;
      }
    }

    return false;
  }

  /// Parse the model ID from the file name
  String _parseModelId(String fileName) {
    // Remove the extension (.gguf or .bin)
    var id = fileName;
    if (id.endsWith('.gguf')) {
      id = id.substring(0, id.length - 5);
    } else if (id.endsWith('.bin')) {
      id = id.substring(0, id.length - 4);
    }
    return id;
  }

  /// Get the model file name (keeping the original extension)
  /// 
  /// [modelId] model ID
  /// [originalFileName] original file name (optional, used to keep the original extension)
  String _getModelFileName(String modelId, {String? originalFileName}) {
    // If it already has an extension, return it directly
    if (modelId.endsWith('.gguf') || modelId.endsWith('.bin')) {
      return modelId;
    }
    // Decide the extension from the original file name
    if (originalFileName != null && originalFileName.endsWith('.bin')) {
      return '$modelId.bin';
    }
    // Use .gguf by default
    return '$modelId.gguf';
  }

  /// Import a model file
  ///
  /// Copies an external model file into the model storage directory and writes complete metadata aligned with the local model structure.
  /// The caller should collect `task / displayName / alias /
  /// inputModalities / outputModalities / capabilities` through the UI before calling, and attach
  /// the `mmprojPath / vocoderPath` file paths when needed; these fields are copied and persisted together.
  ///
  /// [sourcePath] path of the main model source file
  /// [task] task type
  /// [customName] custom model ID (optional, derived from the file name by default)
  /// [displayName] display name (empty string by default, falls back to the model ID)
  /// [alias] API alias (empty string by default, stays empty when not filled in)
  /// [inputModalities] / [outputModalities] / [capabilities] complete model structure fields
  /// [mmprojSourcePath] optional: source file path of the VLM / multimodal embedding mmproj
  /// [vocoderSourcePath] optional: source file path of the vocoder of a TTS model
  /// [onProgress] copy progress callback (0.0 - 1.0), covering the overall progress of the main model + additional files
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

    // Validate the model file format (supports GGUF and GGML)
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

    // Estimate the total number of bytes (main + mmproj + vocoder), used to compute the combined progress across files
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
      // 1. main model
      onStatus?.call('importingMainModel');
      await copyWithProgress(sourcePath, targetPath);

      // 2. mmproj (only when explicitly provided)
      if (mmprojSourcePath != null && mmprojSourcePath.isNotEmpty) {
        onStatus?.call('importingProjectorFile');
        final mmprojTargetName = '$modelId-mmproj.gguf';
        final mmprojTargetPath = path.join(modelsDir, mmprojTargetName);
        if (await File(mmprojTargetPath).exists()) {
          // Clean up the copied main model to avoid leaving a half-finished product behind
          await File(targetPath).delete();
          return ImportResult(
            success: false,
            error: 'projectorFileAlreadyExists'.tr,
          );
        }
        await copyWithProgress(mmprojSourcePath, mmprojTargetPath);
        finalMmprojPath = mmprojTargetPath;
      }

      // 3. vocoder (only when explicitly provided)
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

      // 4. persist the metadata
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

  /// Save the metadata of an imported model (written to Hive [HiveStorage.importedModelsBox])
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

  /// Get the metadata of all imported models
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

  /// Get the context length (--ctx-size) of the given model; returns null when not set, meaning the default is used
  Future<int?> getModelContextSize(String modelId) async {
    return HiveStorage.modelContextSizesBox.get(modelId);
  }

  /// Get the ctx-size configuration of all models
  Future<Map<String, int>> getAllModelContextSizes() async {
    final box = HiveStorage.modelContextSizesBox;
    final out = <String, int>{};
    for (final k in box.keys.cast<String>()) {
      final v = box.get(k);
      if (v != null) out[k] = v;
    }
    return out;
  }

  /// Set the context length (--ctx-size) of the given model, effective at startup
  Future<void> setModelContextSize(String modelId, int contextSize) async {
    await HiveStorage.modelContextSizesBox.put(modelId, contextSize);
  }

  /// Delete the metadata of an imported model
  Future<void> removeImportedModelMeta(String modelId) async {
    try {
      await HiveStorage.importedModelsBox.delete(modelId);
    } catch (e) {
      _logger.warning('删除导入模型元数据失败 $modelId: $e');
    }
  }

  // Mapping from task type to configuration file path
  static const Map<ModelTask, String> _taskFiles = {
    ModelTask.chat: 'assets/data/models/chat.json',
    ModelTask.embedding: 'assets/data/models/embedding.json',
    ModelTask.asr: 'assets/data/models/asr.json',
    ModelTask.tts: 'assets/data/models/tts.json',
    ModelTask.decision: 'assets/data/models/decision.json',
  };

  // Loaded built-in model lists cached by task
  Map<ModelTask, List<ModelSource>>? _builtinModelsCacheByTask;
  
  // Cache of all merged models
  List<ModelSource>? _builtinModelsCache;
  
  /// Get the list of built-in models of the given task type
  ///
  /// Loads the model configuration from the corresponding assets/data/models/<task>.json; cached after the first load.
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

  /// Get the list of all built-in models
  ///
  /// Loads and merges the model configuration files of all task types; the result is cached after the first load.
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

  /// Clear the built-in model cache (used to refresh after a hot reload or an update)
  void clearBuiltinModelsCache() {
    _builtinModelsCache = null;
    _builtinModelsCacheByTask = null;
  }

  /// Get the filtered and sorted model list
  /// 
  /// Filters out incompatible models according to the system capability and sorts by recommendation score
  /// 
  /// Parameters:
  ///   systemInfo: system information (optional, obtained automatically when empty)
  /// 
  /// Returns: the filtered and sorted list of ModelSource
  Future<List<ModelSource>> getFilteredAndSortedModels({
    SystemInfo? systemInfo,
  }) async {
    // 1. get the system information
    systemInfo ??= await SystemInfoService.instance.getSystemInfo();
    final capability = SystemCapability.fromSystemInfo(systemInfo);
    
    // 2. get the list of built-in models (async)
    final allModels = await getBuiltinModels();
    
    // 3. filter: keep only models with enough memory
    final filtered = allModels.where((m) => m.minRAMGB <= capability.ramGB).toList();
    
    // 4. compute the recommendation score and sort
    final scored = filtered.map((m) {
      final score = _calculateRecommendationScore(m, capability);
      return _ScoredModel(model: m, score: score);
    }).toList();
    
    // Sort by score in descending order
    scored.sort((a, b) => b.score.compareTo(a.score));
    
    // Print the recommendation score log (detail level: this method is called frequently by the model list API, to avoid flooding INFO)
    _logger.fine('系统内存: ${capability.ramGB.toStringAsFixed(1)} GB, Backend: ${capability.backend.displayName}');
    _logger.fine('过滤后 ${scored.length}/${allModels.length} 个模型，按推荐分数排序:');
    for (int i = 0; i < scored.length; i++) {
      final s = scored[i];
      _logger.fine('  ${i + 1}. ${s.model.name} (${s.model.parameters}, ${s.model.quantization}): ${s.score.toStringAsFixed(1)} 分');
    }
    
    return scored.map((s) => s.model).toList();
  }

  /// Get all built-in models (not filtered by system memory, not sorted by score)
  /// 
  /// Group by model type and then sort by name, independent of machine performance or score
  Future<List<ModelSource>> getAllSortedModels() async {
    final allModels = await getBuiltinModels();

    // Group by task type and then sort by name
    allModels.sort((a, b) {
      final typeCompare = a.task.index.compareTo(b.task.index);
      if (typeCompare != 0) return typeCompare;
      return a.name.compareTo(b.name);
    });

    _logger.fine('全量模型 ${allModels.length} 个，按类型和名称排序');

    return allModels;
  }

  /// Compute the model recommendation score
  /// 
  /// Scoring principle: among models that can run, the stronger the performance the higher it ranks
  /// - model capability score (40 points): the more parameters the better
  /// - quantization quality score (25 points): the higher the quantization precision the better
  /// - memory safety score (20 points): enough headroom to run smoothly
  /// - acceleration support score (15 points): hardware acceleration such as Metal/CUDA
  double _calculateRecommendationScore(ModelSource model, SystemCapability capability) {
    double score = 0;
    
    // Estimate the actual memory usage
    final estimatedRAM = MemoryEstimator.estimate(
      paramsB: model.paramsB,
      quantization: model.quantization,
    );
    final ramMargin = capability.ramGB - estimatedRAM;
    
    // If memory is insufficient, return a low score directly
    if (ramMargin < 2.0) {
      return 10.0;
    }
    
    // 1. model capability score (40 points) - the more parameters the better, reflecting model performance
    // Use logarithmic scaling to avoid excessively high scores for very large models
    // 1.7B -> ~8 points, 4B -> ~16 points, 8B -> ~24 points, 14B -> ~30 points, 32B -> ~36 points, 72B -> ~40 points
    final paramsScore = (10 * math.log(1 + (model.paramsB).clamp(1, 100)) / math.ln2).clamp(0, 40);
    score += paramsScore;
    
    // 2. quantization quality score (25 points) - the higher the precision the better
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
    
    // 3. memory safety score (20 points) - enough headroom is sufficient
    // Headroom >= 30% gets the full score; the less headroom, the lower the score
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
    
    // 4. acceleration support score (15 points)
    double accelScore = 0;
    if (capability.backend == Backend.metal) {
      accelScore = 15; // Metal acceleration (Apple Silicon)
    } else if (capability.backend == Backend.cuda) {
      accelScore = 15; // CUDA acceleration
    } else if (capability.hasSIMD) {
      accelScore = 8; // SIMD acceleration
    } else {
      accelScore = 3; // Pure CPU
    }
    score += accelScore;
    
    return score;
  }

}

/// Model with a score (internal use)
class _ScoredModel {
  final ModelSource model;
  final double score;
  
  _ScoredModel({required this.model, required this.score});
}

/// Local model information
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

/// Download result
class DownloadResult {
  final bool success;
  final String? error;
  final String? filePath;
  final int? sizeBytes;
  final bool cancelled;  // Whether it was cancelled by the user

  const DownloadResult({
    required this.success,
    this.error,
    this.filePath,
    this.sizeBytes,
    this.cancelled = false,
  });
}

/// Import result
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

/// Imported model metadata
///
/// The fields mirror [ImportedModelRecord]; all additional configuration items (input/output modalities,
/// capabilities, displayName/alias, mmproj/vocoder file paths) are kept together,
/// so that [ModelInfo] can restore the complete structure when reloaded.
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

/// Persisted download state (used to resume after a process restart)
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

/// Model download source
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

  final double paramsB;     // Number of parameters (B)
  final double minRAMGB;    // Minimum runtime memory

  /// Model task type (replaces the old `type` field)
  final ModelTask task;

  /// Provider (such as Alibaba / OpenAI / Meta), may be an empty string
  final String provider;

  /// Input modalities
  final List<Modality> inputModalities;

  /// Output modalities
  final List<Modality> outputModalities;

  /// Model capabilities (vision / tool_call / stream)
  final ModelCapabilities capabilities;

  /// Context length (from JSON `context_size`), default 4096
  final int contextSize;

  /// Upper bound of the maximum output tokens per request (from JSON `max_output_tokens`); user modification is not supported for now.
  ///
  /// Only chat models are configured: it can be changed by hand to the model's official maximum generation length, and the externally exposed value is the smaller of it and
  /// the default derived from the current context (see `localMaxOutputTokens`).
  /// embedding / asr / tts / decision do not generate text, so it is not configured and not returned externally;
  /// when not configured it is null and no longer defaults to [contextSize].
  final int? maxOutputTokens;

  // Multimodal projector (mmproj) of a VLM model
  final String? mmprojUrl;
  final double? mmprojSizeGB;

  // Vocoder of a TTS model
  final String? vocoderUrl;
  final double? vocoderSizeGB;

  // External per-layer embedding (PLE / "engram") table of a model that ships as "weights + table" (such as the
  // unsloth Qwen4 GGUFs, whose second file holds only the table). It is stored next to the model
  // (see [ModelRepository.pleFileSuffix]) and passed to llama-server with `--ple`.
  final String? pleUrl;
  final double? pleSizeGB;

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
    this.pleUrl,
    this.pleSizeGB,
  });

  /// Whether an mmproj file is needed (VLM models)
  bool get needsMmproj => mmprojUrl != null && mmprojUrl!.isNotEmpty;

  /// Whether a vocoder file is needed (TTS models)
  bool get needsVocoder => vocoderUrl != null && vocoderUrl!.isNotEmpty;

  /// Whether an external PLE (engram) table file is needed (models split into weights + table)
  bool get needsPle => pleUrl != null && pleUrl!.isNotEmpty;

  /// Total download size (main model + mmproj + vocoder + PLE table)
  double get totalSizeGB =>
      sizeGB + (mmprojSizeGB ?? 0) + (vocoderSizeGB ?? 0) + (pleSizeGB ?? 0);

  /// Create a ModelSource from JSON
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

    String? pleUrl = json['pleUrl'] as String?;
    if (pleUrl != null && mirror != null) {
      pleUrl = pleUrl.replaceAll('{mirror}', mirror);
    }

    // The old schema put the vision capability in `capabilities.vision`, while the new version expresses it by whether the
    // input modalities contain image. They are merged here when parsing: if either source declares
    // vision, a Modality.image is added to the input side, keeping the semantics consistent with new models.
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
      pleUrl: pleUrl,
      pleSizeGB: (json['pleSizeGB'] as num?)?.toDouble(),
    );
  }

  /// Parse the task type string (compatible with old ModelTask strings)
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

  /// Parse the modality list
  static List<Modality> _parseModalities(List<dynamic>? list) {
    if (list == null || list.isEmpty) return const [Modality.text];
    return list
        .map((e) => Modality.fromString(e as String?))
        .whereType<Modality>()
        .toList();
  }

  String get sizeDisplay => '${sizeGB.toStringAsFixed(1)} GB';
  
  /// Estimate the runtime memory usage (GB)
  double get estimatedRAM => MemoryEstimator.estimate(
    paramsB: paramsB,
    quantization: quantization,
  );
  
  /// Model alias (used for the API)
  /// Extracted from the id with the quantization suffix removed (such as -q4_k_m, -q8_0, _q4_k_m, _q8_0, etc.)
  String get alias {
    // Match common quantization suffix patterns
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
  
  /// Display name (used in the UI)
  String get displayName => alias;
}

/// Directory inaccessible exception
class DirectoryNotAccessibleException implements Exception {
  final String directoryPath;
  
  const DirectoryNotAccessibleException(this.directoryPath);
  
  @override
  String toString() => 'DirectoryNotAccessibleException: $directoryPath is not accessible';
}
