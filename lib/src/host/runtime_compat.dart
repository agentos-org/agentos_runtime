/// Flutter foundation compatibility layer
///
/// Service code migrated from the desktop uses `kDebugMode` / `debugPrint`,
/// so pure Dart equivalents are provided here to avoid depending on Flutter.
library;

/// Whether this is debug mode (assert is only enabled in debug/JIT)
final bool kDebugMode = () {
  var debug = false;
  assert(() {
    debug = true;
    return true;
  }());
  return debug;
}();

/// Pure Dart equivalent of debugPrint
void debugPrint(String? message, {int? wrapWidth}) {
  if (message != null) {
    // ignore: avoid_print
    print(message);
  }
}
