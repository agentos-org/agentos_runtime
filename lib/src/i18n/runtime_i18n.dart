/// Runtime internationalization adapter layer
///
/// Service code migrated from the desktop uses GetX's `'key'.tr` / `'key'.trParams(...)` extensively.
/// The runtime does not depend on Flutter/GetX, so extensions with the same names are provided here and the host injects the real translation function:
/// - desktop: `RuntimeI18n.translator = (key, params) => params == null ? key.tr : key.trParams(params);`
/// - embedding: keep the default (returns the key as is; an English text table may optionally be injected)
library;

/// Translation function signature
typedef RuntimeTranslator = String Function(
  String key, [
  Map<String, String>? params,
]);

/// Global translation entry point of the runtime
class RuntimeI18n {
  RuntimeI18n._();

  /// Default implementation: returns the key as is and interpolates parameters (@param syntax, same as GetX)
  static RuntimeTranslator translator = _defaultTranslate;

  static String _defaultTranslate(String key, [Map<String, String>? params]) {
    var result = key;
    if (params != null) {
      params.forEach((k, v) {
        result = result.replaceAll('@$k', v);
      });
    }
    return result;
  }

  static String translate(String key, [Map<String, String>? params]) =>
      translator(key, params);
}

/// String translation extension with the same names as GetX
extension RuntimeTrString on String {
  /// Translate the current key
  String get tr => RuntimeI18n.translate(this);

  /// Translate the current key with parameters
  String trParams(Map<String, String> params) =>
      RuntimeI18n.translate(this, params);
}
