import 'package:agentos_api/agentos_api.dart' show LlmModelBillingType;
import 'package:hive/hive.dart';

import '../model/model_provider.dart';
import '../model/model_repository.dart';

// ============================================================================
// Persistent DTOs and TypeAdapters
//
// These classes are the "narrow surface" through which model data is written to Hive, decoupled from the runtime [ModelInfo] (which contains RxXxx state,
// download progress, etc.). Thus:
//   1. the fields are stable, which eases version evolution and rollback
//   2. internal changes to runtime classes do not trigger a Hive schema incompatibility
//   3. the wire shape stays stable when third-party apps read through the LLMKit compatibility layer
//
// All TypeAdapters are handwritten, to avoid a build_runner / hive_generator dependency.
// The typeId numbering space starts at 30 (the first 30 are reserved for future Adapters, to avoid conflicts with potential hive_generator
// auto-generated Adapters).
// ============================================================================

/// Hive TypeAdapter numbering constants
///
/// Note: Hive reserves `typeId 0-32` for built-in types (List/Map/DateTime, etc.), and user types
/// must use 33-223. Starting at 50 here leaves a larger safety margin, convenient for inserting other Adapters in the future.
class ModelRecordTypeIds {
  static const int modelTask = 50;
  static const int modality = 51;
  static const int modelCapabilities = 52;
  static const int importedModelRecord = 53;
  static const int remoteModelRecord = 54;
  static const int appModelRecord = 55;
}

/// Metadata of an imported local model
///
/// Consistent with the structure of the runtime [ModelInfo], covering: task type, input/output modalities,
/// capabilities (toolCall / stream), display name, alias, file path and auxiliary file paths
/// (mmproj / vocoder). Old versions only persisted `modelId / task / filePath /
/// sizeBytes / importedAt`; the new fields fall back to defaults in the adapter to stay backward compatible.
class ImportedModelRecord {
  /// Model ID (corresponds to the file stem on disk)
  final String modelId;

  /// Task type (chat / embedding / asr / tts)
  final ModelTask task;

  /// Absolute path of the model on disk
  final String filePath;

  /// Model file size (bytes)
  final int sizeBytes;

  /// Import time (ISO8601 string; null means not recorded)
  final String? importedAt;

  /// Display name (filled in by the user in the import dialog; falls back to modelId when empty)
  final String displayName;

  /// API alias (falls back to modelId when empty)
  final String alias;

  /// Description (filled in by the user in the import dialog; used for both display and the localized Chinese description)
  final String description;

  /// Model provider, restricted to values in [ModelProvider.all]; openai when absent/unmatched.
  /// Explicitly chosen by the user in the import dialog.
  final String provider;

  /// Input modalities
  final List<Modality> inputModalities;

  /// Output modalities
  final List<Modality> outputModalities;

  /// Model capabilities (toolCall / stream)
  final ModelCapabilities capabilities;

  /// Absolute path on disk of the mmproj file of a VLM / multimodal embedding model
  final String? mmprojPath;

  /// Absolute path on disk of the vocoder file of a TTS model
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

/// Persistent record of a remote / custom remote model
///
/// The fields are deliberately "liberal in, strict out": the `type` / `vision` of the old schema were already translated in the migration phase into
/// the new fields (task / inputModalities), and compatibility fields are no longer persisted here.
class RemoteModelRecord {
  /// Protocol paths supported by this model binding.
  final List<String>? _modelEndpoints;
  final String? _legacyEndpoint;

  List<String> get modelEndpoints =>
      _modelEndpoints ?? [if (_legacyEndpoint case final String path) path];

  /// Compatibility with callers that still read a single protocol.
  String? get endpointProtocol =>
      modelEndpoints.contains('/v1/chat/completions')
      ? '/v1/chat/completions'
      : modelEndpoints.firstOrNull;
  final String? adapterSettings;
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

  /// Maximum output tokens per request (corresponds to the platform's maxTokens, external field name maxOutputTokens);
  /// null when unknown.
  final int? maxOutputTokens;
  final bool isDisabled;

  /// How this platform model is billed (free / in plan / pay as you go / benefit card), as the server's model list
  /// reports it in `billingType`; null when unknown. It is persisted as the wire name of [LlmModelBillingType].
  ///
  /// It only describes the model, the stored [name] / [alias] stay the plain model values. The gateway lists the
  /// billing fields as flat fields next to the model, so same-named models served through different cards or the plan
  /// can be told apart.
  final LlmModelBillingType? billingType;

  /// Name of the benefit card this platform model is served through; the card is identified by it. Only set when
  /// [billingType] is [LlmModelBillingType.benefitCard]; null or blank for every other model.
  final String? cardName;

  /// Chinese name of the plan this platform model is included in; only set when [billingType] is
  /// [LlmModelBillingType.free] or [LlmModelBillingType.inPlan].
  final String? planNameZh;

  /// English name of the plan this platform model is included in; same conventions as [planNameZh].
  final String? planNameEn;

  const RemoteModelRecord({
    this._modelEndpoints,
    String? endpointProtocol,
    this.adapterSettings,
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
    this.billingType,
    this.cardName,
    this.planNameZh,
    this.planNameEn,
  }) : _legacyEndpoint = endpointProtocol;
}

/// Persistent record of a model registered by a third-party app
///
/// Similar to [RemoteModelRecord], with additional information about the registering app (bundleId / appName),
/// so the model management UI can show them in a separate "app models" category. Third-party apps register models through the ModelKit API,
/// and the associated model records are cleaned up automatically when the app is unregistered.
class AppModelRecord {
  /// Model id: a 12-character hashid generated by the gateway at registration time from `appBundleId + name`.
  ///
  /// It is the storage primary key, the id in `/modelkit/models`, and the id the app uses afterwards to maintain the model
  /// (update / unregister / enable-disable) and for routing; it stays unchanged after the model is renamed.
  final String id;
  final String name;
  final String alias;
  final String description;
  final ModelTask task;
  final String provider;
  final List<String>? _modelEndpoints;
  final String? _legacyEndpoint;

  List<String> get modelEndpoints =>
      _modelEndpoints ?? [if (_legacyEndpoint case final String path) path];

  /// Compatibility with callers that still read a single protocol.
  String? get endpointProtocol =>
      modelEndpoints.contains('/v1/chat/completions')
      ? '/v1/chat/completions'
      : modelEndpoints.firstOrNull;
  final String? adapterSettings;
  final List<Modality> inputModalities;
  final List<Modality> outputModalities;
  final ModelCapabilities capabilities;
  final String? baseUrl;
  final String? apiKey;
  final int? contextSize;

  /// Maximum output tokens per request (external field name maxOutputTokens); null when unknown.
  final int? maxOutputTokens;
  final bool isDisabled;

  /// Bundle ID of the third-party app that registered this model
  final String appBundleId;

  /// Name of the third-party app that registered this model (used for UI display)
  final String appName;

  const AppModelRecord({
    required this.id,
    required this.name,
    this.alias = '',
    this.description = '',
    this.task = ModelTask.chat,
    this.provider = '',
    this._modelEndpoints,
    String? endpointProtocol,
    this.adapterSettings,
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
  }) : _legacyEndpoint = endpointProtocol;
}

// ============================================================================
// TypeAdapter implementation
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
    // Hive tag numbers follow the order "streaming -> function calling -> deep thinking":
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
          // Unknown fields: skip the dynamic value, keeping forward compatibility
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
          // Normalize on read, automatically repairing historical dirty data (note a).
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
    String? legacyEndpoint;
    List<String>? modelEndpoints;
    String? adapterSettings;
    List<Modality> inputModalities = const [Modality.text];
    List<Modality> outputModalities = const [Modality.text];
    ModelCapabilities capabilities = const ModelCapabilities();
    String? baseUrl;
    String? apiKey;
    double? temperature;
    int? contextSize;
    int? maxOutputTokens;
    bool isDisabled = false;
    String? cardName;
    LlmModelBillingType? billingType;
    String? planNameZh;
    String? planNameEn;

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
          provider = reader.readString();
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
        case 15:
          // Tag 15 keeps the slot of the earlier `groupName` field, which held the benefit card name.
          cardName = reader.read() as String?;
          break;
        // Tag 16 held the benefit card id, which the server no longer reports; it is skipped by `default`.
        case 17:
          // Stored as the wire name; a value this version does not know reads as unknown.
          billingType = LlmModelBillingType.tryParse(reader.read() as String?);
          break;
        case 18:
          planNameZh = reader.read() as String?;
          break;
        case 20:
          legacyEndpoint = reader.read() as String?;
          break;
        case 21:
          adapterSettings = reader.read() as String?;
          break;
        case 22:
          modelEndpoints = (reader.read() as List).cast<String>();
          break;
        case 19:
          planNameEn = reader.read() as String?;
          break;
        default:
          reader.read();
      }
    }

    final endpoints =
        modelEndpoints ?? [if (legacyEndpoint != null) legacyEndpoint];
    return RemoteModelRecord(
      id: id,
      name: name,
      alias: alias,
      description: description,
      task: task,
      provider: endpoints.isEmpty
          ? ModelProvider.normalize(provider)
          : provider,
      modelEndpoints: endpoints,
      adapterSettings: adapterSettings,
      inputModalities: inputModalities,
      outputModalities: outputModalities,
      capabilities: capabilities,
      baseUrl: baseUrl,
      apiKey: apiKey,
      temperature: temperature,
      contextSize: contextSize,
      maxOutputTokens: maxOutputTokens,
      isDisabled: isDisabled,
      billingType: billingType,
      cardName: cardName,
      planNameZh: planNameZh,
      planNameEn: planNameEn,
    );
  }

  @override
  void write(BinaryWriter writer, RemoteModelRecord obj) {
    // 22 fields: tags 0-15 and 17-22 (tag 16 is retired).
    writer.writeByte(22);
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
    writer.writeString(
      obj.modelEndpoints.isEmpty
          ? ModelProvider.normalize(obj.provider)
          : obj.provider,
    );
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
    writer.writeByte(15);
    writer.write(obj.cardName);
    writer.writeByte(17);
    writer.write(obj.billingType?.wireName);
    writer.writeByte(18);
    writer.write(obj.planNameZh);
    writer.writeByte(19);
    writer.write(obj.planNameEn);
    writer.writeByte(20);
    writer.write(obj.endpointProtocol);
    writer.writeByte(21);
    writer.write(obj.adapterSettings);
    writer.writeByte(22);
    writer.write(obj.modelEndpoints);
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
    String? legacyEndpoint;
    List<String>? modelEndpoints;
    String? adapterSettings;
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
          provider = reader.readString();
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
        case 16:
          legacyEndpoint = reader.read() as String?;
          break;
        case 17:
          adapterSettings = reader.read() as String?;
          break;
        case 18:
          modelEndpoints = (reader.read() as List).cast<String>();
          break;
        default:
          reader.read();
      }
    }

    final endpoints =
        modelEndpoints ?? [if (legacyEndpoint != null) legacyEndpoint];
    return AppModelRecord(
      id: id,
      name: name,
      alias: alias,
      description: description,
      task: task,
      provider: endpoints.isEmpty
          ? ModelProvider.normalize(provider)
          : provider,
      modelEndpoints: endpoints,
      adapterSettings: adapterSettings,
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
    writer.writeByte(19);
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
    writer.writeString(
      obj.modelEndpoints.isEmpty
          ? ModelProvider.normalize(obj.provider)
          : obj.provider,
    );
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
    writer.writeByte(16);
    writer.write(obj.endpointProtocol);
    writer.writeByte(17);
    writer.write(obj.adapterSettings);
    writer.writeByte(18);
    writer.write(obj.modelEndpoints);
  }
}
