import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:test/test.dart';

Map<String, dynamic> _json({Object? contextSize, Object? maxOutputTokens}) => {
  'id': 'demo-model',
  'name': 'Demo',
  'description': 'demo',
  'parameters': '1B',
  'quantization': 'Q4',
  'sizeGB': 1.0,
  'downloadUrl': '{mirror}/demo.gguf',
  'paramsB': 1,
  'minRAMGB': 2,
  if (contextSize != null) 'context_size': contextSize,
  if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
};

void main() {
  group('ModelSource.maxOutputTokens', () {
    test('配置文件显式给出 max_output_tokens 时按配置读取', () {
      final source = ModelSource.fromJson(
        _json(contextSize: 32768, maxOutputTokens: 8192),
      );

      expect(source.contextSize, 32768);
      expect(source.maxOutputTokens, 8192);
    });

    test('未配置 max_output_tokens 时为 null，不再默认等于 context_size', () {
      final source = ModelSource.fromJson(_json(contextSize: 8192));

      expect(source.contextSize, 8192);
      expect(source.maxOutputTokens, isNull);
    });

    test('两者都未配置时上下文默认 4096，最大输出为 null', () {
      final source = ModelSource.fromJson(_json());

      expect(source.contextSize, 4096);
      expect(source.maxOutputTokens, isNull);
    });
  });
}
