import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as path;

/// Daily-rotating line log for a supervised sidecar process.
///
/// Files are named `<name>_YYYY-MM-DD.log` (the same convention as the
/// `agentos` and `agent_server` logs) inside [directory]. Files older than
/// [retentionDays] are removed when the log is opened and whenever the date
/// rolls over.
///
/// Writes are serialized so the order of lines is preserved, and write errors
/// are swallowed: a broken log file must never affect the supervised service.
class ServiceLogFile {
  ServiceLogFile({
    required this.directory,
    required this.name,
    this.retentionDays = 30,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Directory that holds the log files.
  final String directory;

  /// File name prefix, for example `harness_server`.
  final String name;

  /// Number of days of history to keep.
  final int retentionDays;

  final DateTime Function() _clock;

  IOSink? _sink;
  String? _currentDate;
  Future<void> _pending = Future<void>.value();
  bool _opened = false;
  bool _closed = false;

  /// File name used for [day].
  static String fileNameFor(String name, DateTime day) =>
      '${name}_${_dateStamp(day)}.log';

  /// Path of today's log file.
  String get currentFilePath =>
      path.join(directory, fileNameFor(name, _clock()));

  /// Whether the log accepts new lines.
  bool get isOpen => _opened && !_closed;

  /// Creates the directory, removes expired files and opens today's file.
  ///
  /// Throws when the directory cannot be created so the caller can decide how
  /// to report it; later write failures are never thrown.
  Future<void> open() async {
    if (_opened || _closed) return;
    await Directory(directory).create(recursive: true);
    await _cleanOldFiles(_clock());
    await _rotateIfNeeded(_clock());
    _opened = true;
  }

  /// Appends one line, tagged with [stream] (`stdout`, `stderr` or `host`).
  void writeLine(String line, {String stream = 'stdout'}) {
    if (!isOpen) return;
    final now = _clock();
    final text = '[${_timeStamp(now)}] [$stream] $line';
    _pending = _pending
        .then((_) async {
          await _rotateIfNeeded(now);
          _sink?.writeln(text);
        })
        .catchError((Object _) {});
  }

  /// Flushes pending lines and closes the file. Safe to call repeatedly.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _pending;
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      await sink.flush();
      await sink.close();
    } catch (_) {
      // Closing a log file is best effort.
    }
  }

  Future<void> _rotateIfNeeded(DateTime now) async {
    final stamp = _dateStamp(now);
    if (_sink != null && stamp == _currentDate) return;
    final previous = _sink;
    final isRollover = previous != null;
    // The directory may have been removed while the host was running.
    await Directory(directory).create(recursive: true);
    final sink = File(path.join(directory, fileNameFor(name, now)))
        .openWrite(mode: FileMode.append);
    // Without a listener an asynchronous IO error would surface as an
    // unhandled exception in the host process.
    unawaited(sink.done.catchError((Object _) {}));
    _sink = sink;
    _currentDate = stamp;
    if (isRollover) {
      try {
        await previous.flush();
        await previous.close();
      } catch (_) {}
      await _cleanOldFiles(now);
    }
  }

  Future<void> _cleanOldFiles(DateTime now) async {
    try {
      final dir = Directory(directory);
      if (!await dir.exists()) return;
      final cutoff = DateTime(now.year, now.month, now.day - retentionDays);
      final pattern = RegExp(
        '^${RegExp.escape(name)}_(\\d{4})-(\\d{2})-(\\d{2})\\.log\$',
      );
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final match = pattern.firstMatch(path.basename(entity.path));
        if (match == null) continue;
        final day = DateTime(
          int.parse(match.group(1)!),
          int.parse(match.group(2)!),
          int.parse(match.group(3)!),
        );
        if (day.isBefore(cutoff)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {
      // Retention is housekeeping; it must not block logging.
    }
  }

  static String _dateStamp(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  static String _timeStamp(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}:'
      '${time.second.toString().padLeft(2, '0')}.'
      '${time.millisecond.toString().padLeft(3, '0')}';
}
