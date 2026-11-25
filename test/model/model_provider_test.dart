import 'package:agentos_runtime/src/model/model_provider.dart';
import 'package:test/test.dart';

void main() {
  group('ModelProvider.anthropic', () {
    test('is part of the selectable providers before openai_compatible', () {
      expect(ModelProvider.all, contains(ModelProvider.anthropic));
      expect(
        ModelProvider.all.indexOf(ModelProvider.anthropic),
        lessThan(ModelProvider.all.indexOf(ModelProvider.openaiCompatible)),
      );
      expect(ModelProvider.all.last, ModelProvider.openaiCompatible);
    });

    test('normalizes anthropic and claude aliases', () {
      expect(ModelProvider.normalize('anthropic'), ModelProvider.anthropic);
      expect(ModelProvider.normalize(' Claude '), ModelProvider.anthropic);
      expect(ModelProvider.normalize('ANTHROPIC'), ModelProvider.anthropic);
      expect(ModelProvider.normalize('unknown'), ModelProvider.openai);
    });

    test('adapter keeps anthropic and folds openai_compatible', () {
      expect(ModelProvider.adapter('anthropic'), ModelProvider.anthropic);
      expect(ModelProvider.adapter('openai_compatible'), ModelProvider.openai);
      expect(ModelProvider.adapter(''), ModelProvider.openai);
    });

    test('displayName is Anthropic', () {
      expect(ModelProvider.displayName(ModelProvider.anthropic), 'Anthropic');
    });
  });

  group('ModelProvider.isAnthropicModelName', () {
    test('matches Claude model names', () {
      for (final name in const [
        'claude-haiku-5-5',
        'Claude-Sonnet-4',
        'claude_3.5-sonnet',
        'claude3',
        'claude',
        'claude.3',
        'anthropic/claude-3-opus',
        'bedrock/claude-3-haiku',
        '  claude-opus-4  ',
      ]) {
        expect(ModelProvider.isAnthropicModelName(name), isTrue, reason: name);
      }
    });

    test('does not match other model names', () {
      for (final name in const [
        '',
        'gpt-6-luna',
        'deepseek-v4-flash',
        'qwen-plus',
        'claudette',
        'my-claude-clone',
        'not-claude',
      ]) {
        expect(ModelProvider.isAnthropicModelName(name), isFalse, reason: name);
      }
      expect(ModelProvider.isAnthropicModelName(null), isFalse);
    });
  });

  group('ModelProvider.platformAdapter', () {
    test('marks Claude models as anthropic regardless of provider', () {
      expect(
        ModelProvider.platformAdapter('openai_compatible', 'claude-haiku-5-5'),
        ModelProvider.anthropic,
      );
      expect(
        ModelProvider.platformAdapter(null, 'claude-haiku-5-5'),
        ModelProvider.anthropic,
      );
    });

    test('keeps the regular adapter mapping for other models', () {
      expect(
        ModelProvider.platformAdapter('openai_compatible', 'gpt-6-luna'),
        ModelProvider.openai,
      );
      expect(
        ModelProvider.platformAdapter('deepseek', 'deepseek-v4-flash'),
        ModelProvider.deepseek,
      );
    });
  });
}
