/// Memory usage estimator
/// Implements the memory estimation formula from the design document
class MemoryEstimator {
  /// Quantization factor mapping (weight compression ratio)
  static const Map<String, double> quantFactors = {
    'Q2_K': 0.3,    // 2-bit quantization
    'Q4_0': 0.5,    // 4-bit standard quantization
    'Q4_K_M': 0.6,  // 4-bit K-quant medium
    'Q4_K_S': 0.55, // 4-bit K-quant small
    'Q5_K_M': 0.7,  // 5-bit K-quant medium
    'Q5_K_S': 0.65, // 5-bit K-quant small
    'Q6_K': 0.8,    // 6-bit K-quant
    'Q8_0': 1.0,    // 8-bit quantization
    'FP16': 2.0,    // Half-precision floating point
    'FP32': 4.0,    // Full-precision floating point
  };

  /// KV cache factor (GB / token / B)
  /// Based on empirical values: the KV cache per token is about 0.000016 of the parameter count
  static const double kvFactor = 0.000016;

  /// Runtime overhead (GB)
  /// Includes: system overhead, temporary buffers, other data structures
  static const double overhead = 2.0;

  /// Estimate memory usage
  /// 
  /// Formula (see the design document):
  /// ```
  /// estimatedRAMGB = 
  ///   paramsB * quantFactor +           // weight memory
  ///   contextLen * kvFactor * paramsB + // KV Cache
  ///   overhead                          // runtime overhead
  /// ```
  /// 
  /// Parameters:
  ///   paramsB: number of parameters (B)
  ///   quantization: quantization scheme (such as 'Q4_K_M')
  ///   contextLen: context length (tokens), default 4096
  /// 
  /// Returns: estimated memory usage (GB)
  static double estimate({
    required double paramsB,
    required String quantization,
    int contextLen = 4096,
  }) {
    // 1. get the quantization factor (default 0.6 for unknown quantizations)
    final quantFactor = quantFactors[quantization] ?? 0.6;

    // 2. compute the weight memory
    final weightsGB = paramsB * quantFactor;

    // 3. compute the KV cache memory
    final kvCacheGB = contextLen * kvFactor * paramsB;

    // 4. total memory = weights + KV cache + overhead
    final totalRAM = weightsGB + kvCacheGB + overhead;

    return totalRAM;
  }

  /// Estimate memory usage at specific context lengths (batch)
  /// 
  /// Parameters:
  ///   paramsB: number of parameters (B)
  ///   quantization: quantization scheme
  ///   contextLengths: list of context lengths
  /// 
  /// Returns: Map<contextLen, estimatedRAM>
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

  /// Derive the maximum context length from the available memory
  /// 
  /// Parameters:
  ///   availableRAM: available memory (GB)
  ///   paramsB: number of parameters (B)
  ///   quantization: quantization scheme
  /// 
  /// Returns: maximum context length (tokens)
  static int estimateMaxContext({
    required double availableRAM,
    required double paramsB,
    required String quantization,
  }) {
    final quantFactor = quantFactors[quantization] ?? 0.6;
    final weightsGB = paramsB * quantFactor;
    
    // Memory available for the KV cache
    final availableForKV = availableRAM - weightsGB - overhead;
    
    if (availableForKV <= 0) return 0;
    
    // Derive contextLen backwards
    // kvCacheGB = contextLen * kvFactor * paramsB
    // contextLen = kvCacheGB / (kvFactor * paramsB)
    final maxContext = (availableForKV / (kvFactor * paramsB)).floor();
    
    return maxContext.clamp(0, 128000); // Cap the maximum value
  }
}

