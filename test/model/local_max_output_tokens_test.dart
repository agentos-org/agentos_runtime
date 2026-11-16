import 'package:agentos_runtime/src/model/local_max_output_tokens.dart';
import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:test/test.dart';

void main() {
  group('defaultChatMaxOutputTokens', () {
    test('小上下文（<= 8192）取 1/2，推理与否一致', () {
      expect(defaultChatMaxOutputTokens(512), 256);
      expect(defaultChatMaxOutputTokens(4096), 2048);
      expect(defaultChatMaxOutputTokens(8192), 4096);
      expect(defaultChatMaxOutputTokens(4096, reasoning: true), 2048);
      expect(defaultChatMaxOutputTokens(8192, reasoning: true), 4096);
    });

    test('大上下文：普通模型取 1/4，推理模型取 1/2', () {
      expect(defaultChatMaxOutputTokens(32768), 8192);
      expect(defaultChatMaxOutputTokens(32768, reasoning: true), 16384);
    });

    test('超大上下文封顶 32768', () {
      expect(defaultChatMaxOutputTokens(131072), 32768);
      expect(defaultChatMaxOutputTokens(131072, reasoning: true), 32768);
      expect(defaultChatMaxOutputTokens(1048576, reasoning: true),
          kLocalChatMaxOutputTokensCap);
    });

    test('极小上下文至少为 1', () {
      expect(defaultChatMaxOutputTokens(1), 1);
      expect(defaultChatMaxOutputTokens(2), 1);
      expect(defaultChatMaxOutputTokens(0), 1);
    });

    test('非 2 的幂上下文向下取整', () {
      expect(defaultChatMaxOutputTokens(10003), 2500);
      expect(defaultChatMaxOutputTokens(10003, reasoning: true), 5001);
      expect(defaultChatMaxOutputTokens(5), 2);
    });
  });

  group('localMaxOutputTokens', () {
    test('非 chat 任务不返回', () {
      for (final task in [
        ModelTask.embedding,
        ModelTask.asr,
        ModelTask.tts,
        ModelTask.decision,
      ]) {
        expect(
          localMaxOutputTokens(
            task: task,
            configured: 4096,
            contextSize: 8192,
          ),
          isNull,
          reason: task.name,
        );
        expect(
          localMaxOutputTokens(task: task, contextSize: 8192),
          isNull,
          reason: task.name,
        );
      }
    });

    test('chat 没有配置值（如手动导入）时用按上下文推算的默认值', () {
      expect(
        localMaxOutputTokens(task: ModelTask.chat, contextSize: 4096),
        2048,
      );
      expect(
        localMaxOutputTokens(
          task: ModelTask.chat,
          contextSize: 32768,
          reasoning: true,
        ),
        16384,
      );
    });

    test('chat 配置值作为上限：调大上下文不会超过它', () {
      // The configured upper bound is 4096 and the context is raised to 131072: the default is 32768, so the smaller configured upper bound is taken.
      expect(
        localMaxOutputTokens(
          task: ModelTask.chat,
          configured: 4096,
          contextSize: 131072,
        ),
        4096,
      );
    });

    test('chat 调小上下文会自动压低', () {
      // Configured 16384 (a reasoning model at a 32768 context), and the context is lowered to 4096.
      expect(
        localMaxOutputTokens(
          task: ModelTask.chat,
          configured: 16384,
          contextSize: 4096,
          reasoning: true,
        ),
        2048,
      );
    });

    test('上下文未知时只返回配置值', () {
      expect(
        localMaxOutputTokens(task: ModelTask.chat, configured: 8192),
        8192,
      );
      expect(localMaxOutputTokens(task: ModelTask.chat), isNull);
    });
  });
}
