import 'dart:async';
import 'dart:io';

import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// Deterministic payload that is large enough to span several network chunks.
List<int> _payload(int length) =>
    List<int>.generate(length, (i) => (i * 31 + 7) & 0xff);

void main() {
  group('DownloadTask transient failure handling', () {
    late Directory tempDir;
    late HttpServer server;
    late List<int> data;

    /// Number of requests the server has received, and the Range header of each one.
    var requestCount = 0;
    final rangeHeaders = <String?>[];

    /// Scripted behaviour; receives the request and its zero-based index.
    late Future<void> Function(HttpRequest request, int index) script;

    /// Sockets that were intentionally left open (stalled connections); closed in tearDown.
    final openSockets = <Socket>[];

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('download_task_retry_');
      data = _payload(512 * 1024);
      requestCount = 0;
      rangeHeaders.clear();
      openSockets.clear();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final index = requestCount++;
        rangeHeaders.add(request.headers.value('range'));
        try {
          await script(request, index);
        } catch (_) {
          // The client may have gone away already; nothing to do for the scripted server.
        }
      });
    });

    tearDown(() async {
      for (final socket in openSockets) {
        socket.destroy();
      }
      await server.close(force: true);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    DownloadTask newTask({
      List<Duration> retryDelays = const [Duration.zero, Duration.zero],
      Duration? stallTimeout,
    }) {
      return DownloadTask(
        modelId: 'demo',
        downloadUrl: 'http://127.0.0.1:${server.port}/model.gguf',
        filePath: path.join(tempDir.path, 'demo.gguf'),
        retryDelays: retryDelays,
        stallTimeout: stallTimeout,
      );
    }

    /// Serves [data] honouring an open-ended `Range: bytes=N-` header like a real file server.
    Future<void> serveFile(HttpRequest request) async {
      final range = request.headers.value('range');
      var start = 0;
      final response = request.response;
      if (range != null) {
        start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          'content-range',
          'bytes $start-${data.length - 1}/${data.length}',
        );
      }
      response.contentLength = data.length - start;
      response.add(data.sublist(start));
      await response.close();
    }

    /// Sends the headers and the first [sendBytes] bytes of [data], then drops the connection
    /// (or leaves it open when [keepOpen] is set, which simulates a stalled connection).
    Future<void> sendPartially(
      HttpRequest request,
      int sendBytes, {
      bool keepOpen = false,
    }) async {
      final response = request.response;
      response.contentLength = data.length;
      final socket = await response.detachSocket();
      socket.add(data.sublist(0, sendBytes));
      await socket.flush();
      if (keepOpen) {
        openSockets.add(socket);
        return;
      }
      // Give the client time to read what was sent before the connection disappears.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      socket.destroy();
    }

    void expectDownloadedFileIsComplete() {
      final file = File(path.join(tempDir.path, 'demo.gguf'));
      expect(file.existsSync(), isTrue);
      expect(file.readAsBytesSync(), data);
      expect(File('${file.path}.download').existsSync(), isFalse);
    }

    test('retries a transient 503 and then succeeds', () async {
      script = (request, index) async {
        if (index < 2) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
          return;
        }
        await serveFile(request);
      };

      final statuses = <String>[];
      final task = newTask()..onStatus = statuses.add;
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(requestCount, 3);
      expect(task.state, DownloadState.completed);
      expect(statuses.where((s) => s == 'downloadRetrying').length, 2);
      expectDownloadedFileIsComplete();
    });

    test('continues with a Range request after the connection drops mid-body', () async {
      const received = 200 * 1024;
      script = (request, index) async {
        if (index == 0) {
          await sendPartially(request, received);
          return;
        }
        await serveFile(request);
      };

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(requestCount, 2);
      // The retry must continue from the partial file instead of starting over.
      expect(rangeHeaders[0], isNull);
      expect(rangeHeaders[1], isNotNull);
      expect(rangeHeaders[1], startsWith('bytes='));
      expectDownloadedFileIsComplete();
    });

    test('a stalled connection is treated as transient and resumed', () async {
      script = (request, index) async {
        if (index == 0) {
          await sendPartially(request, 100 * 1024, keepOpen: true);
          return;
        }
        await serveFile(request);
      };

      final task = newTask(stallTimeout: const Duration(milliseconds: 300));
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(requestCount, 2);
      expect(rangeHeaders[1], isNotNull);
      expectDownloadedFileIsComplete();
    });

    test('does not retry permanent HTTP errors such as 404', () async {
      script = (request, index) async {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      };

      final task = newTask();
      final result = await task.start();

      expect(result.success, isFalse);
      expect(result.error, contains('httpError'));
      expect(requestCount, 1);
      expect(task.state, DownloadState.failed);
    });

    test('gives up after the retry budget is used up', () async {
      script = (request, index) async {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      };

      final task = newTask(retryDelays: const [Duration.zero, Duration.zero]);
      final result = await task.start();

      expect(result.success, isFalse);
      expect(result.error, contains('httpError'));
      // One initial attempt plus one request per retry delay.
      expect(requestCount, 3);
      expect(task.state, DownloadState.failed);
    });

    test('a connection failure (nothing listening) is retried, then reported', () async {
      // Reserve a free port and close it again so that connecting is refused.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();

      final statuses = <String>[];
      final task = DownloadTask(
        modelId: 'demo',
        downloadUrl: 'http://127.0.0.1:$port/model.gguf',
        filePath: path.join(tempDir.path, 'demo.gguf'),
        retryDelays: const [Duration.zero, Duration.zero],
      )..onStatus = statuses.add;

      final result = await task.start();

      expect(result.success, isFalse);
      expect(result.error, contains('downloadFailedError'));
      expect(statuses.where((s) => s == 'downloadRetrying').length, 2);
      expect(task.state, DownloadState.failed);
    });

    test('pausing while a retry is waiting cancels that retry; resume continues', () async {
      script = (request, index) async {
        if (index == 0) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
          return;
        }
        await serveFile(request);
      };

      final task = newTask(retryDelays: const [Duration(milliseconds: 400)]);
      // The first start() future stays pending while the task is paused; only the resume() future completes.
      unawaited(task.start());

      while (requestCount < 1) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await task.pause();
      expect(task.state, DownloadState.paused);

      // Wait well past the retry delay: the superseded retry must not issue another request.
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(requestCount, 1);
      expect(task.state, DownloadState.paused);

      final result = await task.resume();
      expect(result.success, isTrue, reason: result.error);
      expect(requestCount, 2);
      expectDownloadedFileIsComplete();
    });
  });
}
