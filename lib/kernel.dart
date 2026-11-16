/// Entry point re-exporting the public API of agentos-kernel
///
/// For use by hosts (agentos_desktop / agentos_embedding), so hosts do not need to depend on the
/// the agentos-kernel package. The kernel barrel only exports the KernelService /
/// KernelAdminService facades and the models of each module, so re-exporting the whole package is safe.
library;

export 'package:agentos_kernel/agentos_kernel.dart';
