import '../system/system_capability.dart';

/// Model solution model
/// Represents a concrete model deployment solution

/// Recommendation label
enum RecommendationLabel {
  /// Recommended
  recommended,
  /// Runnable
  runnable,
  /// Not recommended (performance may be poor)
  notRecommended,
}

/// Model solution
class ModelSolution {
  /// Model repository ID (such as llama-3-8b-instruct)
  final String repoId;

  /// Number of model parameters (B)
  final double paramsB;

  /// Quantization scheme (such as Q4_K_M, Q5_K_S)
  final String quantization;

  /// Estimated RAM usage (GB)
  final double estimatedRAMGB;

  /// Best inference backend
  final Backend backend;

  /// Recommendation label (mutable)
  RecommendationLabel? label;

  /// Score (0-100, mutable)
  double? score;

  /// Download URL
  final String? downloadUrl;

  /// File size (bytes)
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

  /// Copy and modify some properties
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

  /// File size (MB)
  double? get fileSizeMB => fileSizeBytes != null ? fileSizeBytes! / (1024 * 1024) : null;

  /// File size (GB)
  double? get fileSizeGB => fileSizeBytes != null ? fileSizeBytes! / (1024 * 1024 * 1024) : null;

  @override
  String toString() {
    return 'ModelSolution(repoId: $repoId, paramsB: ${paramsB}B, quant: $quantization, '
        'ram: ${estimatedRAMGB.toStringAsFixed(1)}GB, backend: ${backend.displayName}, '
        'label: $label, score: ${score?.toStringAsFixed(0)})';
  }
}
