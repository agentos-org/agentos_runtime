import 'dart:io';

/// 系统信息服务
/// 检测 CPU、内存、操作系统等信息，用于选择合适的模型和推理配置
class SystemInfoService {
  static SystemInfoService? _instance;
  static SystemInfoService get instance => _instance ??= SystemInfoService._();
  
  SystemInfoService._();

  SystemInfo? _cachedInfo;

  /// 获取系统信息（带缓存）
  Future<SystemInfo> getSystemInfo() async {
    if (_cachedInfo != null) return _cachedInfo!;
    _cachedInfo = await _detectSystemInfo();
    return _cachedInfo!;
  }

  /// 刷新系统信息
  Future<SystemInfo> refreshSystemInfo() async {
    _cachedInfo = await _detectSystemInfo();
    return _cachedInfo!;
  }

  Future<SystemInfo> _detectSystemInfo() async {
    final os = _detectOS();
    final arch = _detectArch();
    final cpuCores = Platform.numberOfProcessors;
    final totalMemoryGB = await _detectTotalMemory();
    final simdSupport = await _detectSIMDSupport();

    return SystemInfo(
      os: os,
      arch: arch,
      cpuCores: cpuCores,
      totalMemoryGB: totalMemoryGB,
      simdSupport: simdSupport,
      recommendedQuantization: _getRecommendedQuantization(totalMemoryGB),
      recommendedModelSize: _getRecommendedModelSize(totalMemoryGB),
    );
  }

  OSType _detectOS() {
    if (Platform.isMacOS) return OSType.macOS;
    if (Platform.isWindows) return OSType.windows;
    if (Platform.isLinux) return OSType.linux;
    return OSType.unknown;
  }

  CPUArch _detectArch() {
    // Dart 没有直接获取 CPU 架构的 API，通过平台判断
    if (Platform.isMacOS) {
      // macOS 上通过 uname 判断
      final result = Process.runSync('uname', ['-m']);
      final arch = result.stdout.toString().trim();
      if (arch == 'arm64') return CPUArch.arm64;
      if (arch == 'x86_64') return CPUArch.x86_64;
    }
    
    if (Platform.isWindows) {
      // Windows 通过环境变量判断
      final arch = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? '';
      if (arch == 'AMD64') return CPUArch.x86_64;
      if (arch == 'ARM64') return CPUArch.arm64;
    }
    
    if (Platform.isLinux) {
      final result = Process.runSync('uname', ['-m']);
      final arch = result.stdout.toString().trim();
      if (arch == 'aarch64' || arch == 'arm64') return CPUArch.arm64;
      if (arch == 'x86_64') return CPUArch.x86_64;
    }
    
    return CPUArch.x86_64; // 默认假设 x86_64
  }

  Future<double> _detectTotalMemory() async {
    try {
      if (Platform.isMacOS) {
        final result = await Process.run('sysctl', ['-n', 'hw.memsize']);
        final bytes = int.tryParse(result.stdout.toString().trim()) ?? 0;
        return bytes / (1024 * 1024 * 1024); // 转换为 GB
      }
      
      if (Platform.isWindows) {
        final result = await Process.run('wmic', ['computersystem', 'get', 'TotalPhysicalMemory']);
        final lines = result.stdout.toString().split('\n');
        for (final line in lines) {
          final bytes = int.tryParse(line.trim());
          if (bytes != null && bytes > 0) {
            return bytes / (1024 * 1024 * 1024);
          }
        }
      }
      
      if (Platform.isLinux) {
        final result = await Process.run('cat', ['/proc/meminfo']);
        final content = result.stdout.toString();
        final match = RegExp(r'MemTotal:\s+(\d+)\s+kB').firstMatch(content);
        if (match != null) {
          final kb = int.tryParse(match.group(1) ?? '0') ?? 0;
          return kb / (1024 * 1024); // kB 转 GB
        }
      }
    } catch (e) {
      // 检测失败，返回默认值
    }
    return 8.0; // 默认 8GB
  }

  Future<SIMDSupport> _detectSIMDSupport() async {
    try {
      if (Platform.isMacOS) {
        final result = await Process.run('sysctl', ['-n', 'machdep.cpu.features']);
        final features = result.stdout.toString().toUpperCase();
        
        // Apple Silicon 原生支持 NEON
        final archResult = Process.runSync('uname', ['-m']);
        if (archResult.stdout.toString().trim() == 'arm64') {
          return SIMDSupport(
            hasAVX2: false,
            hasAVX: false,
            hasSSE42: false,
            hasNEON: true,
            hasMetal: true,
          );
        }
        
        return SIMDSupport(
          hasAVX2: features.contains('AVX2'),
          hasAVX: features.contains('AVX'),
          hasSSE42: features.contains('SSE4.2') || features.contains('SSE4_2'),
          hasNEON: false,
          hasMetal: true,
        );
      }
      
      if (Platform.isWindows) {
        // Windows 上检测 CPU 特性较复杂，这里简化处理
        // 大多数现代 Windows 机器都支持 AVX2
        final hasVulkan = await _detectVulkanSupport();
        return SIMDSupport(
          hasAVX2: true,
          hasAVX: true,
          hasSSE42: true,
          hasNEON: false,
          hasMetal: false,
          hasVulkan: hasVulkan,
        );
      }
      
      if (Platform.isLinux) {
        final result = await Process.run('cat', ['/proc/cpuinfo']);
        final content = result.stdout.toString().toLowerCase();
        
        return SIMDSupport(
          hasAVX2: content.contains('avx2'),
          hasAVX: content.contains('avx'),
          hasSSE42: content.contains('sse4_2'),
          hasNEON: content.contains('neon'),
          hasMetal: false,
        );
      }
    } catch (e) {
      // 检测失败
    }
    
    // 默认返回保守配置
    return SIMDSupport(
      hasAVX2: false,
      hasAVX: false,
      hasSSE42: true,
      hasNEON: false,
      hasMetal: false,
    );
  }

  /// 检测 Vulkan GPU 加速支持
  /// 通过检查系统中是否存在 vulkan-1.dll 来判断
  Future<bool> _detectVulkanSupport() async {
    if (!Platform.isWindows) return false;
    try {
      final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      final vulkanDll = File('$systemRoot\\System32\\vulkan-1.dll');
      return vulkanDll.existsSync();
    } catch (e) {
      return false;
    }
  }

  String _getRecommendedQuantization(double memoryGB) {
    if (memoryGB >= 32) return 'Q5_K_M';
    if (memoryGB >= 16) return 'Q4_K_M';
    if (memoryGB >= 8) return 'Q4_0';
    return 'Q2_K'; // 低内存设备
  }

  String _getRecommendedModelSize(double memoryGB) {
    if (memoryGB >= 32) return '13B';
    if (memoryGB >= 16) return '7B-8B';
    if (memoryGB >= 8) return '3B-7B';
    return '1B-3B'; // 低内存设备
  }

  /// 获取推荐的 llama.cpp 二进制目录名称
  /// 
  /// 目录命名规则: {os}-{arch}[-{acceleration}]
  /// 例如: macos-arm64-metal, windows-x64-avx2, linux-arm64
  String getBinaryDirectory(SystemInfo info) {
    if (info.os == OSType.macOS) {
      if (info.arch == CPUArch.arm64) {
        return 'macos-arm64-metal'; // Apple Silicon with Metal
      }
      return 'macos-x86_64'; // Intel Mac
    }
    
    if (info.os == OSType.windows) {
      if (info.arch == CPUArch.arm64) {
        return 'windows-arm64';
      }
      return 'windows-x64';
    }
    
    if (info.os == OSType.linux) {
      if (info.arch == CPUArch.arm64) return 'linux-arm64';
      if (info.simdSupport.hasAVX2) return 'linux-x86_64-avx2';
      if (info.simdSupport.hasAVX) return 'linux-x86_64-avx';
      return 'linux-x86_64-sse';
    }
    
    return 'unknown';
  }

  /// 获取 llama-server 二进制文件名（不含路径）
  String getBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'llama-server.exe';
    }
    return 'llama-server';
  }

  /// 获取 llama-server 二进制目录名称（含 llama 前缀）
  /// 
  /// 目录命名规则: llama/{os}-{arch}[-{acceleration}]
  /// 例如: llama/macos-arm64-metal, llama/windows-x64, llama/windows-x64-vulkan
  /// 
  /// Windows 平台在支持 Vulkan 时优先使用 vulkan 加速版本
  String getLlamaBinaryDirectory(SystemInfo info) {
    if (info.os == OSType.windows && info.simdSupport.hasVulkan) {
      if (info.arch == CPUArch.arm64) {
        return 'llama/windows-arm64-vulkan';
      }
      return 'llama/windows-x64-vulkan';
    }
    final platformDir = getBinaryDirectory(info);
    return 'llama/$platformDir';
  }

  /// 获取 whisper-server 二进制目录名称
  /// 
  /// 目录命名规则: whisper/{os}-{arch}[-{acceleration}]
  /// 例如: whisper/macos-arm64-metal, whisper/windows-x64
  String getWhisperBinaryDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    return 'whisper/$platformDir';
  }

  /// 获取 whisper-server 二进制文件名（不含路径）
  String getWhisperBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'whisper-server.exe';
    }
    return 'whisper-server';
  }

  /// 获取 qwen3-tts-server 二进制目录名称
  ///
  /// 目录命名规则: qwen3-tts/{os}-{arch}[-{acceleration}]
  /// 例如: qwen3-tts/macos-arm64-metal, qwen3-tts/windows-x64
  String getTtsBinaryDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    return 'qwen3-tts/$platformDir';
  }

  /// 获取 qwen3-tts-server 二进制文件名（不含路径）
  String getTtsBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'qwen3-tts-server.exe';
    }
    return 'qwen3-tts-server';
  }

  /// 获取 Sherpa-ONNX 模型目录名称
  /// 
  /// 目录命名规则: sherpa-onnx/{os}-{arch}
  /// 例如: sherpa-onnx/macos-arm64, sherpa-onnx/windows-x86_64
  String getSherpaOnnxModelDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    // 移除加速器后缀，只保留 os-arch
    final parts = platformDir.split('-');
    String osArch;
    if (parts.length >= 2) {
      osArch = '${parts[0]}-${parts[1]}';
    } else {
      osArch = platformDir;
    }
    return 'sherpa-onnx/$osArch';
  }

  /// 检查系统是否满足最低要求
  bool meetsMinimumRequirements(SystemInfo info) {
    // 最低要求：4GB 内存
    return info.totalMemoryGB >= 4;
  }

  /// 获取性能预期描述
  String getPerformanceExpectation(SystemInfo info) {
    if (info.os == OSType.macOS && info.arch == CPUArch.arm64) {
      if (info.totalMemoryGB >= 16) {
        return '优秀 (25-40 tokens/s)';
      }
      return '良好 (15-25 tokens/s)';
    }
    
    if (info.simdSupport.hasAVX2) {
      if (info.totalMemoryGB >= 16) {
        return '良好 (10-20 tokens/s)';
      }
      return '一般 (8-15 tokens/s)';
    }
    
    return '较慢 (4-10 tokens/s)';
  }
}

/// 操作系统类型
enum OSType {
  macOS,
  windows,
  linux,
  unknown,
}

/// CPU 架构
enum CPUArch {
  x86_64,
  arm64,
  unknown,
}

/// SIMD 指令集支持
class SIMDSupport {
  final bool hasAVX2;
  final bool hasAVX;
  final bool hasSSE42;
  final bool hasNEON;
  final bool hasMetal;
  final bool hasVulkan;

  const SIMDSupport({
    required this.hasAVX2,
    required this.hasAVX,
    required this.hasSSE42,
    required this.hasNEON,
    required this.hasMetal,
    this.hasVulkan = false,
  });

  String get bestAvailable {
    if (hasMetal) return 'Metal';
    if (hasVulkan) return 'Vulkan';
    if (hasNEON) return 'NEON';
    if (hasAVX2) return 'AVX2';
    if (hasAVX) return 'AVX';
    if (hasSSE42) return 'SSE4.2';
    return 'Basic';
  }
}

/// 系统信息
class SystemInfo {
  final OSType os;
  final CPUArch arch;
  final int cpuCores;
  final double totalMemoryGB;
  final SIMDSupport simdSupport;
  final String recommendedQuantization;
  final String recommendedModelSize;

  const SystemInfo({
    required this.os,
    required this.arch,
    required this.cpuCores,
    required this.totalMemoryGB,
    required this.simdSupport,
    required this.recommendedQuantization,
    required this.recommendedModelSize,
  });

  String get osName {
    switch (os) {
      case OSType.macOS:
        return 'macOS';
      case OSType.windows:
        return 'Windows';
      case OSType.linux:
        return 'Linux';
      default:
        return '未知';
    }
  }

  String get archName {
    switch (arch) {
      case CPUArch.arm64:
        return 'ARM64';
      case CPUArch.x86_64:
        return 'x86_64';
      default:
        return '未知';
    }
  }

  String get memoryDisplay {
    return '${totalMemoryGB.toStringAsFixed(1)} GB';
  }

  bool get isAppleSilicon => os == OSType.macOS && arch == CPUArch.arm64;
}

