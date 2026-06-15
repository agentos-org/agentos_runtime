/// runtime 国际化适配层
///
/// 迁移自桌面端的服务代码大量使用 GetX 的 `'key'.tr` / `'key'.trParams(...)`。
/// runtime 不依赖 Flutter/GetX，这里提供同名扩展，由宿主注入真正的翻译函数：
/// - desktop: `RuntimeI18n.translator = (key, params) => params == null ? key.tr : key.trParams(params);`
/// - embedding: 保持默认（原样返回 key，可选注入英文文案表）
library;

/// 翻译函数签名
typedef RuntimeTranslator = String Function(
  String key, [
  Map<String, String>? params,
]);

/// runtime 全局翻译入口
class RuntimeI18n {
  RuntimeI18n._();

  /// 默认实现：原样返回 key，并做参数插值（@param 语法，与 GetX 一致）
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

/// 与 GetX 同名的字符串翻译扩展
extension RuntimeTrString on String {
  /// 翻译当前 key
  String get tr => RuntimeI18n.translate(this);

  /// 带参数翻译当前 key
  String trParams(Map<String, String> params) =>
      RuntimeI18n.translate(this, params);
}
