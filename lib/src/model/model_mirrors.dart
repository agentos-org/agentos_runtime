/// Alternative download sources for model files hosted on Hugging Face.
///
/// The built-in model catalog points every file at one Hugging Face compatible mirror (`hf-mirror.com`). That single
/// source is regularly throttled or unreachable, which is a real problem for multi-gigabyte GGUF files. [ModelMirrors]
/// turns such a URL into an ordered list of candidate URLs for the same file, so that `DownloadTask` can fail over to
/// another source and keep resuming the same partial file.
///
/// Every backup serves byte-identical files (verified with identical sizes and content hashes on the Qwen4 GGUFs), so
/// a partially downloaded file can be continued from any of them with a Range request.
library;

/// How a source lays out the URL of a file.
enum ModelMirrorKind {
  /// `{base}/{owner}/{repo}/resolve/{revision}/{path}` (Hugging Face and its proxies)
  huggingFace,

  /// `{base}/models/{owner}/{repo}/resolve/{revision}/{path}` with `master` as the default revision
  modelScope,
}

/// One place a Hugging Face hosted file can be downloaded from.
class ModelMirror {
  /// Scheme and host, without a trailing slash (for example `https://modelscope.cn`).
  final String baseUrl;
  final ModelMirrorKind kind;

  const ModelMirror(this.baseUrl, this.kind);

  String get host => Uri.parse(baseUrl).host.toLowerCase();

  /// URL of [filePath] (already percent-encoded, as found in the original URL) inside this source, or null when this
  /// source cannot address the file (a revision it has no equivalent for).
  String? buildUrl({
    required String owner,
    required String repo,
    required String revision,
    required String filePath,
    String query = '',
  }) {
    switch (kind) {
      case ModelMirrorKind.huggingFace:
        final suffix = query.isEmpty ? '' : '?$query';
        return '$baseUrl/$owner/$repo/resolve/$revision/$filePath$suffix';
      case ModelMirrorKind.modelScope:
        // Hugging Face's `main` is ModelScope's `master`; a pinned commit has no counterpart there.
        if (revision != 'main') return null;
        return '$baseUrl/models/$owner/$repo/resolve/master/$filePath';
    }
  }
}

/// Expands a model file URL into the ordered list of sources to try.
class ModelMirrors {
  ModelMirrors._();

  /// ModelScope: an independent hub with its own in-China CDN. It does not depend on the Hugging Face CDN at all,
  /// which makes it the best second source. It mirrors most (not all) repositories under the same `owner/repo` id.
  static const ModelMirror modelScope = ModelMirror(
    'https://modelscope.cn',
    ModelMirrorKind.modelScope,
  );

  /// AI Fast Hub: a Hugging Face compatible proxy that is operated independently of hf-mirror.com.
  static const ModelMirror aiFastHub = ModelMirror(
    'https://aifasthub.com',
    ModelMirrorKind.huggingFace,
  );

  /// Backup sources, tried in this order after the source of the original URL.
  ///
  /// Mutable so that tests (and hosts that want another set) can replace it; set it to an empty list to disable
  /// fail-over altogether.
  static List<ModelMirror> backups = const [modelScope, aiFastHub];

  /// Hosts whose URLs use the Hugging Face layout, so that they can be rewritten for another source.
  static const Set<String> _huggingFaceHosts = {
    'hf-mirror.com',
    'huggingface.co',
    'hf-cdn.sufy.com',
    'aifasthub.com',
  };

  static final RegExp _resolvePath = RegExp(r'^/([^/]+)/([^/]+)/resolve/([^/]+)/(.+)$');

  /// Candidate URLs for [url], the original first.
  ///
  /// A URL that is not a Hugging Face style file URL (another host, or a layout that is not
  /// `/{owner}/{repo}/resolve/{revision}/{path}`) is returned alone: it has no known alternative sources.
  static List<String> candidateUrls(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http')) {
      return [url];
    }
    final host = uri.host.toLowerCase();
    if (!_huggingFaceHosts.contains(host)) return [url];

    final match = _resolvePath.firstMatch(uri.path);
    if (match == null) return [url];

    final candidates = <String>[url];
    for (final mirror in backups) {
      // The original URL already points at this source
      if (mirror.host == host) continue;
      final candidate = mirror.buildUrl(
        owner: match.group(1)!,
        repo: match.group(2)!,
        revision: match.group(3)!,
        filePath: match.group(4)!,
        query: uri.query,
      );
      if (candidate != null && !candidates.contains(candidate)) {
        candidates.add(candidate);
      }
    }
    return candidates;
  }

  /// Backup URLs only (everything [candidateUrls] returns after the original).
  static List<String> fallbackUrls(String url) {
    final all = candidateUrls(url);
    return all.length > 1 ? all.sublist(1) : const [];
  }
}
