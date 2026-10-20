import 'package:agentos_runtime/src/model/custom_model_id.dart';
import 'package:test/test.dart';

void main() {
  final fixedNow = DateTime.fromMillisecondsSinceEpoch(1760000000000);

  String generate({
    String task = 'chat',
    String name = 'gpt-4o',
    String baseUrl = 'https://api.example.test/v1',
    Set<String> taken = const {},
    int maxAttempts = 16,
  }) {
    return generateCustomModelId(
      task: task,
      name: name,
      baseUrl: baseUrl,
      taken: taken,
      now: fixedNow,
      maxAttempts: maxAttempts,
    );
  }

  group('generateCustomModelId', () {
    test('生成 12 位小写 hex', () {
      expect(generate(), matches(RegExp(r'^[0-9a-f]{12}$')));
    });

    test('相同输入与时间戳得到相同结果（可复现）', () {
      expect(generate(), generate());
    });

    test('task / name / baseUrl / 时间戳任一不同都会得到不同 id', () {
      final base = generate();
      expect(generate(task: 'embedding'), isNot(base));
      expect(generate(name: 'other'), isNot(base));
      expect(generate(baseUrl: 'https://other.example.test/v1'), isNot(base));
      expect(
        generateCustomModelId(
          task: 'chat',
          name: 'gpt-4o',
          baseUrl: 'https://api.example.test/v1',
          taken: const {},
          now: fixedNow.add(const Duration(milliseconds: 1)),
        ),
        isNot(base),
      );
    });

    test('首选 id 已被占用时加盐重试，得到一个不在 taken 里的 id', () {
      final first = generate();
      final second = generate(taken: {first});
      expect(second, isNot(first));
      expect(second, matches(RegExp(r'^[0-9a-f]{12}$')));

      final third = generate(taken: {first, second});
      expect({first, second}, isNot(contains(third)));
    });

    test('重试次数用尽时抛出 StateError，而不是死循环或返回冲突 id', () {
      final first = generate();
      expect(
        () => generate(taken: {first}, maxAttempts: 1),
        throwsA(isA<StateError>()),
      );
    });

    test('已占用集合里与 id 无关的条目不影响结果', () {
      expect(generate(taken: {'something@com.a', 'other'}), generate());
    });
  });
}
