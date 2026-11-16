import 'system_info_service.dart';

/// Acceleration backend type
enum Backend {
  cpu,   // Pure CPU
  metal, // Apple Metal (macOS)
  cuda;  // NVIDIA CUDA (Windows/Linux)

  /// Display name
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

/// RAM tier
enum RAMTier {
  low,    // < 8GB
  medium, // 8-16GB
  high,   // 16-32GB
  ultra;  // >= 32GB

  /// Display name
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

/// System capability abstraction
/// Maps SystemInfo to the capability description needed by the recommendation system
class SystemCapability {
  /// Operating system ('macos', 'windows', 'linux')
  final String os;

  /// CPU architecture ('arm64', 'x64')
  final String arch;

  /// System memory (GB)
  final double ramGB;

  /// Acceleration backend
  final Backend backend;

  /// RAM tier
  final RAMTier ramTier;

  /// Number of CPU cores
  final int cpuCores;

  /// Whether SIMD is supported (AVX2/NEON, etc.)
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

  /// Convert from SystemInfo
  factory SystemCapability.fromSystemInfo(SystemInfo info) {
    // 1. map the OS
    final os = _mapOS(info.os);

    // 2. map the architecture
    final arch = _mapArch(info.arch);

    // 3. detect the backend
    final backend = _detectBackend(info);

    // 4. compute the RAM tier
    final ramTier = _calculateRAMTier(info.totalMemoryGB);

    // 5. detect SIMD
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

  /// Map the operating system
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

  /// Map the CPU architecture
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

  /// Detect the acceleration backend
  static Backend _detectBackend(SystemInfo info) {
    // Apple Silicon uses Metal by default
    if (info.isAppleSilicon) {
      return Backend.metal;
    }

    // TODO: detect NVIDIA GPUs (requires system calls)
    // Default to CPU for now
    return Backend.cpu;
  }

  /// Compute the RAM tier
  static RAMTier _calculateRAMTier(double ramGB) {
    if (ramGB < 8) return RAMTier.low;
    if (ramGB < 16) return RAMTier.medium;
    if (ramGB < 32) return RAMTier.high;
    return RAMTier.ultra;
  }

  /// Get the list of recommended quantization schemes (sorted by priority)
  List<String> getRecommendedQuantizations() {
    return QuantRecommender.recommend(backend, ramTier);
  }

  /// Get the maximum model parameter scale that can be supported (B)
  double getMaxModelSizeB() {
    // A rough estimate based on memory and quantization
    // Assume Q4_K_M is used (0.6 factor)
    // Reserve 4GB of system memory and 2GB of overhead
    final availableRAM = (ramGB - 6).clamp(2, ramGB);
    
    // Q4_K_M: a 7B model needs about 5-6GB
    // Approximate formula: maxB = availableRAM / 0.8
    return availableRAM / 0.8;
  }

  /// Whether it is Apple Silicon
  bool get isAppleSilicon => os == 'macos' && arch == 'arm64';

  @override
  String toString() {
    return 'SystemCapability(os: $os, arch: $arch, ramGB: $ramGB, '
        'backend: ${backend.name}, ramTier: ${ramTier.name})';
  }
}

/// Quantization scheme recommender
class QuantRecommender {
  /// Recommends quantization schemes according to the backend and RAM tier
  /// 
  /// Returns a list of quantizations sorted by priority
  static List<String> recommend(Backend backend, RAMTier ramTier) {
    // Metal backend recommendation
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

    // CUDA backend recommendation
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

    // CPU backend recommendation (conservative)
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

