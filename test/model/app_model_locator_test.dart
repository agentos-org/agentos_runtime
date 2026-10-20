import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:agentos_runtime/src/model/model_store.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/storage/model_records.dart';
import 'package:test/test.dart';

AppModelData _model({
  required String id,
  required String task,
  List<String> input = const [],
  List<String> output = const [],
  bool stream = false,
  bool toolCall = false,
  bool reasoning = false,
}) {
  return AppModelData(
    id: id,
    name: '$id-name',
    task: task,
    inputModalities: input,
    outputModalities: output,
    stream: stream,
    toolCall: toolCall,
    reasoning: reasoning,
    baseUrl: 'http://127.0.0.1:1',
    appBundleId: 'com.example.app',
    appName: 'Example',
  );
}

void main() {
  late RuntimeServiceLocator locator;

  setUp(() async {
    await ModelStore.instance.setAppModels(const []);
    locator = RuntimeServiceLocator();
  });

  tearDown(() async {
    await ModelStore.instance.setAppModels(const []);
  });

  AppModelData stored(String id) =>
      locator.appModels.singleWhere((m) => m.id == id);

  group('app model 缺省模态按任务派生', () {
    test('decision 未给出模态时输入为 text、输出为 decisions', () async {
      await locator.addAppModel(_model(id: 'dec', task: 'decision'));

      final model = stored('dec');
      expect(model.task, 'decision');
      expect(model.inputModalities, ['text']);
      expect(model.outputModalities, ['decisions']);
    });

    test('asr 缺省为 audio → text，tts 缺省为 text → audio', () async {
      await locator.addAppModel(_model(id: 'asr', task: 'asr'));
      await locator.addAppModel(_model(id: 'tts', task: 'tts'));

      expect(stored('asr').inputModalities, ['audio']);
      expect(stored('asr').outputModalities, ['text']);
      expect(stored('tts').inputModalities, ['text']);
      expect(stored('tts').outputModalities, ['audio']);
    });

    test('全部无法识别的模态按任务缺省处理，而不是回退为 text', () async {
      await locator.addAppModel(
        _model(
          id: 'dec',
          task: 'decision',
          input: const ['hologram'],
          output: const ['hologram'],
        ),
      );

      final model = stored('dec');
      expect(model.inputModalities, ['text']);
      expect(model.outputModalities, ['decisions']);
    });

    test('显式给出的合法模态原样保留', () async {
      await locator.addAppModel(
        _model(
          id: 'vision-decision',
          task: 'decision',
          input: const ['text', 'image'],
          output: const ['decisions'],
        ),
      );

      final model = stored('vision-decision');
      expect(model.inputModalities, ['text', 'image']);
      expect(model.outputModalities, ['decisions']);
    });

    test('updateAppModel 同样套用任务缺省值', () async {
      await locator.addAppModel(
        _model(id: 'm', task: 'chat', input: const ['text', 'image']),
      );

      final replaced = await locator.updateAppModel(
        'm',
        _model(id: 'm', task: 'decision'),
      );
      expect(replaced, isTrue);
      expect(stored('m').inputModalities, ['text']);
      expect(stored('m').outputModalities, ['decisions']);
    });
  });

  group('getLlmModelList 的来源分类 source', () {
    late Directory tempRoot;

    // getLlmModelList 会读取 Hive 里的上下文长度缓存，需要先初始化 Hive。
    setUpAll(() async {
      tempRoot = await Directory.systemTemp.createTemp('agentos_model_source_');
      await HiveStorage.init(tempRoot.path);
    });

    tearDownAll(() async {
      await HiveStorage.close();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    tearDown(() async {
      await ModelStore.instance.setPlatformRemoteModels(const [], persist: false);
      await ModelStore.instance.setCustomRemoteModels(const []);
    });

    LlmModelInfo byId(List<LlmModelInfo> models, String id) =>
        models.singleWhere((m) => m.id == id);

    test('平台 / 自定义 / 应用模型分别归入 platform / custom / app', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'platform-1',
          name: 'platform-model',
          baseUrl: 'http://127.0.0.1:2',
        ),
      ], persist: false);
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-1',
          name: 'custom-model',
          baseUrl: 'http://127.0.0.1:3',
        ),
      ]);
      await locator.addAppModel(_model(id: 'app-1', task: 'chat'));

      final models = await locator.getLlmModelList();

      // 平台模型的 id 会被重新哈希，按名称查找。
      final platform = models.singleWhere((m) => m.name == 'platform-model');
      expect(platform.source, LlmModelSource.platform);
      expect(platform.isCustom, isFalse);
      expect(platform.isAppModel, isFalse);

      final custom = byId(models, 'custom-1');
      expect(custom.source, LlmModelSource.custom);

      // 应用模型对外 id 是命名空间 id：localId@bundleId。
      final app = byId(models, 'app-1@com.example.app');
      expect(app.source, LlmModelSource.app);
      // 应用模型同样是 isRemote=true、isCustom=false，必须与平台模型区分开。
      expect(app.isRemote, isTrue);
      expect(app.isCustom, isFalse);
    });

    test('应用模型携带 appName 与 appBundleId', () async {
      await locator.addAppModel(_model(id: 'app-1', task: 'chat'));

      final app = byId(await locator.getLlmModelList(), 'app-1@com.example.app');
      expect(app.appBundleId, 'com.example.app');
      expect(app.appName, 'Example');
      expect(app.toJson()['source'], 'app');
      expect(app.toJson()['appName'], 'Example');
    });

    test('appName 为空的旧记录回退为 bundleId，应用分组始终有可展示名称', () async {
      await locator.addAppModel(
        AppModelData(
          id: 'legacy-app',
          name: 'legacy-name',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          appBundleId: 'com.example.legacy',
          appName: '',
        ),
      );

      final app = byId(
        await locator.getLlmModelList(),
        'legacy-app@com.example.legacy',
      );
      expect(app.source, LlmModelSource.app);
      expect(app.appName, 'com.example.legacy');
    });

    test('已禁用的应用模型不会出现在列表里', () async {
      await locator.addAppModel(_model(id: 'app-off', task: 'chat'));
      await locator.toggleAppModelDisabled('app-off@com.example.app');

      final models = await locator.getLlmModelList();
      expect(models.where((m) => m.id == 'app-off@com.example.app'), isEmpty);
    });
  });

  group('命名空间 id（localId@bundleId）', () {
    late Directory tempRoot;

    setUpAll(() async {
      tempRoot = await Directory.systemTemp.createTemp('agentos_app_model_ns_');
      await HiveStorage.init(tempRoot.path);
    });

    tearDownAll(() async {
      await HiveStorage.close();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    tearDown(() async {
      await ModelStore.instance.setPlatformRemoteModels(
        const [],
        persist: false,
      );
      await ModelStore.instance.setCustomRemoteModels(const []);
    });

    AppModelData appModel(String bundleId, String id) => AppModelData(
          id: id,
          name: '$id-name',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          appBundleId: bundleId,
          appName: bundleId,
        );

    Set<String> boxKeys() =>
        HiveStorage.appModelsBox.keys.map((k) => k.toString()).toSet();

    Map<String, AppModelData> byQualifiedId() => {
          for (final m in locator.appModels) m.qualifiedId: m,
        };

    test('不同应用可以注册相同的 localId，对外 id 各自带上 bundleId', () async {
      await locator.addAppModel(appModel('com.a', 'dup'));
      await locator.addAppModel(appModel('com.b', 'dup'));

      final ids = (await locator.getLlmModelList())
          .where((m) => m.isAppModel)
          .map((m) => m.id)
          .toSet();
      expect(ids, {'dup@com.a', 'dup@com.b'});
      expect(locator.appModels, hasLength(2));
    });

    test('Hive 主键是 qualifiedId，而不是会冲突的 localId', () async {
      await locator.addAppModel(appModel('com.a', 'dup'));
      await locator.addAppModel(appModel('com.b', 'dup'));

      expect(boxKeys(), {'dup@com.a', 'dup@com.b'});
    });

    test('升级前以裸 localId 为键的旧数据：可读取、可按 qualifiedId 操作，并在下一次写入时换键', () async {
      await HiveStorage.appModelsBox.put(
        'old',
        const AppModelRecord(id: 'old', name: 'old-name', appBundleId: 'com.a'),
      );
      ModelStore.instance.reloadAppModelsFromStorage();

      expect(locator.appModels.map((m) => m.id), ['old']);
      expect(await locator.toggleAppModelDisabled('old@com.a'), isTrue);
      expect(boxKeys(), {'old@com.a'});
    });

    test('toggle / delete 按 qualifiedId 只命中对应应用的模型', () async {
      await locator.addAppModel(appModel('com.a', 'dup'));
      await locator.addAppModel(appModel('com.b', 'dup'));

      expect(await locator.toggleAppModelDisabled('dup@com.a'), isTrue);
      final models = byQualifiedId();
      expect(models['dup@com.a']!.isDisabled, isTrue);
      expect(models['dup@com.b']!.isDisabled, isFalse);

      expect(await locator.deleteAppModel('dup@com.b'), isTrue);
      expect(byQualifiedId().keys, ['dup@com.a']);
      expect(await locator.deleteAppModel('dup@com.b'), isFalse);
    });

    test('updateAppModel 按 qualifiedId 替换，不影响同 localId 的其他应用', () async {
      await locator.addAppModel(appModel('com.a', 'dup'));
      await locator.addAppModel(appModel('com.b', 'dup'));

      final replaced = await locator.updateAppModel(
        'dup@com.b',
        AppModelData(
          id: 'dup',
          name: 'renamed',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          appBundleId: 'com.b',
          appName: 'com.b',
        ),
      );

      expect(replaced, isTrue);
      final models = byQualifiedId();
      expect(models['dup@com.b']!.name, 'renamed');
      expect(models['dup@com.a']!.name, 'dup-name');
    });

    test('裸 localId 兼容：唯一时命中；多个应用共用时不命中且不改动任何数据', () async {
      await locator.addAppModel(appModel('com.a', 'only'));
      await locator.addAppModel(appModel('com.a', 'dup'));
      await locator.addAppModel(appModel('com.b', 'dup'));

      expect(await locator.toggleAppModelDisabled('only'), isTrue);
      expect(await locator.toggleAppModelDisabled('dup'), isFalse);
      expect(await locator.deleteAppModel('dup'), isFalse);

      final models = byQualifiedId();
      expect(models, hasLength(3));
      expect(models['only@com.a']!.isDisabled, isTrue);
      expect(models['dup@com.a']!.isDisabled, isFalse);
      expect(models['dup@com.b']!.isDisabled, isFalse);
    });

    test('组装期去重：自定义模型 id 与应用模型的 qualifiedId 相同时，第一方保留、应用模型被忽略', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'x@com.a',
          name: 'custom-x',
          baseUrl: 'http://127.0.0.1:3',
        ),
      ]);
      await locator.addAppModel(appModel('com.a', 'x'));

      final hits = (await locator.getLlmModelList())
          .where((m) => m.id == 'x@com.a')
          .toList();
      expect(hits, hasLength(1));
      expect(hits.single.source, LlmModelSource.custom);
    });

    test('collectModelIds 包含已禁用的平台 / 自定义 / 应用模型的 id', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'p-on',
          name: 'platform-on',
          baseUrl: 'http://127.0.0.1:2',
        ),
        RemoteModelRecord(
          id: 'p-off',
          name: 'platform-off',
          baseUrl: 'http://127.0.0.1:2',
          isDisabled: true,
        ),
      ], persist: false);
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'c-on',
          name: 'custom-on',
          baseUrl: 'http://127.0.0.1:3',
        ),
        RemoteModelRecord(
          id: 'c-off',
          name: 'custom-off',
          baseUrl: 'http://127.0.0.1:3',
          isDisabled: true,
        ),
      ]);
      await locator.addAppModel(appModel('com.a', 'a-on'));
      await locator.addAppModel(appModel('com.a', 'a-off'));
      await locator.toggleAppModelDisabled('a-off@com.a');

      final ids = await locator.collectModelIds();

      expect(ids, containsAll(['c-on', 'c-off', 'a-on@com.a', 'a-off@com.a']));
      // 平台模型对外是 12 位 hex（启用与禁用各一个）。
      final hexIds = ids.where(RegExp(r'^[0-9a-f]{12}$').hasMatch);
      expect(hexIds, hasLength(2));
    });
  });
}
