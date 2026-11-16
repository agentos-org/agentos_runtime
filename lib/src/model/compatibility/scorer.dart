import '../../system/system_capability.dart';
import '../model_solution.dart';

/// Recommendation scorer
/// Implements multi-dimensional scoring and label generation logic
class RecommendationScorer {
  /// Score (0-100)
  /// 
  /// Scoring dimensions (see the design document):
  /// 1. memory headroom (40 points) - how sufficient the RAM is
  /// 2. backend match (30 points) - how well the backend is optimized
  /// 3. quantization quality (20 points) - quality of the quantization scheme
  /// 4. model size fit (10 points) - whether the parameter scale is appropriate
  /// 
  /// Parameters:
  ///   solution: the model solution
  ///   capability: system capability
  /// 
  /// Returns: score (0-100)
  double score(ModelSolution solution, SystemCapability capability) {
    double totalScore = 0;

    // 1. memory headroom score (40 points)
    final ramMargin = capability.ramGB - solution.estimatedRAMGB;
    final ramMarginRatio = ramMargin / capability.ramGB;
    
    // The higher the headroom ratio, the higher the score
    // headroom >= 30%: full score 40
    // headroom 10-30%: 20-40 points
    // headroom < 10%: 0-20 points
    final ramScore = (ramMarginRatio * 40 / 0.3).clamp(0, 40);
    totalScore += ramScore;

    // 2. backend match score (30 points)
    if (solution.backend == capability.backend) {
      totalScore += 30; // Exact match
    } else {
      // Not matching but usable (e.g. Metal can degrade to CPU)
      totalScore += 10;
    }

    // 3. quantization quality score (20 points)
    final quantScore = _getQuantizationScore(solution.quantization);
    totalScore += quantScore;

    // 4. model size fit score (10 points)
    final idealSizeB = capability.getMaxModelSizeB();
    final sizeRatio = solution.paramsB / idealSizeB;
    
    if (sizeRatio >= 0.7 && sizeRatio <= 1.2) {
      // Ideal range: 70%-120%
      totalScore += 10;
    } else if (sizeRatio >= 0.5 && sizeRatio <= 1.5) {
      // Acceptable range: 50%-150%
      totalScore += 5;
    } else {
      // No match: too small or too large
      totalScore += 0;
    }

    return totalScore.clamp(0, 100);
  }

  /// Quantization scheme score (out of 20)
  /// 
  /// Scoring criteria:
  /// - high-quality quantization (Q8_0, Q6_K): 18-20 points
  /// - medium quality (Q5_K_M, Q4_K_M): 14-16 points
  /// - standard quality (Q4_0): 12 points
  /// - low quality (Q2_K): 8 points
  double _getQuantizationScore(String quantization) {
    const scores = <String, double>{
      'Q8_0': 20,
      'Q6_K': 18,
      'Q5_K_M': 16,
      'Q5_K_S': 15,
      'Q4_K_M': 14,
      'Q4_K_S': 13,
      'Q4_0': 12,
      'Q4_1': 12,
      'Q2_K': 8,
      'FP16': 20,
      'FP32': 20,
    };

    return scores[quantization] ?? 10; // Default 10 points
  }

  /// Generate the recommendation label
  /// 
  /// Label rules (see the design document):
  /// - recommended: memory headroom >= 4GB and score >= 70
  /// - runnable: memory headroom >= 2GB
  /// - notRecommended: memory headroom < 2GB
  /// 
  /// Parameters:
  ///   solution: the model solution
  ///   capability: system capability
  /// 
  /// Returns: the recommendation label
  RecommendationLabel getLabel(
    ModelSolution solution,
    SystemCapability capability,
  ) {
    final ramMargin = capability.ramGB - solution.estimatedRAMGB;

    // Not recommended: insufficient memory headroom
    if (ramMargin < 2.0) {
      return RecommendationLabel.notRecommended;
    }

    // Recommended: enough memory and a high score
    if (ramMargin >= 4.0 && (solution.score ?? 0) >= 70) {
      return RecommendationLabel.recommended;
    }

    // Runnable: everything else
    return RecommendationLabel.runnable;
  }

  /// Batch scoring and label generation
  /// 
  /// Parameters:
  ///   solutions: list of model solutions
  ///   capability: system capability
  /// 
  /// Returns: the updated list of solutions (the score and label fields were modified)
  List<ModelSolution> scoreBatch(
    List<ModelSolution> solutions,
    SystemCapability capability,
  ) {
    for (final solution in solutions) {
      solution.score = score(solution, capability);
      solution.label = getLabel(solution, capability);
    }
    return solutions;
  }
}

