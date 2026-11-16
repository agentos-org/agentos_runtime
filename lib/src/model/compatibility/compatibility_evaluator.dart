import '../../system/system_capability.dart';
import 'memory_estimator.dart';
import 'scorer.dart';
import '../model_solution.dart';

/// Compatibility evaluation engine
/// Coordinates the evaluation modules and generates a complete recommendation
class CompatibilityEvaluator {
  /// Memory estimator
  final MemoryEstimator memEstimator = MemoryEstimator();

  /// Recommendation scorer
  final RecommendationScorer scorer = RecommendationScorer();

  /// Default context length
  final int defaultContextLen;

  CompatibilityEvaluator({
    this.defaultContextLen = 4096,
  });

  /// Evaluate a single model solution
  /// 
  /// Parameters:
  ///   paramsB: number of model parameters (B)
  ///   quantization: quantization scheme
  ///   capability: system capability
  ///   repoId: model identifier
  ///   downloadUrl: download address (optional)
  ///   fileSizeBytes: file size (optional)
  /// 
  /// Returns: a ModelSolution
  ModelSolution evaluateModel({
    required double paramsB,
    required String quantization,
    required SystemCapability capability,
    required String repoId,
    String? downloadUrl,
    int? fileSizeBytes,
  }) {
    // 1. estimate the memory usage
    final estimatedRAM = MemoryEstimator.estimate(
      paramsB: paramsB,
      quantization: quantization,
      contextLen: defaultContextLen,
    );

    // 2. create the solution
    final solution = ModelSolution(
      repoId: repoId,
      paramsB: paramsB,
      quantization: quantization,
      backend: capability.backend,
      estimatedRAMGB: estimatedRAM,
      downloadUrl: downloadUrl,
      fileSizeBytes: fileSizeBytes,
    );

    // 3. score it
    solution.score = scorer.score(solution, capability);

    // 4. generate the label
    solution.label = scorer.getLabel(solution, capability);

    return solution;
  }

  /// Filter the recommended solutions (keep only the recommended and runnable ones)
  /// 
  /// Parameters:
  ///   solutions: list of solutions
  ///   includeRunnable: whether to include the "runnable" label
  /// 
  /// Returns: the filtered list of solutions
  List<ModelSolution> filterRecommended(
    List<ModelSolution> solutions, {
    bool includeRunnable = true,
  }) {
    return solutions.where((s) {
      if (s.label == RecommendationLabel.recommended) return true;
      if (includeRunnable && s.label == RecommendationLabel.runnable) return true;
      return false;
    }).toList();
  }

  /// Group the solutions by repoId
  /// 
  /// Parameters:
  ///   solutions: list of solutions
  /// 
  /// Returns: Map<repoId, List<ModelSolution>>
  Map<String, List<ModelSolution>> groupByRepo(List<ModelSolution> solutions) {
    final grouped = <String, List<ModelSolution>>{};
    
    for (final solution in solutions) {
      grouped.putIfAbsent(solution.repoId, () => []).add(solution);
    }
    
    // Sort by score within each group
    for (final list in grouped.values) {
      list.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
    }
    
    return grouped;
  }

  /// Get the best solution of each model
  /// 
  /// Parameters:
  ///   solutions: list of solutions
  /// 
  /// Returns: the list of the highest-scoring solution of each model
  List<ModelSolution> getBestPerRepo(List<ModelSolution> solutions) {
    final grouped = groupByRepo(solutions);
    return grouped.values
        .where((list) => list.isNotEmpty)
        .map((list) => list.first) // The first of each group (already sorted by score)
        .toList()
      ..sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
  }
}
