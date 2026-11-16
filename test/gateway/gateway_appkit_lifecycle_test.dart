import 'dart:async';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/gateway/gateway_appkit_lifecycle.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

void main() {
  test('ordinary registrations reconnect after Gateway replacement', () async {
    final lifecycle = GatewayAppKitLifecycle();
    final client = HttpClient();
    final servers = <HttpServer>[];
    final first = AppKitService(
      appToolConsumerBundleIds: const {'com.example.agent'},
    );
    final token = first
        .registerBundle(AppBundleDto(bundleId: 'com.example.agent'))
        .token;

    Future<(StreamSubscription<List<int>>, Future<void>)> connect(
      AppKitService service,
    ) async {
      final server = await shelf_io.serve(
        AppKitController(service: service).router.call,
        InternetAddress.loopbackIPv4,
        0,
      );
      servers.add(server);
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/subscribe'),
      );
      request.headers.set('authorization', 'Bearer $token');
      final response = await request.close();
      expect(response.statusCode, 200);
      final started = Completer<void>();
      final ended = Completer<void>();
      final subscription = response.listen(
        (_) {
          if (!started.isCompleted) started.complete();
        },
        onDone: ended.complete,
        onError: ended.completeError,
      );
      await started.future.timeout(const Duration(seconds: 2));
      return (subscription, ended.future);
    }

    try {
      lifecycle.replace(first);
      final (oldStream, oldEnded) = await connect(first);
      final next = first.nextGeneration();
      lifecycle.replace(next);
      await oldEnded.timeout(const Duration(seconds: 2));
      await oldStream.cancel();
      expect(next.isInternalToolToken(token), isTrue);
      final (newStream, newEnded) = await connect(next);
      expect(next.isAppOnline('com.example.agent'), isTrue);
      await lifecycle.close();
      await newEnded.timeout(const Duration(seconds: 2));
      await newStream.cancel();
    } finally {
      await lifecycle.close();
      client.close(force: true);
      for (final server in servers) {
        await server.close(force: true);
      }
    }
  });

  test(
    'replacing and stopping the gateway closes detached AppKit sockets',
    () async {
      final lifecycle = GatewayAppKitLifecycle();
      final client = HttpClient();
      final servers = <HttpServer>[];

      Future<(AppKitService, StreamSubscription<List<int>>, Future<void>)>
      connect() async {
        final service = AppKitService();
        lifecycle.replace(service);
        final token = service
            .registerBundle(AppBundleDto(bundleId: 'com.example.app'))
            .token;
        final server = await shelf_io.serve(
          AppKitController(service: service).router.call,
          InternetAddress.loopbackIPv4,
          0,
        );
        servers.add(server);
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/subscribe'),
        );
        request.headers.set('authorization', 'Bearer $token');
        final response = await request.close();
        expect(response.statusCode, 200);
        final started = Completer<void>();
        final ended = Completer<void>();
        final subscription = response.listen(
          (_) {
            if (!started.isCompleted) started.complete();
          },
          onDone: ended.complete,
          onError: ended.completeError,
        );
        await started.future.timeout(const Duration(seconds: 2));
        return (service, subscription, ended.future);
      }

      try {
        final (first, firstStream, firstEnded) = await connect();
        expect(first.isAppOnline('com.example.app'), isTrue);
        final (second, secondStream, secondEnded) = await connect();
        await firstEnded.timeout(const Duration(seconds: 2));
        expect(first.isAppOnline('com.example.app'), isFalse);
        await firstStream.cancel();
        expect(second.isAppOnline('com.example.app'), isTrue);
        await lifecycle.close();
        await secondEnded.timeout(const Duration(seconds: 2));
        expect(lifecycle.service, isNull);
        expect(second.isAppOnline('com.example.app'), isFalse);
        await secondStream.cancel();

        final (third, thirdStream, thirdEnded) = await connect();
        expect(third.isAppOnline('com.example.app'), isTrue);
        await lifecycle.close();
        await thirdEnded.timeout(const Duration(seconds: 2));
        await thirdStream.cancel();
      } finally {
        await lifecycle.close();
        client.close(force: true);
        for (final server in servers) {
          await server.close(force: true);
        }
      }
    },
  );
}
