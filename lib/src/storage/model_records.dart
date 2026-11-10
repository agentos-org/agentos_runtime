import 'package:hive/hive.dart';

import '../model/model_provider.dart';
import '../model/model_repository.dart';

// ============================================================================
// 持久化 DTO 与 TypeAdapter
//
// 这些类是模型数据写入 Hive 的"窄面"，与运行时的 [ModelInfo]（包含 RxXxx 状态、
// 下载进度等）解耦。从而：
//   1. 字段稳定，便于版本演进和回滚
//   2. 不会因运行时类内部细节变更而触发 Hive schema 不兼容
//   3. 第三方应用通过 LLMKit 兼容层读取时也能保持 wire 形态稳定
//
// TypeAdapter 全部手写，避免引入 build_runner / hive_generator 依赖。
// typeId 编号空间从 30 开始（前 30 留给未来 Adapter，避免与潜在的 hive_generator
// 自动生成的 Adapter 冲突）。
// ============================================================================

/// Hive TypeAdapter 编号常量
///
/// 注意：Hive 保留 `typeId 0-32` 给内置类型（List/Map/DateTime 等），用户类型
/// 必须用 33-223。这里从 50 开始留出更大的安全边界，方便未来插入其他 Adapter。
class ModelRecordTypeIds {
  static const int modelTask = 50;
  static const int modality = 51;
  static const int modelCapabilities = 52;
  static const int importedModelRecord = 53;
  static const int remoteModelRecord = 54;
  static const int appModelRecord = 55;
}

/// 已导入本地模型的元数据
///
/// 与运行时 [ModelInfo] 的结构一致，覆盖：任务类型、输入/输出模态、
/// 能力（toolCall / stream）、显示名、别名、文件路径与附属文件路径
/// （mmproj / vocoder）。旧版本仅持久化 `modelId / task / filePath /
/// sizeBytes / importedAt`，新字段在适配器中按缺省值兜底以保持向后兼容。
class ImportedModelRecord {
  /// 模型 ID（与磁盘文件 stem 对应）
  final String modelId;

  /// 任务类型（chat / embedding / asr / tts）
  final ModelTask task;

  /// 模型在磁盘上的绝对路径
  final String filePath;

  /// 模型文件大小（字节）
  final int sizeBytes;

  /// 导入时间（ISO8601 字符串；null 时表示未记录）
  final String? importedAt;

  /// 显示名（用户在导入对话框填写；为空时回退到 modelId）
  final String displayName;

  /// API 别名（为空时回退到 modelId）
  final String alias;

  /// 描述（用户在导入对话框填写；同时用于显示与本地化的中文描述）
  final String description;

  /// 模型提供方，取值限定在 [ModelProvider.all]，缺省/无法匹配时为 openai。
  /// 用户在导入对话框中显式选择。
  final String provider;

  /// 输入模态
  final List<Modality> inputModalities;

  /// 输出模态
  final List<Modality> outputModalities;

  /// 模型能力（toolCall / stream）
  final ModelCapabilities capabilities;

  /// VLM / 多模态嵌入模型对应的 mmproj 文件在磁盘上的绝对路径
  final String? mmprojPath;

  /// TTS 模型对应的声码器文件在磁盘上的绝对路径
  final String? vocoderPath;

  const ImportedModelRecord({
    required this.modelId,
    required this.task,
    required this.filePath,
    required this.sizeBytes,
    this.importedAt,
    this.displayName = '',
    this.alias = '',
    this.description = '',
    this.provider = ModelProvider.openai,
    this.inputModalities = const [Modality.text],
    this.outputModalities = const [Modality.text],
    this.capabilities = const ModelCapabilities(),
    this.mmprojPath,
    this.vocoderPath,
  });

  ImportedModelRecord copyWith({
    String? modelId,
    ModelTask? task,
    String? filePath,
    int? sizeBytes,
    String? importedAt,
    String? displayName,
    String? alias,
    String? description,
    String? provider,
    List<Modality>? inputModalities,
    List<Modality>? outputModalities,
    ModelCapabilities? capabilities,
    String? mmprojPath,
    String? vocoderPath,
  }) {
    return ImportedModelRecord(
      modelId: modelId ?? this.modelId,
      task: task ?? this.task,
      filePath: filePath ?? this.filePath,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      importedAt: importedAt ?? this.importedAt,
      displayName: displayName ?? this.displayName,
      alias: alias ?? this.alias,
      description: description ?? this.description,
      provider: provider ?? this.provider,
      inputModalities: inputModalities ?? this.inputModalities,
      outputModalities: outputModalities ?? this.outputModalities,
      capabilities: capabilities ?? this.capabilities,
      mmprojPath: mmprojPath ?? this.mmprojPath,
      vocoderPath: vocoderPath ?? this.vocoderPath,
    );
  }
}

/// 远端 / 自定义远端模型的持久化记录
///
/// 字段刻意做"宽进窄出"：旧版 schema 的 `type` / `vision` 在迁移阶段已经被翻译成
/// 新字段（task / inputModalities），此处不再持久化兼容字段。
class RemoteModelRecord {
  final String id;
  final String name;
  final String alias;
  final String description;
  final ModelTask task;
  final String provider;
  final List<Modality> inputModalities;
  final List<Modality> outputModalities;
  final ModelCapabilities capabilities;
  final String? baseUrl;
  final String? apiKey;
  final double? temperature;
  final int? contextSize;

  /// 单次最大输出 token 数（对应平台的 maxTokens，对外字段名 maxOutputTokens）；
  /// 未知时为 null。
  final int? maxOutputTokens;
  final bool isDisabled;

  const RemoteModelRecord({
    required this.id,
    required this.name,
    this.alias = '',
    this.description = '',
    this.task = ModelTask.chat,
    this.provider = '',
    this.inputModalities = const [Modality.text],
    this.outputModalities = const [Modality.text],
    this.capabilities = const ModelCapabilities(),
    this.baseUrl,
    this.apiKey,
    this.temperature,
    this.contextSize,
    this.maxOutputTokens,
    this.isDisabled = false,
  });
}

/// 第三方应用注册的模型的持久化记录
///
/// 与 [RemoteModelRecord] 类似，额外包含注册来源的应用信息（bundleId / appName），
/// 供模型管理 UI 按"应用模型"独立分类展示。第三方应用通过 ModelKit API 注册模型，
/// 应用注销时自动清理关联的模型记录。
class AppModelRecord {
  /// 模型 id：网关在注册时根据 `appBundleId + name` 生成的 12 位 hashid。
  ///
  /// 它是存储主键、`/modelkit/models` 里的 id，也是应用后续维护该模型
  /// （更新 / 注销 / 启停）和路由寻址所用的 id；模型改名后保持不变。
  final String id;
  final String name;
  final String alias;
  final String description;
  final ModelTask task;
  final String provider;
  final List<Modality> inputModalities;
  final List<Modality> outputModalities;
  final ModelCapabilities capabilities;
  final String? baseUrl;
  final String? apiKey;
  final int? contextSize;

  /// 单次最大输出 token 数（对外字段名 maxOutputTokens）；未知时为 null。
  final int? maxOutputTokens;
  final bool isDisabled;

  /// 注册此模型的第三方应用 Bundle ID
  final String appBundleId;

  /// 注册此模型的第三方应用名称（用于 UI 展示）
  final String appName;

  const AppModelRecord({
    required this.id,
    required this.name,
    this.alias = '',
    this.description = '',
    this.task = ModelTask.chat,
    this.provider = '',
    this.inputModalities = const [Modality.text],
    this.outputModalities = const [Modality.text],
    this.capabilities = const ModelCapabilities(),
    this.baseUrl,
    this.apiKey,
    this.contextSize,
    this.maxOutputTokens,
    this.isDisabled = false,
    required this.appBundleId,
    this.appName = '',
  });
}

// ============================================================================
// TypeAdapter 实现
// ============================================================================

class ModelTaskAdapter extends TypeAdapter<ModelTask> {
  @override
  final int typeId = ModelRecordTypeIds.modelTask;

  @override
  ModelTask read(BinaryReader reader) {
    final name = reader.readString();
    for (final v in ModelTask.values) {
      if (v.name == name) return v;
    }
    return ModelTask.chat;
  }

  @override
  void write(BinaryWriter writer, ModelTask obj) {
    writer.writeString(obj.name);
  }
}

class ModalityAdapter extends TypeAdapter<Modality> {
  @override
  final int typeId = ModelRecordTypeIds.modality;

  @override
  Modality read(BinaryReader reader) {
    final value = reader.readString();
    return Modality.fromString(value) ?? Modality.text;
  }

  @override
  void write(BinaryWriter writer, Modality obj) {
    writer.writeString(obj.value);
  }
}

class ModelCapabilitiesAdapter extends TypeAdapter<ModelCapabilities> {
  @override
  final int typeId = ModelRecordTypeIds.modelCapabilities;

  @override
  ModelCapabilities read(BinaryReader reader) {
    final fieldCount = reader.readByte();
    // Hive tag 编号按"流式 → 函数调用 → 深度思考"顺序：
    //   tag 0 = stream, tag 1 = toolCall, tag 2 = reasoning
    bool stream = true;
    bool toolCall = false;
    bool reasoning = true;
    for (var i = 0; i < fieldCount; i++) {
      final tag = reader.readByte();
      switch (tag) {
        case 0:
          stream = reader.readBool();
          break;
        case 1:
          toolCall = reader.readBool();
          break;
        case 2:
          reasoning = reader.readBool();
          break;
        default:
          // 未知字段：跳过 dynamic 值，保持向前兼容
          reader.read();
      }
    }
    return ModelCapabilities(
      stream: stream,
      toolCall: toolCall,
      reasoning: reasoning,
    );
  }

  @override
  void write(BinaryWriter writer, ModelCapabilities obj) {
    writer.writeByte(3);
    writer.writeByte(0);
    writer.writeBool(obj.stream);
    writer.writeByte(1);
    writer.writeBool(obj.toolCall);
    writer.writeByte(2);
    writer.writeBool(obj.reasoning);
  }
}

class ImportedModelRecordAdapter extends TypeAdapter<ImportedModelRecord> {
  @override
  final int typeId = ModelRecordTypeIds.importedModelRecord;

  @override
  ImportedModelRecord read(BinaryReader reader) {
    final fieldCount = reader.readByte();
    String modelId = '';
    ModelTask task = ModelTask.chat;
    String filePath = '';
    int sizeBytes = 0;
    String? importedAt;
    String displayName = '';
    String alias = '';
    String description = '';
    String provider = ModelProvider.openai;
    List<Modality> inputModalities = const [Modality.text];
    List<Modality> outputModalities = const [Modality.text];
    ModelCapabilities capabilities = const ModelCapabilities();
    String? mmprojPath;
    String? vocoderPath;

    for (var i = 0; i < fieldCount; i++) {
      final tag = reader.readByte();
      switch (tag) {
        case 0:
          modelId = reader.readString();
          break;
        case 1:
          task = reader.read() as ModelTask;
          break;
        case 2:
          filePath = reader.readString();
          break;
        case 3:
          sizeBytes = reader.readInt();
          break;
        case 4:
          importedAt = reader.read() as String?;
          break;
        case 5:
          displayName = reader.readString();
          break;
        case 6:
          alias = reader.readString();
          break;
        case 7:
          inputModalities = (reader.readList()).cast<Modality>();
          break;
        case 8:
          outputModalities = (reader.readList()).cast<Modality>();
          break;
        case 9:
          capabilities = reader.read() as ModelCapabilities;
          break;
        case 10:
          mmprojPath = reader.read() as String?;
          break;
        case 11:
          vocoderPath = reader.read() as String?;
          break;
        case 12:
          description = reader.readString();
          break;
        case 13:
          // 读取时即规范化，完成历史脏数据的自动修复（注意 a）。
          provider = ModelProvider.normalize(reader.readString());
          break;
        default:
          reader.read();
      }
    }

    return ImportedModelRecord(
      modelId: modelId,
      task: task,
      filePath: filePath,
      sizeBytes: sizeBytes,
      importedAt: importedAt,
      displayName: displayName,
      alias: alias,
      description: description,
      provider: provider,
      inputModalities: inputModalities,
      outputModalities: outputModalities,
      capabilities: capabilities,
      mmprojPath: mmprojPath,
      vocoderPath: vocoderPath,
    );
  }

  @override
  void write(BinaryWriter writer, ImportedModelRecord obj) {
    writer.writeByte(14);
    writer.writeByte(0);
    writer.writeString(obj.modelId);
    writer.writeByte(1);
    writer.write(obj.task);
    writer.writeByte(2);
    writer.writeString(obj.filePath);
    writer.writeByte(3);
    writer.writeInt(obj.sizeBytes);
    writer.writeByte(4);
    writer.write(obj.importedAt);
    writer.writeByte(5);
    writer.writeString(obj.displayName);
    writer.writeByte(6);
    writer.writeString(obj.alias);
    writer.writeByte(7);
    writer.writeList(obj.inputModalities);
    writer.writeByte(8);
    writer.writeList(obj.outputModalities);
    writer.writeByte(9);
    writer.write(obj.capabilities);
    writer.writeByte(10);
    writer.write(obj.mmprojPath);
    writer.writeByte(11);
    writer.write(obj.vocoderPath);
    writer.writeByte(12);
    writer.writeString(obj.description);
    writer.writeByte(13);
    writer.writeString(ModelProvider.normalize(obj.provider));
  }
}

class RemoteModelRecordAdapter extends TypeAdapter<RemoteModelRecord> {
  @override
  final int typeId = ModelRecordTypeIds.remoteModelRecord;

  @override
  RemoteModelRecord read(BinaryReader reader) {
    final fieldCount = reader.readByte();
    String id = '';
    String name = '';
    String alias = '';
    String description = '';
    ModelTask task = ModelTask.chat;
    String provider = '';
    List<Modality> inputModalities = const [Modality.text];
    List<Modality> outputModalities = const [Modality.text];
    ModelCapabilities capabilities = const ModelCapabilities();
    String? baseUrl;
    String? apiKey;
    double? temperature;
    int? contextSize;
    int? maxOutputTokens;
    bool isDisabled = false;

    for (var i = 0; i < fieldCount; i++) {
      final tag = reader.readByte();
      switch (tag) {
        case 0:
          id = reader.readString();
          break;
        case 1:
          name = reader.readString();
          break;
        case 2:
          alias = reader.readString();
          break;
        case 3:
          description = reader.readString();
          break;
        case 4:
          task = reader.read() as ModelTask;
          break;
        case 5:
          provider = ModelProvider.normalize(reader.readString());
          break;
        case 6:
          inputModalities = (reader.readList()).cast<Modality>();
          break;
        case 7:
          outputModalities = (reader.readList()).cast<Modality>();
          break;
        case 8:
          capabilities = reader.read() as ModelCapabilities;
          break;
        case 9:
          baseUrl = reader.read() as String?;
          break;
        case 10:
          apiKey = reader.read() as String?;
          break;
        case 11:
          temperature = reader.read() as double?;
          break;
        case 12:
          contextSize = reader.read() as int?;
          break;
        case 13:
          isDisabled = reader.readBool();
          break;
        case 14:
          maxOutputTokens = reader.read() as int?;
          break;
        default:
          reader.read();
      }
    }

    return RemoteModelRecord(
      id: id,
      name: name,
      alias: alias,
      description: description,
      task: task,
      provider: provider,
      inputModalities: inputModalities,
      outputModalities: outputModalities,
      capabilities: capabilities,
      baseUrl: baseUrl,
      apiKey: apiKey,
      temperature: temperature,
      contextSize: contextSize,
      maxOutputTokens: maxOutputTokens,
      isDisabled: isDisabled,
    );
  }

  @override
  void write(BinaryWriter writer, RemoteModelRecord obj) {
    writer.writeByte(15);
    writer.writeByte(0);
    writer.writeString(obj.id);
    writer.writeByte(1);
    writer.writeString(obj.name);
    writer.writeByte(2);
    writer.writeString(obj.alias);
    writer.writeByte(3);
    writer.writeString(obj.description);
    writer.writeByte(4);
    writer.write(obj.task);
    writer.writeByte(5);
    writer.writeString(ModelProvider.normalize(obj.provider));
    writer.writeByte(6);
    writer.writeList(obj.inputModalities);
    writer.writeByte(7);
    writer.writeList(obj.outputModalities);
    writer.writeByte(8);
    writer.write(obj.capabilities);
    writer.writeByte(9);
    writer.write(obj.baseUrl);
    writer.writeByte(10);
    writer.write(obj.apiKey);
    writer.writeByte(11);
    writer.write(obj.temperature);
    writer.writeByte(12);
    writer.write(obj.contextSize);
    writer.writeByte(13);
    writer.writeBool(obj.isDisabled);
    writer.writeByte(14);
    writer.write(obj.maxOutputTokens);
  }
}

class AppModelRecordAdapter extends TypeAdapter<AppModelRecord> {
  @override
  final int typeId = ModelRecordTypeIds.appModelRecord;

  @override
  AppModelRecord read(BinaryReader reader) {
    final fieldCount = reader.readByte();
    String id = '';
    String name = '';
    String alias = '';
    String description = '';
    ModelTask task = ModelTask.chat;
    String provider = '';
    List<Modality> inputModalities = const [Modality.text];
    List<Modality> outputModalities = const [Modality.text];
    ModelCapabilities capabilities = const ModelCapabilities();
    String? baseUrl;
    String? apiKey;
    int? contextSize;
    int? maxOutputTokens;
    bool isDisabled = false;
    String appBundleId = '';
    String appName = '';

    for (var i = 0; i < fieldCount; i++) {
      final tag = reader.readByte();
      switch (tag) {
        case 0:
          id = reader.readString();
          break;
        case 1:
          name = reader.readString();
          break;
        case 2:
          alias = reader.readString();
          break;
        case 3:
          description = reader.readString();
          break;
        case 4:
          task = reader.read() as ModelTask;
          break;
        case 5:
          provider = ModelProvider.normalize(reader.readString());
          break;
        case 6:
          inputModalities = (reader.readList()).cast<Modality>();
          break;
        case 7:
          outputModalities = (reader.readList()).cast<Modality>();
          break;
        case 8:
          capabilities = reader.read() as ModelCapabilities;
          break;
        case 9:
          baseUrl = reader.read() as String?;
          break;
        case 10:
          apiKey = reader.read() as String?;
          break;
        case 11:
          contextSize = reader.read() as int?;
          break;
        case 12:
          isDisabled = reader.readBool();
          break;
        case 13:
          appBundleId = reader.readString();
          break;
        case 14:
          appName = reader.readString();
          break;
        case 15:
          maxOutputTokens = reader.read() as int?;
          break;
        default:
          reader.read();
      }
    }

    return AppModelRecord(
      id: id,
      name: name,
      alias: alias,
      description: description,
      task: task,
      provider: provider,
      inputModalities: inputModalities,
      outputModalities: outputModalities,
      capabilities: capabilities,
      baseUrl: baseUrl,
      apiKey: apiKey,
      contextSize: contextSize,
      maxOutputTokens: maxOutputTokens,
      isDisabled: isDisabled,
      appBundleId: appBundleId,
      appName: appName,
    );
  }

  @override
  void write(BinaryWriter writer, AppModelRecord obj) {
    writer.writeByte(16);
    writer.writeByte(0);
    writer.writeString(obj.id);
    writer.writeByte(1);
    writer.writeString(obj.name);
    writer.writeByte(2);
    writer.writeString(obj.alias);
    writer.writeByte(3);
    writer.writeString(obj.description);
    writer.writeByte(4);
    writer.write(obj.task);
    writer.writeByte(5);
    writer.writeString(ModelProvider.normalize(obj.provider));
    writer.writeByte(6);
    writer.writeList(obj.inputModalities);
    writer.writeByte(7);
    writer.writeList(obj.outputModalities);
    writer.writeByte(8);
    writer.write(obj.capabilities);
    writer.writeByte(9);
    writer.write(obj.baseUrl);
    writer.writeByte(10);
    writer.write(obj.apiKey);
    writer.writeByte(11);
    writer.write(obj.contextSize);
    writer.writeByte(12);
    writer.writeBool(obj.isDisabled);
    writer.writeByte(13);
    writer.writeString(obj.appBundleId);
    writer.writeByte(14);
    writer.writeString(obj.appName);
    writer.writeByte(15);
    writer.write(obj.maxOutputTokens);
  }
}
