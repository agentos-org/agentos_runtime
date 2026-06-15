/// Flutter foundation 兼容层
///
/// 迁移自桌面端的服务代码使用了 `kDebugMode` / `debugPrint`，
/// 此处提供纯 Dart 等价实现，避免依赖 Flutter。
library;

/// 是否为调试模式（assert 仅在 debug/JIT 下启用）
final bool kDebugMode = () {
  var debug = false;
  assert(() {
    debug = true;
    return true;
  }());
  return debug;
}();

/// debugPrint 纯 Dart 等价实现
void debugPrint(String? message, {int? wrapWidth}) {
  if (message != null) {
    // ignore: avoid_print
    print(message);
  }
}
