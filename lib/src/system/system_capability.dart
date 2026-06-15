import 'system_info_service.dart';

/// 加速后端类型
enum Backend {
  cpu,   // 纯 CPU
  metal, // Apple Metal（macOS）
  cuda;  // NVIDIA CUDA（Windows/Linux）

  /// 显示名称
  String get displayName {
    switch (this) {
      case Backend.cpu:
        return 'CPU';
      case Backend.metal:
        return 'Metal';
      case Backend.cuda:
        return 'CUDA';
    }
  }
}

/// RAM 等级
enum RAMTier {
  low,    // < 8GB
  medium, // 8-16GB
  high,   // 16-32GB
  ultra;  // >= 32GB

  /// 显示名称
  String get displayName {
    switch (this) {
      case RAMTier.low:
        return '低内存';
      case RAMTier.medium:
        return '中等内存';
      case RAMTier.high:
        return '高内存';
      case RAMTier.ultra:
        return '超大内存';
    }
  }
}

/// 系统能力抽象
/// 将 SystemInfo 映射为推荐系统所需的能力描述
class SystemCapability {
  /// 操作系统（'macos', 'windows', 'linux'）
  final String os;

  /// CPU 架构（'arm64', 'x64'）
  final String arch;

  /// 系统内存（GB）
  final double ramGB;

  /// 加速后端
  final Backend backend;

  /// RAM 等级
  final RAMTier ramTier;

  /// CPU 核心数
  final int cpuCores;

  /// 是否支持 SIMD（AVX2/NEON 等）
  final bool hasSIMD;

  const SystemCapability({
    required this.os,
    required this.arch,
    required this.ramGB,
    required this.backend,
    required this.ramTier,
    required this.cpuCores,
    required this.hasSIMD,
  });

  /// 从 SystemInfo 转换
  factory SystemCapability.fromSystemInfo(SystemInfo info) {
    // 1. 映射 OS
    final os = _mapOS(info.os);

    // 2. 映射架构
    final arch = _mapArch(info.arch);

    // 3. 检测 backend
    final backend = _detectBackend(info);

    // 4. 计算 RAM 等级
    final ramTier = _calculateRAMTier(info.totalMemoryGB);

    // 5. 检测 SIMD
    final hasSIMD = info.simdSupport.hasAVX2 || 
                    info.simdSupport.hasAVX || 
                    info.simdSupport.hasNEON;

    return SystemCapability(
      os: os,
      arch: arch,
      ramGB: info.totalMemoryGB,
      backend: backend,
      ramTier: ramTier,
      cpuCores: info.cpuCores,
      hasSIMD: hasSIMD,
    );
  }

  /// 映射操作系统
  static String _mapOS(OSType os) {
    switch (os) {
      case OSType.macOS:
        return 'macos';
      case OSType.windows:
        return 'windows';
      case OSType.linux:
        return 'linux';
      default:
        return 'unknown';
    }
  }

  /// 映射 CPU 架构
  static String _mapArch(CPUArch arch) {
    switch (arch) {
      case CPUArch.arm64:
        return 'arm64';
      case CPUArch.x86_64:
        return 'x64';
      default:
        return 'unknown';
    }
  }

  /// 检测加速后端
  static Backend _detectBackend(SystemInfo info) {
    // Apple Silicon 默认使用 Metal
    if (info.isAppleSilicon) {
      return Backend.metal;
    }

    // TODO: 检测 NVIDIA GPU（需要系统调用）
    // 暂时默认 CPU
    return Backend.cpu;
  }

  /// 计算 RAM 等级
  static RAMTier _calculateRAMTier(double ramGB) {
    if (ramGB < 8) return RAMTier.low;
    if (ramGB < 16) return RAMTier.medium;
    if (ramGB < 32) return RAMTier.high;
    return RAMTier.ultra;
  }

  /// 获取推荐的量化方案列表（优先级排序）
  List<String> getRecommendedQuantizations() {
    return QuantRecommender.recommend(backend, ramTier);
  }

  /// 获取最大可承载模型参数规模（B）
  double getMaxModelSizeB() {
    // 基于内存和量化的粗略估算
    // 假设使用 Q4_K_M (0.6 factor)
    // 预留 4GB 系统内存和 2GB overhead
    final availableRAM = (ramGB - 6).clamp(2, ramGB);
    
    // Q4_K_M: 7B 模型约需 5-6GB
    // 近似公式: maxB = availableRAM / 0.8
    return availableRAM / 0.8;
  }

  /// 是否为 Apple Silicon
  bool get isAppleSilicon => os == 'macos' && arch == 'arm64';

  @override
  String toString() {
    return 'SystemCapability(os: $os, arch: $arch, ramGB: $ramGB, '
        'backend: ${backend.name}, ramTier: ${ramTier.name})';
  }
}

/// 量化方案推荐器
class QuantRecommender {
  /// 根据 backend 和 RAM 等级推荐量化方案
  /// 
  /// 返回按优先级排序的量化列表
  static List<String> recommend(Backend backend, RAMTier ramTier) {
    // Metal 后端推荐
    if (backend == Backend.metal) {
      switch (ramTier) {
        case RAMTier.ultra:
          return ['Q8_0', 'Q6_K', 'Q5_K_M', 'Q4_K_M'];
        case RAMTier.high:
          return ['Q6_K', 'Q5_K_M', 'Q4_K_M', 'Q8_0'];
        case RAMTier.medium:
          return ['Q4_K_M', 'Q5_K_M', 'Q4_0'];
        case RAMTier.low:
          return ['Q4_0', 'Q2_K'];
      }
    }

    // CUDA 后端推荐
    if (backend == Backend.cuda) {
      switch (ramTier) {
        case RAMTier.ultra:
          return ['FP16', 'Q8_0', 'Q6_K'];
        case RAMTier.high:
          return ['Q8_0', 'Q6_K', 'Q5_K_M'];
        case RAMTier.medium:
          return ['Q6_K', 'Q4_K_M', 'Q5_K_M'];
        case RAMTier.low:
          return ['Q4_K_M', 'Q4_0'];
      }
    }

    // CPU 后端推荐（保守）
    switch (ramTier) {
      case RAMTier.ultra:
        return ['Q4_K_M', 'Q5_K_M', 'Q6_K', 'Q8_0'];
      case RAMTier.high:
        return ['Q4_K_M', 'Q4_0', 'Q5_K_M'];
      case RAMTier.medium:
        return ['Q4_0', 'Q4_K_M', 'Q2_K'];
      case RAMTier.low:
        return ['Q2_K', 'Q4_0'];
    }
  }
}

