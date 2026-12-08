import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

Map<String, dynamic> _json({
  String? pleUrl,
  Object? pleSizeGB,
  Object? mmprojSizeGB,
}) =>
    {
      'id': 'demo-model',
      'name': 'Demo',
      'description': 'demo',
      'parameters': '1B',
      'quantization': 'Q4',
      'sizeGB': 10.0,
      'downloadUrl': '{mirror}/demo-00001-of-00002.gguf',
      'paramsB': 1,
      'minRAMGB': 2,
      if (pleUrl != null) 'pleUrl': pleUrl,
      if (pleSizeGB != null) 'pleSizeGB': pleSizeGB,
      if (mmprojSizeGB != null) 'mmprojUrl': '{mirror}/mmproj.gguf',
      if (mmprojSizeGB != null) 'mmprojSizeGB': mmprojSizeGB,
    };

void main() {
  group('ModelSource PLE (engram) table', () {
    test('parses pleUrl / pleSizeGB and replaces the {mirror} placeholder', () {
      final source = ModelSource.fromJson(
        _json(pleUrl: '{mirror}/demo-00002-of-00002.gguf', pleSizeGB: 4.5),
        mirror: 'https://mirror.example',
      );

      expect(source.needsPle, isTrue);
      expect(source.pleUrl, 'https://mirror.example/demo-00002-of-00002.gguf');
      expect(source.pleSizeGB, 4.5);
      expect(source.downloadUrl, 'https://mirror.example/demo-00001-of-00002.gguf');
    });

    test('models without a PLE table are unaffected', () {
      final source = ModelSource.fromJson(_json());

      expect(source.needsPle, isFalse);
      expect(source.pleUrl, isNull);
      expect(source.pleSizeGB, isNull);
      expect(source.totalSizeGB, 10.0);
    });

    test('an empty pleUrl does not count as a PLE table', () {
      final source = ModelSource.fromJson(_json(pleUrl: ''));

      expect(source.needsPle, isFalse);
    });

    test('totalSizeGB sums the main file, the PLE table and the mmproj', () {
      final source = ModelSource.fromJson(
        _json(
          pleUrl: '{mirror}/demo-00002-of-00002.gguf',
          pleSizeGB: 4.5,
          mmprojSizeGB: 0.9,
        ),
      );

      expect(source.sizeGB, 10.0);
      expect(source.totalSizeGB, closeTo(15.4, 1e-9));
    });
  });

  group('ModelRepository PLE sidecar path', () {
    test('the sidecar suffix never ends with .gguf', () {
      // Scanners that list "*.gguf" files must not mistake the table for a standalone model.
      expect(ModelRepository.pleFileSuffix.endsWith('.gguf'), isFalse);
      expect(ModelRepository.pleFileSuffix.endsWith('.bin'), isFalse);
    });

    test('plePathForModelFile maps <name>.gguf to <name>-ple.gguf_file in the same directory', () {
      final modelPath = path.join('models', 'qwen4-35b-a3b-q4_k_m.gguf');

      expect(
        ModelRepository.plePathForModelFile(modelPath),
        path.join('models', 'qwen4-35b-a3b-q4_k_m-ple.gguf_file'),
      );
    });

    test('plePathForModelFile keeps dots inside the model name', () {
      final modelPath = path.join('models', 'demo-1.5b.gguf');

      expect(
        ModelRepository.plePathForModelFile(modelPath),
        path.join('models', 'demo-1.5b-ple.gguf_file'),
      );
    });
  });
}
