import 'dart:async';
import 'dart:io';

import 'package:agentos_runtime/src/i18n/runtime_i18n.dart';
import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// Deterministic payload that is large enough to span several network chunks.
List<int> _payload(int length, {int seed = 7}) =>
    List<int>.generate(length, (i) => (i * 31 + seed) & 0xff);

/// One loopback "mirror": counts the requests it gets and behaves as scripted.
class _Source {
  late HttpServer server;
  int requests = 0;
  final ranges = <String?>[];
  late Future<void> Function(HttpRequest request, int index) script;

  String get url => 'http://127.0.0.1:${server.port}/model.gguf';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final index = requests++;
      ranges.add(request.headers.value('range'));
      try {
        await script(request, index);
      } catch (_) {
        // The client may have gone away already; nothing to do for the scripted server.
      }
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  group('DownloadTask fail-over between sources', () {
    late Directory tempDir;
    late List<int> data;
    late List<_Source> sources;
    late RuntimeTranslator previousTranslator;

    /// Serves [bytes] (defaults to [data]) honouring an open-ended `Range: bytes=N-` header like a real file server.
    Future<void> serve(HttpRequest request, [int index = 0, List<int>? bytes]) async {
      final content = bytes ?? data;
      final range = request.headers.value('range');
      var start = 0;
      final response = request.response;
      if (range != null) {
        start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('content-range', 'bytes $start-${content.length - 1}/${content.length}');
      }
      response.contentLength = content.length - start;
      response.add(content.sublist(start));
      await response.close();
    }

    Future<void> fail(HttpRequest request, int code) async {
      request.response.statusCode = code;
      await request.response.close();
    }

    /// Announces the rest of the file (from the requested offset), sends only [sendBytes] of it and drops the
    /// connection.
    Future<void> dropAfter(HttpRequest request, int sendBytes) async {
      final range = request.headers.value('range');
      var start = 0;
      final response = request.response;
      if (range != null) {
        start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('content-range', 'bytes $start-${data.length - 1}/${data.length}');
      }
      response.contentLength = data.length - start;
      final socket = await response.detachSocket();
      socket.add(data.sublist(start, start + sendBytes));
      await socket.flush();
      // Give the client time to read what was sent before the connection disappears.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      socket.destroy();
    }

    setUp(() async {
      // Render the parameters too, so that the tests can see which hosts an error names
      previousTranslator = RuntimeI18n.translator;
      RuntimeI18n.translator = (key, [params]) => params == null ? key : '$key $params';

      tempDir = await Directory.systemTemp.createTemp('download_task_failover_');
      data = _payload(512 * 1024);
      sources = [_Source(), _Source(), _Source()];
      for (final source in sources) {
        await source.start();
        source.script = serve; // healthy unless a test says otherwise
      }
    });

    tearDown(() async {
      RuntimeI18n.translator = previousTranslator;
      for (final source in sources) {
        await source.stop();
      }
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    DownloadTask newTask({
      int sourceCount = 3,
      int initialSourceIndex = 0,
      List<Duration> retryDelays = const [Duration.zero, Duration.zero],
      int? meaningfulProgressBytes,
    }) {
      final used = sources.take(sourceCount).toList();
      return DownloadTask(
        modelId: 'demo',
        downloadUrl: used.first.url,
        fallbackUrls: [for (final s in used.skip(1)) s.url],
        initialSourceIndex: initialSourceIndex,
        filePath: path.join(tempDir.path, 'demo.gguf'),
        retryDelays: retryDelays,
        meaningfulProgressBytes: meaningfulProgressBytes,
      );
    }

    void expectDownloadedFileIs(List<int> expected) {
      final file = File(path.join(tempDir.path, 'demo.gguf'));
      expect(file.existsSync(), isTrue);
      expect(file.readAsBytesSync(), expected);
      expect(File('${file.path}.download').existsSync(), isFalse);
    }

    test('switches to the next source once the retry budget of the first one is used up', () async {
      sources[0].script = (r, i) => fail(r, HttpStatus.serviceUnavailable);

      final statuses = <String>[];
      final task = newTask()..onStatus = statuses.add;
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      // One initial attempt plus one request per retry delay, then the next source takes over
      expect(sources[0].requests, 3);
      expect(sources[1].requests, 1);
      expect(sources[2].requests, 0);
      expect(statuses.where((s) => s.startsWith('downloadSwitchingSource')).length, 1);
      expect(task.sourceIndex, 1);
      expect(task.currentUrl, sources[1].url);
      expectDownloadedFileIs(data);
    });

    test('a permanent error of a source (404) switches at once without retrying it', () async {
      sources[0].script = (r, i) => fail(r, HttpStatus.notFound);

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[0].requests, 1);
      expect(sources[1].requests, 1);
      expectDownloadedFileIs(data);
    });

    test('continues the partial file from the next source with a Range request', () async {
      const received = 200 * 1024;
      // First request delivers 200 KB and drops; every later request to this source is refused
      sources[0].script = (r, i) => i == 0 ? dropAfter(r, received) : fail(r, HttpStatus.serviceUnavailable);

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[1].requests, 1);
      expect(sources[1].ranges.single, 'bytes=$received-');
      expectDownloadedFileIs(data);
    });

    test('reports every source when all of them fail', () async {
      for (final source in sources) {
        source.script = (r, i) => fail(r, HttpStatus.serviceUnavailable);
      }

      final statuses = <String>[];
      final task = newTask()..onStatus = statuses.add;
      final result = await task.start();

      expect(result.success, isFalse);
      expect(task.state, DownloadState.failed);
      expect(result.error, startsWith('downloadAllSourcesFailed'));
      for (final source in sources) {
        expect(source.requests, 3, reason: 'each source gets its own retry budget');
      }
      // The error names the sources that were tried and carries the last failure
      expect(result.error, contains('127.0.0.1'));
      expect(result.error, contains('httpError'));
      // Gives up after trying every source once: two switches, none back to the first source
      expect(statuses.where((s) => s.startsWith('downloadSwitchingSource')).length, 2);
    });

    test('a single source keeps the plain error message', () async {
      sources[0].script = (r, i) => fail(r, HttpStatus.notFound);

      final task = newTask(sourceCount: 1);
      final result = await task.start();

      expect(result.success, isFalse);
      expect(result.error, startsWith('httpError'));
      expect(result.error, isNot(contains('downloadAllSourcesFailed')));
      expect(sources[0].requests, 1);
    });

    test('begins on the requested source and wraps around to the earlier ones', () async {
      sources[1].script = (r, i) => fail(r, HttpStatus.notFound);

      final task = newTask(sourceCount: 2, initialSourceIndex: 1);
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[1].requests, 1);
      expect(sources[0].requests, 1);
      expect(task.sourceIndex, 0);
      expectDownloadedFileIs(data);
    });

    test('an out-of-range initial source index is clamped', () async {
      final task = newTask(sourceCount: 2, initialSourceIndex: 9);
      expect(task.sourceIndex, 1);
      expect(task.sourceCount, 2);
    });

    test('duplicate URLs count as one source', () async {
      final task = DownloadTask(
        modelId: 'demo',
        downloadUrl: sources[0].url,
        fallbackUrls: [sources[0].url, sources[1].url, sources[1].url],
        filePath: path.join(tempDir.path, 'demo.gguf'),
      );
      expect(task.sourceCount, 2);
    });

    test('a source whose file has another size cannot continue the partial file and is skipped', () async {
      const received = 200 * 1024;
      final otherRevision = _payload(data.length + 4096, seed: 99);
      sources[0].script = (r, i) => i == 0 ? dropAfter(r, received) : fail(r, HttpStatus.serviceUnavailable);
      sources[1].script = (r, i) => serve(r, i, otherRevision);

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      // The mismatching source is asked once and is not retried: a retry cannot make its file the same
      expect(sources[1].requests, 1);
      expect(sources[2].requests, 1);
      expectDownloadedFileIs(data);
    });

    test('a web page answered with a success status is never written into the file', () async {
      sources[0].script = (request, i) async {
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html><body>please verify you are human</body></html>');
        await request.response.close();
      };

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[0].requests, 1);
      expect(sources[1].requests, 1);
      expectDownloadedFileIs(data);
    });

    test('an attempt that moves enough data refills the retry budget, so the source is kept', () async {
      // Five drops in a row, each after 50 KB: far more than the two retries, but every attempt makes progress
      sources[0].script = (r, i) => i < 5 ? dropAfter(r, 50 * 1024) : serve(r);

      final statuses = <String>[];
      final task = newTask(meaningfulProgressBytes: 10 * 1024)..onStatus = statuses.add;
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[0].requests, 6);
      expect(sources[1].requests, 0);
      expect(statuses.where((s) => s.startsWith('downloadSwitchingSource')), isEmpty);
      expectDownloadedFileIs(data);
    });

    test('a source that only trickles a little before every drop is given up', () async {
      // Same behaviour, but 50 KB is below the default "meaningful progress" threshold (256 KiB)
      sources[0].script = (r, i) => i < 5 ? dropAfter(r, 50 * 1024) : serve(r);

      final task = newTask();
      final result = await task.start();

      expect(result.success, isTrue, reason: result.error);
      expect(sources[0].requests, 3);
      expect(sources[1].requests, 1);
      expect(sources[1].ranges.single, 'bytes=${3 * 50 * 1024}-');
      expectDownloadedFileIs(data);
    });

    group('TLS handshake failures', () {
      late ServerSocket notTls;
      late List<Socket> accepted;

      /// An endpoint that answers a TLS ClientHello with plain text, so that an `https://` client fails its handshake
      /// (a stand-in for a blocked / intercepted CDN or a bad certificate chain).
      String brokenTlsUrl([String file = 'model.gguf']) => 'https://127.0.0.1:${notTls.port}/$file';

      setUp(() async {
        accepted = [];
        notTls = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        notTls.listen((socket) {
          accepted.add(socket);
          // The connection stays open (closed in tearDown): dropping it right away would race with the client reading
          // the reply and could surface as a plain connection reset instead of a handshake error
          socket.add('HTTP/1.1 400 Bad Request\r\n\r\n'.codeUnits);
        });
      });

      tearDown(() async {
        for (final socket in accepted) {
          socket.destroy();
        }
        await notTls.close();
      });

      test('switch to the next source at once instead of waiting to retry the same one', () async {
        final statuses = <String>[];
        final task = DownloadTask(
          modelId: 'demo',
          downloadUrl: brokenTlsUrl(),
          fallbackUrls: [sources[0].url],
          filePath: path.join(tempDir.path, 'demo.gguf'),
          // Would make the test wait 30 s if the handshake failure were retried on the broken source
          retryDelays: const [Duration(seconds: 30), Duration(seconds: 30)],
        )..onStatus = statuses.add;

        final stopwatch = Stopwatch()..start();
        final result = await task.start();

        expect(result.success, isTrue, reason: result.error);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
        expect(accepted, hasLength(1), reason: 'the broken source must not be retried');
        expect(sources[0].requests, 1);
        expect(statuses.where((s) => s.startsWith('downloadRetrying')), isEmpty);
        expect(statuses.where((s) => s.startsWith('downloadSwitchingSource')).length, 1);
        expectDownloadedFileIs(data);
      });

      test('a failure on the only source is still retried', () async {
        final task = DownloadTask(
          modelId: 'demo',
          downloadUrl: brokenTlsUrl(),
          filePath: path.join(tempDir.path, 'demo.gguf'),
          retryDelays: const [Duration.zero, Duration.zero],
        );

        final result = await task.start();

        expect(result.success, isFalse);
        expect(accepted, hasLength(3), reason: 'one attempt plus one per retry delay');
        expect(result.error, startsWith('downloadFailedError'));
      });

      test('when every source fails its handshake the download fails with all sources named', () async {
        final task = DownloadTask(
          modelId: 'demo',
          downloadUrl: brokenTlsUrl(),
          fallbackUrls: [brokenTlsUrl('other.gguf')],
          filePath: path.join(tempDir.path, 'demo.gguf'),
          retryDelays: const [Duration(seconds: 30)],
        );

        final stopwatch = Stopwatch()..start();
        final result = await task.start();

        expect(result.success, isFalse);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
        expect(accepted, hasLength(2), reason: 'each source is tried once, without waiting');
        expect(result.error, startsWith('downloadAllSourcesFailed'));
        expect(task.state, DownloadState.failed);
      });
    });

    test('pausing keeps the source in use; resume continues on it', () async {
      sources[0].script = (r, i) => fail(r, HttpStatus.notFound);
      // The second source stalls its first request so that the task can be paused mid-download
      final stalled = <Socket>[];
      sources[1].script = (request, i) async {
        if (i == 0) {
          final response = request.response;
          response.contentLength = data.length;
          final socket = await response.detachSocket();
          socket.add(data.sublist(0, 64 * 1024));
          await socket.flush();
          stalled.add(socket);
          return;
        }
        await serve(request);
      };

      final task = newTask();
      unawaited(task.start());
      while (sources[1].requests < 1) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // Let the 64 KB arrive before pausing
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await task.pause();
      for (final socket in stalled) {
        socket.destroy();
      }
      expect(task.state, DownloadState.paused);
      expect(task.sourceIndex, 1);

      final result = await task.resume();
      expect(result.success, isTrue, reason: result.error);
      // Resumed on the source that was in use, not on the primary that is known to be broken
      expect(sources[0].requests, 1);
      expect(sources[1].requests, 2);
      expectDownloadedFileIs(data);
    });
  });
}
