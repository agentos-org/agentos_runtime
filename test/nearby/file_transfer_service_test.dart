import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/nearby/file_transfer_service.dart';
import 'package:agentos_runtime/src/nearby/peer_discovery_service.dart';
import 'package:agentos_runtime/src/nearby/tls_certificate_manager.dart';
import 'package:test/test.dart';

/// Transfer between two real [FileTransferService] instances on the loopback address,
/// covering the three chains "receiver cancels", "sender cancels" and "confirmation required before receiving".
void main() {
  late Directory tmp;
  late Directory sendDir;
  late Directory recvDir;
  late TlsCertificateManager cert;
  late FileTransferService sender;
  late FileTransferService receiver;

  /// Create a sparse large file (reads fast and takes almost no disk space), ensuring the transfer lasts a short while.
  File createSparseFile(String name, int size) {
    final file = File('${sendDir.path}/$name');
    final raf = file.openSync(mode: FileMode.write);
    raf.setPositionSync(size - 1);
    raf.writeByteSync(0);
    raf.closeSync();
    return file;
  }

  List<TransferFileInfo> filesOf(File file) => [
        TransferFileInfo(
          fileName: file.uri.pathSegments.last,
          size: file.lengthSync(),
          filePath: file.path,
        ),
      ];

  Future<TransferSession> send(File file) => sender.sendFiles(
        targetDeviceId: 'receiver-device',
        bundleId: 'test.bundle',
        files: filesOf(file),
        targetHost: '127.0.0.1',
        targetPort: receiver.serverPort,
      );

  /// Wait for the receive directory to be emptied (deleting the partial file is asynchronous).
  Future<List<String>> waitForEmptyRecvDir() async {
    var leftovers = <String>[];
    for (var i = 0; i < 40; i++) {
      leftovers = recvDir
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path)
          .toList();
      if (leftovers.isEmpty) return leftovers;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return leftovers;
  }

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('file_transfer_service_test_');
    cert = TlsCertificateManager(baseDir: tmp.path);
    await cert.initialize();
  });

  tearDownAll(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  setUp(() async {
    sendDir = Directory('${tmp.path}/send')..createSync(recursive: true);
    recvDir = Directory('${tmp.path}/recv')..createSync(recursive: true);

    // Port 0: the system assigns a free port, so the two services do not conflict.
    sender = FileTransferService(
      peerDiscoveryService: PeerDiscoveryService(
        deviceFingerprint: 'sender-fp',
        deviceDisplayName: 'sender',
      ),
      certManager: cert,
      saveBaseDir: '${tmp.path}/sender_saved',
      port: 0,
    );
    receiver = FileTransferService(
      peerDiscoveryService: PeerDiscoveryService(
        deviceFingerprint: 'receiver-fp',
        deviceDisplayName: 'receiver',
      ),
      certManager: cert,
      saveBaseDir: recvDir.path,
      port: 0,
    );
    await sender.start();
    await receiver.start();
  });

  tearDown(() async {
    await sender.stop();
    await receiver.stop();
    for (final dir in [sendDir, recvDir]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });

  group('receiver cancels an in-flight transfer', () {
    test('ends on both sides, keeps cancelled state and removes partial file',
        () async {
      final bigFile = createSparseFile('big.bin', 256 * 1024 * 1024);

      // Record the state of the receive session at each event delivery, to check that it was not changed back to "transferring" after the cancel.
      final recvStates = <TransferState>[];
      String? recvSessionId;
      Future<bool>? cancelResult;
      final recvSub = receiver.progressStream.listen((s) {
        recvSessionId ??= s.transferId;
        recvStates.add(s.state);
        if (cancelResult == null &&
            s.state == TransferState.transferring &&
            s.progress > 0.02) {
          cancelResult = receiver.cancelReceiveSession(s.transferId);
        }
      });

      final session =
          await send(bigFile).timeout(const Duration(seconds: 30));
      await recvSub.cancel();

      expect(cancelResult, isNotNull, reason: 'cancel should have been triggered');
      expect(await cancelResult, isTrue);

      // Sender: it was "cancelled by the peer", not an ordinary failure, and did not finish sending the file.
      expect(session.state, TransferState.cancelled);
      expect(session.cancelSource, TransferCancelSource.peer);
      expect(session.progress, lessThan(1.0));

      // Receiver: the state stays cancelled, and the source is this device; afterwards it was not changed back to transferring.
      final recvSession = receiver.getSession(recvSessionId!)!;
      expect(recvSession.state, TransferState.cancelled);
      expect(recvSession.cancelSource, TransferCancelSource.local);
      final firstCancelled = recvStates.indexOf(TransferState.cancelled);
      expect(firstCancelled, isNonNegative);
      expect(
        recvStates.sublist(firstCancelled),
        everyElement(TransferState.cancelled),
        reason: 'no progress event may revive a cancelled receive session',
      );

      // The leftover partial file is deleted.
      expect(await waitForEmptyRecvDir(), isEmpty);

      // The receive service can receive the next transfer right away (the session has been released).
      final small = File('${sendDir.path}/small.txt')
        ..writeAsStringSync('hello');
      final next = await send(small).timeout(const Duration(seconds: 15));
      expect(next.state, TransferState.completed);
    });
  });

  group('receiver cancels a sender that ignores the cancel notification', () {
    test('the server still aborts the upload and drops the partial file',
        () async {
      // Simulate an old-version sender: it does not listen for the cancel callback (info.port points to a port nobody listens on),
      // and does not stop on its own when notified, so only the receiver actively disconnecting the upload can stop it.
      const totalSize = 200 * 1024 * 1024;
      final client = cert.createTrustAllClient();
      final base = 'https://127.0.0.1:${receiver.serverPort}/api/localsend/v2';

      final prepare = await client.postUrl(Uri.parse('$base/prepare-upload'));
      prepare.headers.contentType = ContentType.json;
      prepare.write(jsonEncode({
        'info': {
          'alias': 'legacy-sender',
          'fingerprint': 'legacy-fp',
          'port': 1,
          'protocol': 'https',
        },
        'files': {
          'f1': {
            'id': 'f1',
            'fileName': 'legacy.bin',
            'size': totalSize,
            'fileType': 'application/octet-stream',
          },
        },
      }));
      final prepared = await prepare.close();
      final body = jsonDecode(await utf8.decoder.bind(prepared).join())
          as Map<String, dynamic>;
      expect(prepared.statusCode, HttpStatus.ok);
      final sessionId = body['sessionId'] as String;
      final token = (body['files'] as Map<String, dynamic>)['f1'] as String;

      final upload = await client.postUrl(Uri.parse(
          '$base/upload?sessionId=$sessionId&fileId=f1&token=$token'));
      upload.headers.contentType = ContentType.binary;
      upload.contentLength = totalSize;

      var sent = 0;
      Object? uploadError;
      int? uploadStatus;
      final chunk = List<int>.filled(1024 * 1024, 7);
      final uploadFinished = Completer<void>();
      unawaited(() async {
        try {
          await upload.addStream(() async* {
            while (sent < totalSize) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              sent += chunk.length;
              yield chunk;
            }
          }());
          final response = await upload.close();
          uploadStatus = response.statusCode;
          await response.drain<void>();
        } catch (e) {
          uploadError = e;
        } finally {
          uploadFinished.complete();
        }
      }());

      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(sent, lessThan(totalSize));
      expect(await receiver.cancelReceiveSession(sessionId), isTrue);

      await uploadFinished.future.timeout(const Duration(seconds: 15));

      // The upload did not "go all the way to a successful send": either the connection was dropped, or a non-200 response was received.
      expect(uploadError != null || uploadStatus != HttpStatus.ok, isTrue,
          reason: 'upload must not succeed after the receiver cancelled');
      expect(sent, lessThan(totalSize));

      final recvSession = receiver.getSession(sessionId)!;
      expect(recvSession.state, TransferState.cancelled);
      expect(recvSession.cancelSource, TransferCancelSource.local);
      expect(await waitForEmptyRecvDir(), isEmpty);
    });
  });

  group('sender cancels an in-flight transfer', () {
    test('receiver session is cancelled by peer and partial file is removed',
        () async {
      final bigFile = createSparseFile('big.bin', 256 * 1024 * 1024);

      String? recvSessionId;
      final recvSub = receiver.progressStream.listen((s) {
        recvSessionId ??= s.transferId;
      });

      Future<bool>? cancelResult;
      final sendSub = sender.progressStream.listen((s) {
        if (cancelResult == null &&
            s.state == TransferState.transferring &&
            s.progress > 0.02) {
          cancelResult = sender.cancelTransfer(s.transferId);
        }
      });

      final session =
          await send(bigFile).timeout(const Duration(seconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await recvSub.cancel();
      await sendSub.cancel();

      expect(await cancelResult, isTrue);
      expect(session.state, TransferState.cancelled);
      expect(session.cancelSource, TransferCancelSource.local);

      final recvSession = receiver.getSession(recvSessionId!)!;
      expect(recvSession.state, TransferState.cancelled);
      expect(recvSession.cancelSource, TransferCancelSource.peer);
      expect(await waitForEmptyRecvDir(), isEmpty);
    });
  });

  group('requireConfirm policy', () {
    test('asks first, accept/decline are idempotent', () async {
      receiver.setReceivePolicy(FileReceivePolicy.requireConfirm);

      final autoAcceptedFlags = <bool>[];
      final acceptedResults = <Future<bool>>[];
      final sub = receiver.pendingTransferStream.listen((req) {
        autoAcceptedFlags.add(req.autoAccepted);
        acceptedResults.add(req.accepted);
        req.accept();
        // Duplicate/contradictory calls must be ignored instead of throwing a StateError.
        req.accept();
        req.decline();
      });

      final small = File('${sendDir.path}/small.txt')
        ..writeAsStringSync('hello');
      final session = await send(small).timeout(const Duration(seconds: 15));
      await sub.cancel();

      expect(autoAcceptedFlags, [false]);
      expect(await Future.wait(acceptedResults), [true]);
      expect(session.state, TransferState.completed);
    });

    test('declined request never creates a receive session', () async {
      receiver.setReceivePolicy(FileReceivePolicy.requireConfirm);

      String? requestId;
      final acceptedResults = <Future<bool>>[];
      final sub = receiver.pendingTransferStream.listen((req) {
        requestId = req.sessionId;
        acceptedResults.add(req.accepted);
        req.decline();
        req.accept();
      });

      final small = File('${sendDir.path}/small.txt')
        ..writeAsStringSync('hello');
      final session = await send(small).timeout(const Duration(seconds: 15));
      await sub.cancel();

      expect(session.state, TransferState.failed);
      expect(await Future.wait(acceptedResults), [false]);
      expect(receiver.getSession(requestId!), isNull);
      expect(recvDir.listSync(), isEmpty);
    });

    test('autoAccept policy receives without asking', () async {
      receiver.setReceivePolicy(FileReceivePolicy.autoAccept);

      final flags = <bool>[];
      final sub = receiver.pendingTransferStream
          .listen((req) => flags.add(req.autoAccepted));

      final small = File('${sendDir.path}/small.txt')
        ..writeAsStringSync('hello');
      final session = await send(small).timeout(const Duration(seconds: 15));
      await sub.cancel();

      expect(flags, [true]);
      expect(session.state, TransferState.completed);
    });
  });
}
