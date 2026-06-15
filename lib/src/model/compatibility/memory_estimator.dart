/// 内存占用估算器
/// 实现设计方案中的内存估算公式
class MemoryEstimator {
  /// 量化因子映射（权重压缩比例）
  static const Map<String, double> quantFactors = {
    'Q2_K': 0.3,    // 2-bit 量化
    'Q4_0': 0.5,    // 4-bit 标准量化
    'Q4_K_M': 0.6,  // 4-bit K-quant 中等
    'Q4_K_S': 0.55, // 4-bit K-quant 小
    'Q5_K_M': 0.7,  // 5-bit K-quant 中等
    'Q5_K_S': 0.65, // 5-bit K-quant 小
    'Q6_K': 0.8,    // 6-bit K-quant
    'Q8_0': 1.0,    // 8-bit 量化
    'FP16': 2.0,    // 半精度浮点
    'FP32': 4.0,    // 全精度浮点
  };

  /// KV Cache 因子（GB / token / B）
  /// 根据经验值：每个 token 的 KV cache 约为参数量的 0.000016
  static const double kvFactor = 0.000016;

  /// 运行时开销（GB）
  /// 包含：系统开销、临时缓冲区、其他数据结构
  static const double overhead = 2.0;

  /// 估算内存占用
  /// 
  /// 公式（参考设计方案）:
  /// ```
  /// estimatedRAMGB = 
  ///   paramsB * quantFactor +           // 权重内存
  ///   contextLen * kvFactor * paramsB + // KV Cache
  ///   overhead                          // 运行时开销
  /// ```
  /// 
  /// 参数:
  ///   paramsB: 参数量（B）
  ///   quantization: 量化方案（如 'Q4_K_M'）
  ///   contextLen: 上下文长度（tokens），默认 4096
  /// 
  /// 返回: 估算内存占用（GB）
  static double estimate({
    required double paramsB,
    required String quantization,
    int contextLen = 4096,
  }) {
    // 1. 获取量化因子（默认 0.6 用于未知量化）
    final quantFactor = quantFactors[quantization] ?? 0.6;

    // 2. 计算权重内存
    final weightsGB = paramsB * quantFactor;

    // 3. 计算 KV Cache 内存
    final kvCacheGB = contextLen * kvFactor * paramsB;

    // 4. 总内存 = 权重 + KV Cache + 开销
    final totalRAM = weightsGB + kvCacheGB + overhead;

    return totalRAM;
  }

  /// 估算特定上下文长度下的内存占用（批量）
  /// 
  /// 参数:
  ///   paramsB: 参数量（B）
  ///   quantization: 量化方案
  ///   contextLengths: 上下文长度列表
  /// 
  /// 返回: Map<contextLen, estimatedRAM>
  static Map<int, double> estimateBatch({
    required double paramsB,
    required String quantization,
    required List<int> contextLengths,
  }) {
    final results = <int, double>{};
    
    for (final contextLen in contextLengths) {
      results[contextLen] = estimate(
        paramsB: paramsB,
        quantization: quantization,
        contextLen: contextLen,
      );
    }
    
    return results;
  }

  /// 根据可用内存反推最大上下文长度
  /// 
  /// 参数:
  ///   availableRAM: 可用内存（GB）
  ///   paramsB: 参数量（B）
  ///   quantization: 量化方案
  /// 
  /// 返回: 最大上下文长度（tokens）
  static int estimateMaxContext({
    required double availableRAM,
    required double paramsB,
    required String quantization,
  }) {
    final quantFactor = quantFactors[quantization] ?? 0.6;
    final weightsGB = paramsB * quantFactor;
    
    // 可用于 KV Cache 的内存
    final availableForKV = availableRAM - weightsGB - overhead;
    
    if (availableForKV <= 0) return 0;
    
    // 反推 contextLen
    // kvCacheGB = contextLen * kvFactor * paramsB
    // contextLen = kvCacheGB / (kvFactor * paramsB)
    final maxContext = (availableForKV / (kvFactor * paramsB)).floor();
    
    return maxContext.clamp(0, 128000); // 限制最大值
  }
}

