/// agentos-kernel 公共 API 转发入口
///
/// 供宿主（agentos_desktop / agentos_embedding）使用，使宿主无需直接依赖
/// agentos-kernel 包。kernel 的 barrel 只导出 KernelService /
/// KernelAdminService 门面与各模块 model，整包转发是安全的。
library;

export 'package:agentos_kernel/agentos_kernel.dart';
