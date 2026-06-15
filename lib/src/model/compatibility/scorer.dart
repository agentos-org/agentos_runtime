import '../../system/system_capability.dart';
import '../model_solution.dart';

/// 推荐评分器
/// 实现多维度评分和标签生成逻辑
class RecommendationScorer {
  /// 评分（0-100）
  /// 
  /// 评分维度（参考设计方案）:
  /// 1. 内存余量（40分）- RAM 充足度
  /// 2. Backend 匹配（30分）- 后端优化程度
  /// 3. 量化质量（20分）- 量化方案质量
  /// 4. 模型规模适配（10分）- 参数规模是否合适
  /// 
  /// 参数:
  ///   solution: 模型方案
  ///   capability: 系统能力
  /// 
  /// 返回: 评分（0-100）
  double score(ModelSolution solution, SystemCapability capability) {
    double totalScore = 0;

    // 1. 内存余量评分（40分）
    final ramMargin = capability.ramGB - solution.estimatedRAMGB;
    final ramMarginRatio = ramMargin / capability.ramGB;
    
    // 余量比例越高，评分越高
    // 余量 >= 30%: 满分 40
    // 余量 10-30%: 20-40 分
    // 余量 < 10%: 0-20 分
    final ramScore = (ramMarginRatio * 40 / 0.3).clamp(0, 40);
    totalScore += ramScore;

    // 2. Backend 匹配度评分（30分）
    if (solution.backend == capability.backend) {
      totalScore += 30; // 完全匹配
    } else {
      // 不匹配但可用的情况（如 Metal 可降级到 CPU）
      totalScore += 10;
    }

    // 3. 量化质量评分（20分）
    final quantScore = _getQuantizationScore(solution.quantization);
    totalScore += quantScore;

    // 4. 模型规模适配评分（10分）
    final idealSizeB = capability.getMaxModelSizeB();
    final sizeRatio = solution.paramsB / idealSizeB;
    
    if (sizeRatio >= 0.7 && sizeRatio <= 1.2) {
      // 理想范围：70%-120%
      totalScore += 10;
    } else if (sizeRatio >= 0.5 && sizeRatio <= 1.5) {
      // 可接受范围：50%-150%
      totalScore += 5;
    } else {
      // 不匹配：过小或过大
      totalScore += 0;
    }

    return totalScore.clamp(0, 100);
  }

  /// 量化方案评分（20分制）
  /// 
  /// 评分标准:
  /// - 高质量量化（Q8_0, Q6_K）: 18-20 分
  /// - 中等质量（Q5_K_M, Q4_K_M）: 14-16 分
  /// - 标准质量（Q4_0）: 12 分
  /// - 低质量（Q2_K）: 8 分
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

    return scores[quantization] ?? 10; // 默认 10 分
  }

  /// 生成推荐标签
  /// 
  /// 标签规则（参考设计方案）:
  /// - 推荐（recommended）: 内存余量 >= 4GB 且评分 >= 70
  /// - 可运行（runnable）: 内存余量 >= 2GB
  /// - 不推荐（notRecommended）: 内存余量 < 2GB
  /// 
  /// 参数:
  ///   solution: 模型方案
  ///   capability: 系统能力
  /// 
  /// 返回: 推荐标签
  RecommendationLabel getLabel(
    ModelSolution solution,
    SystemCapability capability,
  ) {
    final ramMargin = capability.ramGB - solution.estimatedRAMGB;

    // 不推荐：内存余量不足
    if (ramMargin < 2.0) {
      return RecommendationLabel.notRecommended;
    }

    // 推荐：内存充足且评分高
    if (ramMargin >= 4.0 && (solution.score ?? 0) >= 70) {
      return RecommendationLabel.recommended;
    }

    // 可运行：其他情况
    return RecommendationLabel.runnable;
  }

  /// 批量评分和标签生成
  /// 
  /// 参数:
  ///   solutions: 模型方案列表
  ///   capability: 系统能力
  /// 
  /// 返回: 更新后的方案列表（修改了 score 和 label 字段）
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

