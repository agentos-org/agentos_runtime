import 'package:agentos_runtime/src/model/model_mirrors.dart';
import 'package:test/test.dart';

void main() {
  group('ModelMirrors.candidateUrls', () {
    const repoPath = 'unsloth/Qwen4-35B-A3B-GGUF';
    const nested = 'UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf';
    final original = 'https://hf-mirror.com/$repoPath/resolve/main/$nested';

    late List<ModelMirror> savedBackups;

    setUp(() => savedBackups = ModelMirrors.backups);
    tearDown(() => ModelMirrors.backups = savedBackups);

    test('an hf-mirror URL gets ModelScope and AI Fast Hub as backups, in that order', () {
      expect(ModelMirrors.candidateUrls(original), [
        original,
        'https://modelscope.cn/models/$repoPath/resolve/master/$nested',
        'https://aifasthub.com/$repoPath/resolve/main/$nested',
      ]);
    });

    test('a file in the repository root is addressed the same way', () {
      expect(
        ModelMirrors.candidateUrls('https://hf-mirror.com/$repoPath/resolve/main/mmproj-F16.gguf'),
        [
          'https://hf-mirror.com/$repoPath/resolve/main/mmproj-F16.gguf',
          'https://modelscope.cn/models/$repoPath/resolve/master/mmproj-F16.gguf',
          'https://aifasthub.com/$repoPath/resolve/main/mmproj-F16.gguf',
        ],
      );
    });

    test('a query string is kept for Hugging Face style sources and dropped for ModelScope', () {
      final url = 'https://hf-mirror.com/$repoPath/resolve/main/a.gguf?download=true';
      expect(ModelMirrors.candidateUrls(url), [
        url,
        'https://modelscope.cn/models/$repoPath/resolve/master/a.gguf',
        'https://aifasthub.com/$repoPath/resolve/main/a.gguf?download=true',
      ]);
    });

    test('a pinned revision has no ModelScope counterpart and is skipped there', () {
      final url = 'https://hf-mirror.com/$repoPath/resolve/0123abcd/a.gguf';
      expect(ModelMirrors.candidateUrls(url), [
        url,
        'https://aifasthub.com/$repoPath/resolve/0123abcd/a.gguf',
      ]);
    });

    test('the source of the original URL is never listed twice', () {
      final onAiFastHub = 'https://aifasthub.com/$repoPath/resolve/main/a.gguf';
      expect(ModelMirrors.candidateUrls(onAiFastHub), [
        onAiFastHub,
        'https://modelscope.cn/models/$repoPath/resolve/master/a.gguf',
      ]);
    });

    test('the official host is recognised as a Hugging Face style source too', () {
      final url = 'https://huggingface.co/$repoPath/resolve/main/a.gguf';
      expect(ModelMirrors.candidateUrls(url), hasLength(3));
      expect(ModelMirrors.candidateUrls(url).first, url);
    });

    test('URLs that are not Hugging Face style file URLs have no alternatives', () {
      const others = [
        'https://github.com/ggml-org/llama.cpp/releases/download/b1/a.gguf',
        'https://example.com/$repoPath/resolve/main/a.gguf',
        'https://hf-mirror.com/api/models/$repoPath',
        'ftp://hf-mirror.com/$repoPath/resolve/main/a.gguf',
        'not a url',
        '',
      ];
      for (final url in others) {
        expect(ModelMirrors.candidateUrls(url), [url], reason: url);
      }
    });

    test('the backup list can be replaced or emptied', () {
      ModelMirrors.backups = const [ModelMirrors.aiFastHub];
      expect(ModelMirrors.candidateUrls(original), [
        original,
        'https://aifasthub.com/$repoPath/resolve/main/$nested',
      ]);

      ModelMirrors.backups = const [];
      expect(ModelMirrors.candidateUrls(original), [original]);
      expect(ModelMirrors.fallbackUrls(original), isEmpty);
    });

    test('fallbackUrls returns everything after the original', () {
      expect(ModelMirrors.fallbackUrls(original), [
        'https://modelscope.cn/models/$repoPath/resolve/master/$nested',
        'https://aifasthub.com/$repoPath/resolve/main/$nested',
      ]);
    });
  });
}
