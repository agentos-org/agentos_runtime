import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/nearby/file_transfer_service.dart';
import 'package:agentos_runtime/src/nearby/peer_discovery_service.dart';
import 'package:agentos_runtime/src/nearby/tls_certificate_manager.dart';
import 'package:test/test.dart';

/// 在回环地址上用两个真实的 [FileTransferService] 互相传输，
/// 覆盖"接收方取消"、"发送方取消"和"需确认才接收"三条链路。
void main() {
  late Directory tmp;
  late Directory sendDir;
  late Directory recvDir;
  late TlsCertificateManager cert;
  late FileTransferService sender;
  late FileTransferService receiver;

  /// 创建一个稀疏大文件（读取很快、几乎不占磁盘），保证传输会持续一小段时间。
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

  /// 等待接收目录被清空（半截文件的删除是异步的）。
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

    // 端口 0：由系统分配空闲端口，两个服务互不冲突。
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

      // 记录接收会话在每个事件投递时的状态，用来检查取消后没有被改回"传输中"。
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

      // 发送方：被"对方取消"，而不是普通失败，也没有把文件发完。
      expect(session.state, TransferState.cancelled);
      expect(session.cancelSource, TransferCancelSource.peer);
      expect(session.progress, lessThan(1.0));

      // 接收方：状态保持 cancelled，且来源是本机；之后没有被改回 transferring。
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

      // 残留的半截文件被删除。
      expect(await waitForEmptyRecvDir(), isEmpty);

      // 接收服务可以马上接收下一次传输（会话已被释放）。
      final small = File('${sendDir.path}/small.txt')
        ..writeAsStringSync('hello');
      final next = await send(small).timeout(const Duration(seconds: 15));
      expect(next.state, TransferState.completed);
    });
  });

  group('receiver cancels a sender that ignores the cancel notification', () {
    test('the server still aborts the upload and drops the partial file',
        () async {
      // 模拟旧版本发送方：不监听 cancel 回调（info.port 指向一个无人监听的端口），
      // 并且不会因为收到通知而自行停止，只能靠接收方主动断开上传。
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

      // 上传没有"一直走到发送成功"：要么连接被断开，要么收到非 200 的响应。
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
        // 重复/矛盾的调用必须被忽略，而不是抛出 StateError。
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
