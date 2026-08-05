import 'dart:convert';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/pointycastle.dart' as pc;

/// Manages self-signed TLS certificates for secure local file transfer.
///
/// Each AgentOS instance generates a unique self-signed certificate on first run.
/// The certificate's SHA-256 fingerprint is used as device identity verification
/// (fingerprint pinning) instead of CA trust.
///
/// All certificate generation is done in pure Dart (via basic_utils / pointycastle),
/// so it works on all platforms without depending on openssl, PowerShell, or any
/// other host tool.
class TlsCertificateManager {
  static final Logger _logger = Logger('TlsCertificateManager');

  static const _certFileName = 'agentos_transfer.pem';
  static const _keyFileName = 'agentos_transfer_key.pem';

  final String _baseDir;

  String? _certPath;
  String? _keyPath;
  String? _fingerprint;

  String? get certPath => _certPath;
  String? get keyPath => _keyPath;
  String get fingerprint => _fingerprint ?? '';

  /// [baseDir] is the application support directory where certs will be stored.
  TlsCertificateManager({required String baseDir}) : _baseDir = baseDir;

  /// Initialize the certificate manager.
  /// Generates a new self-signed certificate if one doesn't exist.
  Future<void> initialize() async {
    final dir = _getCertDirectory();
    _certPath = p.join(dir.path, _certFileName);
    _keyPath = p.join(dir.path, _keyFileName);

    final certFile = File(_certPath!);
    final keyFile = File(_keyPath!);

    if (!await certFile.exists() || !await keyFile.exists()) {
      await _generateSelfSignedCertificate();
    }

    _fingerprint = await _computeFingerprint();
    _logger.info('TLS certificate initialized, fingerprint: $_fingerprint');
  }

  /// Get a SecurityContext configured with our self-signed certificate (for server).
  /// Returns null if certificate files are missing.
  SecurityContext? getServerSecurityContext() {
    if (_certPath == null ||
        _keyPath == null ||
        !File(_certPath!).existsSync() ||
        !File(_keyPath!).existsSync()) {
      _logger.warning('TLS证书文件缺失，无法创建安全上下文');
      return null;
    }
    final ctx = SecurityContext();
    ctx.useCertificateChain(_certPath!);
    ctx.usePrivateKey(_keyPath!);
    return ctx;
  }

  /// Get an HttpClient that trusts our self-signed certificate (for client).
  /// In peer-to-peer mode we accept any certificate and verify via fingerprint.
  HttpClient createTrustAllClient() {
    final client = HttpClient(
      context: SecurityContext(withTrustedRoots: false),
    );
    client.badCertificateCallback = (cert, host, port) => true;
    return client;
  }

  Directory _getCertDirectory() {
    final certDir = Directory(p.join(_baseDir, 'certs'));
    if (!certDir.existsSync()) {
      certDir.createSync(recursive: true);
    }
    return certDir;
  }

  /// Pure-Dart self-signed certificate generation using basic_utils.
  /// Works on all platforms (macOS, Linux, Windows) with no external tools.
  Future<void> _generateSelfSignedCertificate() async {
    _logger.info('Generating new self-signed TLS certificate (pure Dart)...');

    try {
      final keyPair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
      final privateKey = keyPair.privateKey as pc.RSAPrivateKey;
      final publicKey = keyPair.publicKey as pc.RSAPublicKey;

      final dn = {
        'CN': 'AgentOS Transfer',
        'O': 'AgentOS',
      };
      final csr = X509Utils.generateRsaCsrPem(dn, privateKey, publicKey);

      final certPem = X509Utils.generateSelfSignedCertificate(
        privateKey,
        csr,
        3650,
        serialNumber: DateTime.now().millisecondsSinceEpoch.toString(),
      );

      final keyPem = CryptoUtils.encodeRSAPrivateKeyToPem(privateKey);

      await File(_certPath!).writeAsString(certPem);
      await File(_keyPath!).writeAsString(keyPem);

      _logger.info('Self-signed TLS certificate generated successfully');
    } catch (e, st) {
      _logger.severe('Failed to generate TLS certificate: $e', e, st);
      rethrow;
    }
  }

  /// Compute SHA-256 fingerprint from the certificate DER bytes (pure Dart).
  Future<String> _computeFingerprint() async {
    final certFile = File(_certPath!);
    if (!await certFile.exists()) return 'unknown';
    final certPem = await certFile.readAsString();
    if (certPem.trim().isEmpty) return 'unknown';

    try {
      final derBytes = _pemToBytes(certPem);
      final digest = sha256.convert(derBytes);
      return digest.toString();
    } catch (e) {
      _logger.warning('Failed to compute certificate fingerprint: $e');
      return 'unknown';
    }
  }

  /// Extract DER bytes from a PEM-encoded certificate.
  static List<int> _pemToBytes(String pem) {
    final lines = pem
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('-----'))
        .join();
    return base64.decode(lines);
  }
}
