import 'dart:io';

/// System information service
/// Detects information such as CPU, memory and operating system, used to choose suitable models and inference configuration
class SystemInfoService {
  static SystemInfoService? _instance;
  static SystemInfoService get instance => _instance ??= SystemInfoService._();
  
  SystemInfoService._();

  SystemInfo? _cachedInfo;

  /// Get the system information (with caching)
  Future<SystemInfo> getSystemInfo() async {
    if (_cachedInfo != null) return _cachedInfo!;
    _cachedInfo = await _detectSystemInfo();
    return _cachedInfo!;
  }

  /// Refresh the system information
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
    // Dart has no direct API for the CPU architecture, so it is determined from the platform
    if (Platform.isMacOS) {
      // On macOS it is determined through uname
      final result = Process.runSync('uname', ['-m']);
      final arch = result.stdout.toString().trim();
      if (arch == 'arm64') return CPUArch.arm64;
      if (arch == 'x86_64') return CPUArch.x86_64;
    }
    
    if (Platform.isWindows) {
      // On Windows it is determined through environment variables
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
    
    return CPUArch.x86_64; // Assume x86_64 by default
  }

  Future<double> _detectTotalMemory() async {
    try {
      if (Platform.isMacOS) {
        final result = await Process.run('sysctl', ['-n', 'hw.memsize']);
        final bytes = int.tryParse(result.stdout.toString().trim()) ?? 0;
        return bytes / (1024 * 1024 * 1024); // Convert to GB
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
          return kb / (1024 * 1024); // Convert kB to GB
        }
      }
    } catch (e) {
      // Detection failed, return the default value
    }
    return 8.0; // Default 8GB
  }

  Future<SIMDSupport> _detectSIMDSupport() async {
    try {
      if (Platform.isMacOS) {
        final result = await Process.run('sysctl', ['-n', 'machdep.cpu.features']);
        final features = result.stdout.toString().toUpperCase();
        
        // Apple Silicon natively supports NEON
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
        // Detecting CPU features on Windows is complicated, so it is simplified here
        // Most modern Windows machines support AVX2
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
      // Detection failed
    }
    
    // Return a conservative configuration by default
    return SIMDSupport(
      hasAVX2: false,
      hasAVX: false,
      hasSSE42: true,
      hasNEON: false,
      hasMetal: false,
    );
  }

  /// Detect Vulkan GPU acceleration support
  /// Determined by checking whether vulkan-1.dll exists on the system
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
    return 'Q2_K'; // Low-memory device
  }

  String _getRecommendedModelSize(double memoryGB) {
    if (memoryGB >= 32) return '13B';
    if (memoryGB >= 16) return '7B-8B';
    if (memoryGB >= 8) return '3B-7B';
    return '1B-3B'; // Low-memory device
  }

  /// Get the recommended llama.cpp binary directory name
  /// 
  /// Directory naming rule: {os}-{arch}[-{acceleration}]
  /// For example: macos-arm64-metal, windows-x64-avx2, linux-arm64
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

  /// Get the llama-server binary file name (without the path)
  String getBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'llama-server.exe';
    }
    return 'llama-server';
  }

  /// Get the llama-server binary directory name (with the llama prefix)
  /// 
  /// Directory naming rule: llama/{os}-{arch}[-{acceleration}]
  /// For example: llama/macos-arm64-metal, llama/windows-x64, llama/windows-x64-vulkan
  /// 
  /// On Windows, the vulkan-accelerated version is preferred when Vulkan is supported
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

  /// Get the whisper-server binary directory name
  /// 
  /// Directory naming rule: whisper/{os}-{arch}[-{acceleration}]
  /// For example: whisper/macos-arm64-metal, whisper/windows-x64
  String getWhisperBinaryDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    return 'whisper/$platformDir';
  }

  /// Get the whisper-server binary file name (without the path)
  String getWhisperBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'whisper-server.exe';
    }
    return 'whisper-server';
  }

  /// Get the qwen3-tts-server binary directory name
  ///
  /// Directory naming rule: qwen3-tts/{os}-{arch}[-{acceleration}]
  /// For example: qwen3-tts/macos-arm64-metal, qwen3-tts/windows-x64
  String getTtsBinaryDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    return 'qwen3-tts/$platformDir';
  }

  /// Get the qwen3-tts-server binary file name (without the path)
  String getTtsBinaryName(SystemInfo info) {
    if (info.os == OSType.windows) {
      return 'qwen3-tts-server.exe';
    }
    return 'qwen3-tts-server';
  }

  /// Get the Sherpa-ONNX model directory name
  /// 
  /// Directory naming rule: sherpa-onnx/{os}-{arch}
  /// For example: sherpa-onnx/macos-arm64, sherpa-onnx/windows-x86_64
  String getSherpaOnnxModelDirectory(SystemInfo info) {
    final platformDir = getBinaryDirectory(info);
    // Remove the accelerator suffix, keeping only os-arch
    final parts = platformDir.split('-');
    String osArch;
    if (parts.length >= 2) {
      osArch = '${parts[0]}-${parts[1]}';
    } else {
      osArch = platformDir;
    }
    return 'sherpa-onnx/$osArch';
  }

  /// Check whether the system meets the minimum requirements
  bool meetsMinimumRequirements(SystemInfo info) {
    // Minimum requirement: 4GB of memory
    return info.totalMemoryGB >= 4;
  }

  /// Get the performance expectation description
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

/// Operating system type
enum OSType {
  macOS,
  windows,
  linux,
  unknown,
}

/// CPU architecture
enum CPUArch {
  x86_64,
  arm64,
  unknown,
}

/// SIMD instruction set support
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

/// System information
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

