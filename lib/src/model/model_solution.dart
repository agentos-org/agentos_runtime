import '../system/system_capability.dart';

/// 模型方案模型
/// 表示一个具体的模型部署方案

/// 推荐标签
enum RecommendationLabel {
  /// 推荐
  recommended,
  /// 可运行
  runnable,
  /// 不推荐（性能可能不佳）
  notRecommended,
}

/// 模型方案
class ModelSolution {
  /// 模型仓库 ID（如 llama-3-8b-instruct）
  final String repoId;

  /// 模型参数量（B）
  final double paramsB;

  /// 量化方案（如 Q4_K_M, Q5_K_S）
  final String quantization;

  /// 估计 RAM 占用（GB）
  final double estimatedRAMGB;

  /// 最佳推理后端
  final Backend backend;

  /// 推荐标签（可变）
  RecommendationLabel? label;

  /// 评分（0-100，可变）
  double? score;

  /// 下载 URL
  final String? downloadUrl;

  /// 文件大小（字节）
  final int? fileSizeBytes;

  ModelSolution({
    required this.repoId,
    required this.paramsB,
    required this.quantization,
    required this.estimatedRAMGB,
    required this.backend,
    this.label,
    this.score,
    this.downloadUrl,
    this.fileSizeBytes,
  });

  /// 复制并修改部分属性
  ModelSolution copyWith({
    String? repoId,
    double? paramsB,
    String? quantization,
    double? estimatedRAMGB,
    Backend? backend,
    RecommendationLabel? label,
    double? score,
    String? downloadUrl,
    int? fileSizeBytes,
  }) {
    return ModelSolution(
      repoId: repoId ?? this.repoId,
      paramsB: paramsB ?? this.paramsB,
      quantization: quantization ?? this.quantization,
      estimatedRAMGB: estimatedRAMGB ?? this.estimatedRAMGB,
      backend: backend ?? this.backend,
      label: label ?? this.label,
      score: score ?? this.score,
      downloadUrl: downloadUrl ?? this.downloadUrl,
      fileSizeBytes: fileSizeBytes ?? this.fileSizeBytes,
    );
  }

  /// 文件大小（MB）
  double? get fileSizeMB => fileSizeBytes != null ? fileSizeBytes! / (1024 * 1024) : null;

  /// 文件大小（GB）
  double? get fileSizeGB => fileSizeBytes != null ? fileSizeBytes! / (1024 * 1024 * 1024) : null;

  @override
  String toString() {
    return 'ModelSolution(repoId: $repoId, paramsB: ${paramsB}B, quant: $quantization, '
        'ram: ${estimatedRAMGB.toStringAsFixed(1)}GB, backend: ${backend.displayName}, '
        'label: $label, score: ${score?.toStringAsFixed(0)})';
  }
}
