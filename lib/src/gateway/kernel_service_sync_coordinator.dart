import 'dart:async';

/// Serializes Kernel service configuration updates and coalesces bursts.
///
/// Every synchronization pass reads the ServiceLocator inside [sync]. If a
/// request arrives while a pass is running, one more pass is scheduled after
/// it. This guarantees that an older snapshot can never finish after a newer
/// snapshot and overwrite it.
class KernelServiceSyncCoordinator {
  KernelServiceSyncCoordinator({
    required Future<bool> Function() sync,
    required void Function(String message) onInfo,
    required void Function(String message, Object error, StackTrace stackTrace)
    onError,
  }) : _sync = sync,
       _onInfo = onInfo,
       _onError = onError;

  final Future<bool> Function() _sync;
  final void Function(String message) _onInfo;
  final void Function(String message, Object error, StackTrace stackTrace)
  _onError;

  final Set<String> _pendingSources = <String>{};
  bool _pending = false;
  bool _running = false;
  bool _closed = false;
  Completer<void>? _drainCompleter;

  /// Requests a synchronization and waits until the coalesced queue is empty.
  ///
  /// Failures are reported through [onError] and intentionally do not escape
  /// this Future. This keeps event-listener callers safe while allowing later
  /// requests to retry normally.
  Future<void> requestSync(String source) {
    if (_closed) return Future<void>.value();

    _pending = true;
    _pendingSources.add(source);
    if (!_running) {
      _running = true;
      final completer = Completer<void>();
      _drainCompleter = completer;
      unawaited(_drain(completer));
    }
    return _drainCompleter!.future;
  }

  /// Waits for already requested work without scheduling another pass.
  Future<void> flush() => _drainCompleter?.future ?? Future<void>.value();

  Future<void> _drain(Completer<void> completer) async {
    try {
      while (!_closed && _pending) {
        _pending = false;
        final sources = _pendingSources.toList(growable: false);
        _pendingSources.clear();
        final sourceDescription = sources.join('、');

        try {
          final updated = await _sync();
          if (_closed) break;
          if (updated) {
            _onInfo('$sourceDescription 服务状态变更已同步到 Kernel');
          } else {
            _onInfo('$sourceDescription 服务状态变更未产生任何 Kernel 更新');
          }
        } catch (error, stackTrace) {
          _onError('同步 $sourceDescription 服务状态到 Kernel 失败', error, stackTrace);
        }
      }
    } finally {
      _running = false;
      if (identical(_drainCompleter, completer)) {
        _drainCompleter = null;
      }
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Stops accepting work, drops queued passes, and waits for the active pass.
  Future<void> close() async {
    if (_closed) {
      await flush();
      return;
    }
    _closed = true;
    _pending = false;
    _pendingSources.clear();
    await flush();
  }
}
