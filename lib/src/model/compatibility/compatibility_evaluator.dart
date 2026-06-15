import '../../system/system_capability.dart';
import 'memory_estimator.dart';
import 'scorer.dart';
import '../model_solution.dart';

/// 兼容性评估引擎
/// 协调各个评估模块，生成完整的推荐方案
class CompatibilityEvaluator {
  /// 内存估算器
  final MemoryEstimator memEstimator = MemoryEstimator();

  /// 推荐评分器
  final RecommendationScorer scorer = RecommendationScorer();

  /// 默认上下文长度
  final int defaultContextLen;

  CompatibilityEvaluator({
    this.defaultContextLen = 4096,
  });

  /// 评估单个模型方案
  /// 
  /// 参数:
  ///   paramsB: 模型参数量（B）
  ///   quantization: 量化方案
  ///   capability: 系统能力
  ///   repoId: 模型标识
  ///   downloadUrl: 下载地址（可选）
  ///   fileSizeBytes: 文件大小（可选）
  /// 
  /// 返回: ModelSolution 方案
  ModelSolution evaluateModel({
    required double paramsB,
    required String quantization,
    required SystemCapability capability,
    required String repoId,
    String? downloadUrl,
    int? fileSizeBytes,
  }) {
    // 1. 估算内存占用
    final estimatedRAM = MemoryEstimator.estimate(
      paramsB: paramsB,
      quantization: quantization,
      contextLen: defaultContextLen,
    );

    // 2. 创建方案
    final solution = ModelSolution(
      repoId: repoId,
      paramsB: paramsB,
      quantization: quantization,
      backend: capability.backend,
      estimatedRAMGB: estimatedRAM,
      downloadUrl: downloadUrl,
      fileSizeBytes: fileSizeBytes,
    );

    // 3. 评分
    solution.score = scorer.score(solution, capability);

    // 4. 生成标签
    solution.label = scorer.getLabel(solution, capability);

    return solution;
  }

  /// 筛选推荐方案（仅保留推荐和可运行的）
  /// 
  /// 参数:
  ///   solutions: 方案列表
  ///   includeRunnable: 是否包含"可运行"标签
  /// 
  /// 返回: 筛选后的方案列表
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

  /// 按 repoId 分组方案
  /// 
  /// 参数:
  ///   solutions: 方案列表
  /// 
  /// 返回: Map<repoId, List<ModelSolution>>
  Map<String, List<ModelSolution>> groupByRepo(List<ModelSolution> solutions) {
    final grouped = <String, List<ModelSolution>>{};
    
    for (final solution in solutions) {
      grouped.putIfAbsent(solution.repoId, () => []).add(solution);
    }
    
    // 每组内按评分排序
    for (final list in grouped.values) {
      list.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
    }
    
    return grouped;
  }

  /// 获取每个模型的最佳方案
  /// 
  /// 参数:
  ///   solutions: 方案列表
  /// 
  /// 返回: 每个模型的最高评分方案列表
  List<ModelSolution> getBestPerRepo(List<ModelSolution> solutions) {
    final grouped = groupByRepo(solutions);
    return grouped.values
        .where((list) => list.isNotEmpty)
        .map((list) => list.first) // 每组第一个（已按评分排序）
        .toList()
      ..sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
  }
}
