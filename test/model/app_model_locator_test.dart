import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:agentos_runtime/src/model/model_store.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/storage/model_records.dart';
import 'package:hive/hive.dart';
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

    // getLlmModelList reads the context length cache in Hive, so Hive needs to be initialized first.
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
      await ModelStore.instance.setPlatformRemoteModels(
        const [],
        persist: false,
      );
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

      // The id of a platform model is re-hashed, so look it up by name.
      final platform = models.singleWhere((m) => m.name == 'platform-model');
      expect(platform.source, LlmModelSource.platform);
      expect(platform.isCustom, isFalse);
      expect(platform.isAppModel, isFalse);

      final custom = byId(models, 'custom-1');
      expect(custom.source, LlmModelSource.custom);

      // The external id of an app model is the recorded id (the hashid generated by the gateway at registration).
      final app = byId(models, 'app-1');
      expect(app.source, LlmModelSource.app);
      // App models are likewise isRemote=true and isCustom=false, and must be distinguished from platform models.
      expect(app.isRemote, isTrue);
      expect(app.isCustom, isFalse);
    });

    test('应用模型携带 appName 与 appBundleId', () async {
      await locator.addAppModel(_model(id: 'app-1', task: 'chat'));

      final app = byId(await locator.getLlmModelList(), 'app-1');
      expect(app.appBundleId, 'com.example.app');
      expect(app.appName, 'Example');
      expect(app.toJson()['source'], 'app');
      expect(app.toJson()['appName'], 'Example');
    });

    test('appName 为空时回退为 bundleId，应用分组始终有可展示名称', () async {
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

      final app = byId(await locator.getLlmModelList(), 'legacy-app');
      expect(app.source, LlmModelSource.app);
      expect(app.appName, 'com.example.legacy');
    });

    test('已禁用的应用模型不会出现在列表里', () async {
      await locator.addAppModel(_model(id: 'app-off', task: 'chat'));
      await locator.toggleAppModelDisabled('app-off');

      final models = await locator.getLlmModelList();
      expect(models.where((m) => m.id == 'app-off'), isEmpty);
    });

    test('平台 / 自定义 / 应用模型对外携带 maxOutputTokens，未设置时不输出', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'platform-max',
          name: 'platform-max-model',
          baseUrl: 'http://127.0.0.1:2',
          contextSize: 128000,
          maxOutputTokens: 8192,
        ),
      ], persist: false);
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-max',
          name: 'custom-max-model',
          baseUrl: 'http://127.0.0.1:3',
          contextSize: 32768,
          maxOutputTokens: 4096,
        ),
        RemoteModelRecord(
          id: 'custom-no-max',
          name: 'custom-no-max-model',
          baseUrl: 'http://127.0.0.1:3',
        ),
      ]);
      await locator.addAppModel(
        AppModelData(
          id: 'app-max',
          name: 'app-max-name',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          contextSize: 65536,
          maxOutputTokens: 16384,
          appBundleId: 'com.example.app',
          appName: 'Example',
        ),
      );

      final models = await locator.getLlmModelList();

      final platform = models.singleWhere((m) => m.name == 'platform-max-model');
      expect(platform.contextWindowSize, 128000);
      expect(platform.maxOutputTokens, 8192);
      expect(platform.toJson()['maxOutputTokens'], 8192);

      final custom = byId(models, 'custom-max');
      expect(custom.maxOutputTokens, 4096);

      final app = byId(models, 'app-max');
      expect(app.contextWindowSize, 65536);
      expect(app.maxOutputTokens, 16384);
      expect(app.toJson()['maxOutputTokens'], 16384);

      final unset = byId(models, 'custom-no-max');
      expect(unset.maxOutputTokens, isNull);
      expect(unset.toJson().containsKey('maxOutputTokens'), isFalse);
    });

    test('应用模型的 maxOutputTokens 在 update / toggle 后保持', () async {
      await locator.addAppModel(
        AppModelData(
          id: 'app-keep',
          name: 'app-keep-name',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          maxOutputTokens: 2048,
          appBundleId: 'com.example.app',
          appName: 'Example',
        ),
      );
      expect(
        locator.appModels.singleWhere((m) => m.id == 'app-keep').maxOutputTokens,
        2048,
      );

      expect(await locator.toggleAppModelDisabled('app-keep'), isTrue);
      expect(await locator.toggleAppModelDisabled('app-keep'), isTrue);
      expect(
        locator.appModels.singleWhere((m) => m.id == 'app-keep').maxOutputTokens,
        2048,
      );

      final replaced = await locator.updateAppModel(
        'app-keep',
        AppModelData(
          id: 'app-keep',
          name: 'app-keep-name',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          maxOutputTokens: 4096,
          appBundleId: 'com.example.app',
          appName: 'Example',
        ),
      );
      expect(replaced, isTrue);
      expect(
        locator.appModels.singleWhere((m) => m.id == 'app-keep').maxOutputTokens,
        4096,
      );
    });

    test('自定义模型切换禁用状态后保留 maxOutputTokens', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-toggle',
          name: 'custom-toggle-model',
          baseUrl: 'http://127.0.0.1:3',
          contextSize: 8192,
          maxOutputTokens: 1024,
        ),
      ]);

      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(
          'custom-toggle',
        ),
        isTrue,
      );
      final toggled = ModelStore.instance.customRemoteModels.single;
      expect(toggled.isDisabled, isTrue);
      expect(toggled.contextSize, 8192);
      expect(toggled.maxOutputTokens, 1024);
    });

    test('自定义模型切换禁用状态后保留权益卡字段', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-card',
          name: 'custom-card-model',
          baseUrl: 'http://127.0.0.1:3',
          benefitCardId: 'card-x',
          benefitCardName: 'Card X',
        ),
      ]);

      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(
          'custom-card',
        ),
        isTrue,
      );
      final toggled = ModelStore.instance.customRemoteModels.single;
      expect(toggled.benefitCardId, 'card-x');
      expect(toggled.benefitCardName, 'Card X');
    });

    test('权益卡模型仍是 platform，名称与别名保持原样，并平铺权益卡字段', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'bc_1',
          name: 'gpt-x',
          alias: 'gpt',
          baseUrl: 'http://127.0.0.1:2',
          benefitCardId: 'card-a',
          benefitCardName: 'Card A',
        ),
        RemoteModelRecord(
          id: 'subscription:gpt',
          name: 'gpt-x',
          alias: 'gpt',
          baseUrl: 'http://127.0.0.1:2',
        ),
      ], persist: false);

      final models = await locator.getLlmModelList();
      final card = models.singleWhere((m) => m.isBenefitCard);
      final plan = models.singleWhere((m) => !m.isBenefitCard && m.name == 'gpt-x');

      expect(card.source, LlmModelSource.platform);
      expect(card.name, 'gpt-x');
      expect(card.alias, 'gpt');
      expect(card.benefitCardId, 'card-a');
      expect(card.benefitCardName, 'Card A');
      expect(card.toJson()['isBenefitCard'], isTrue);
      expect(card.toJson()['benefitCardId'], 'card-a');
      expect(card.toJson()['benefitCardName'], 'Card A');

      // The plan model is listed as before, without any card field.
      expect(plan.source, LlmModelSource.platform);
      expect(plan.alias, 'gpt');
      expect(plan.benefitCardId, isNull);
      expect(plan.benefitCardName, isNull);
      expect(plan.toJson().containsKey('isBenefitCard'), isFalse);

      // Same plain name twice, told apart by the id and the card fields.
      expect(card.id, isNot(plan.id));
    });

    test('权益卡字段不改变模型 id，存储记录保持原样', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'bc_1',
          name: 'gpt-x',
          baseUrl: 'http://127.0.0.1:2',
        ),
      ], persist: false);
      final withoutCard = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'gpt-x');

      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'bc_1',
          name: 'gpt-x',
          baseUrl: 'http://127.0.0.1:2',
          benefitCardId: 'card-a',
          benefitCardName: 'Card A',
        ),
      ], persist: false);
      final withCard = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'gpt-x');

      expect(withCard.id, withoutCard.id);
      expect(withCard.isBenefitCard, isTrue);
      expect(withoutCard.isBenefitCard, isFalse);

      final stored = ModelStore.instance.platformRemoteModels.single;
      expect(stored.name, 'gpt-x');
      expect(stored.benefitCardId, 'card-a');
    });

    test('卡 id 为空白时不算权益卡模型，也不下发任何权益卡字段', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'blank-card',
          name: 'blank-card-model',
          baseUrl: 'http://127.0.0.1:2',
          benefitCardId: '   ',
          benefitCardName: 'Orphan name',
        ),
      ], persist: false);

      final model = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'blank-card-model');

      expect(model.isBenefitCard, isFalse);
      expect(model.benefitCardId, isNull);
      expect(model.benefitCardName, isNull);
      expect(model.toJson().containsKey('benefitCardName'), isFalse);
    });

    test('RemoteModelRecord.isBenefitCard 只取决于卡 id', () {
      expect(const RemoteModelRecord(id: 'c', name: 'n').isBenefitCard, isFalse);
      expect(
        const RemoteModelRecord(id: 'c', name: 'n', benefitCardName: 'Only name')
            .isBenefitCard,
        isFalse,
      );
      expect(
        const RemoteModelRecord(id: 'c', name: 'n', benefitCardId: 'x')
            .isBenefitCard,
        isTrue,
      );
    });

    test('系统模型下发 billingType，权益卡模型不带 billingType', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'subscription:free-model',
          name: 'free-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.free,
        ),
        RemoteModelRecord(
          id: 'subscription:plan-model',
          name: 'plan-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.plan,
        ),
        RemoteModelRecord(
          id: 'bc_payg',
          name: 'payg-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.payAsYouGo,
        ),
        RemoteModelRecord(
          id: 'bc_card',
          name: 'card-model',
          baseUrl: 'http://127.0.0.1:2',
          benefitCardId: 'card-a',
          benefitCardName: 'Card A',
          // Stale value: a benefit card model is billed through its card.
          billingType: LlmModelBillingType.payAsYouGo,
        ),
        RemoteModelRecord(
          id: 'unknown-billing',
          name: 'unknown-model',
          baseUrl: 'http://127.0.0.1:2',
        ),
      ], persist: false);

      final models = {
        for (final m in await locator.getLlmModelList()) m.name: m,
      };

      expect(models['free-model']!.billingType, LlmModelBillingType.free);
      expect(models['free-model']!.toJson()['billingType'], 'free');
      expect(models['plan-model']!.toJson()['billingType'], 'plan');
      expect(models['payg-model']!.toJson()['billingType'], 'payAsYouGo');

      expect(models['card-model']!.isBenefitCard, isTrue);
      expect(models['card-model']!.billingType, isNull);
      expect(models['card-model']!.toJson().containsKey('billingType'), isFalse);

      expect(models['unknown-model']!.billingType, isNull);
      expect(models['unknown-model']!.toJson().containsKey('billingType'), isFalse);
    });

    test('自定义模型即使记录里有 billingType 也不下发', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-billing',
          name: 'custom-billing-model',
          baseUrl: 'http://127.0.0.1:3',
          billingType: LlmModelBillingType.free,
        ),
      ]);

      final model = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'custom-billing-model');

      expect(model.source, LlmModelSource.custom);
      expect(model.billingType, isNull);
      expect(model.toJson().containsKey('billingType'), isFalse);
    });

    test('切换禁用状态时保留 billingType', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-keep',
          name: 'custom-keep-model',
          baseUrl: 'http://127.0.0.1:3',
          billingType: LlmModelBillingType.plan,
        ),
      ]);

      await ModelStore.instance.toggleCustomRemoteModelDisabled('custom-keep');

      expect(
        ModelStore.instance.customRemoteModels.single.billingType,
        LlmModelBillingType.plan,
      );
    });

    test('Hive 持久化后重新打开仍能读回 maxOutputTokens', () async {
      final customBox = HiveStorage.customRemoteModelsBox;
      final appBox = HiveStorage.appModelsBox;
      final customName = customBox.name;
      final appName = appBox.name;

      await customBox.put(
        'persist-custom',
        const RemoteModelRecord(
          id: 'persist-custom',
          name: 'persist-custom-model',
          contextSize: 8192,
          maxOutputTokens: 2048,
          benefitCardId: 'card-a',
          benefitCardName: 'Card A',
        ),
      );
      await customBox.put(
        'persist-billing',
        const RemoteModelRecord(
          id: 'persist-billing',
          name: 'persist-billing-model',
          billingType: LlmModelBillingType.payAsYouGo,
        ),
      );
      await customBox.put(
        'persist-ungrouped',
        const RemoteModelRecord(
          id: 'persist-ungrouped',
          name: 'persist-ungrouped-model',
        ),
      );
      await appBox.put(
        'persist-app',
        const AppModelRecord(
          id: 'persist-app',
          name: 'persist-app-model',
          contextSize: 16384,
          maxOutputTokens: 4096,
          appBundleId: 'com.example.app',
          appName: 'Example',
        ),
      );
      await customBox.close();
      await appBox.close();

      final reopenedCustom = await Hive.openBox<RemoteModelRecord>(customName);
      final reopenedApp = await Hive.openBox<AppModelRecord>(appName);
      try {
        final custom = reopenedCustom.get('persist-custom')!;
        expect(custom.contextSize, 8192);
        expect(custom.maxOutputTokens, 2048);
        expect(custom.isDisabled, isFalse);
        expect(custom.benefitCardId, 'card-a');
        expect(custom.benefitCardName, 'Card A');
        final ungrouped = reopenedCustom.get('persist-ungrouped')!;
        expect(ungrouped.benefitCardId, isNull);
        expect(ungrouped.benefitCardName, isNull);
        expect(ungrouped.billingType, isNull);
        expect(custom.billingType, isNull);
        expect(
          reopenedCustom.get('persist-billing')!.billingType,
          LlmModelBillingType.payAsYouGo,
        );

        final app = reopenedApp.get('persist-app')!;
        expect(app.contextSize, 16384);
        expect(app.maxOutputTokens, 4096);
        expect(app.appBundleId, 'com.example.app');
        expect(app.appName, 'Example');
      } finally {
        await reopenedCustom.delete('persist-custom');
        await reopenedCustom.delete('persist-billing');
        await reopenedCustom.delete('persist-ungrouped');
        await reopenedApp.delete('persist-app');
      }
    });
  });

  group('应用模型 id 就是 hashid', () {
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

    Map<String, AppModelData> appModelsById() => {
      for (final m in locator.appModels) m.id: m,
    };

    test('对外 id 与 Hive 主键都是模型的 hashid', () async {
      await locator.addAppModel(appModel('com.a', 'a1b2c3d4e5f6'));
      await locator.addAppModel(appModel('com.b', '0123456789ab'));

      final ids = (await locator.getLlmModelList())
          .where((m) => m.isAppModel)
          .map((m) => m.id)
          .toSet();
      expect(ids, {'a1b2c3d4e5f6', '0123456789ab'});
      expect(boxKeys(), {'a1b2c3d4e5f6', '0123456789ab'});
      expect(locator.appModels, hasLength(2));
    });

    test('toggle / delete 按 hashid 只命中对应的模型', () async {
      await locator.addAppModel(appModel('com.a', 'id-a'));
      await locator.addAppModel(appModel('com.b', 'id-b'));

      expect(await locator.toggleAppModelDisabled('id-a'), isTrue);
      final models = appModelsById();
      expect(models['id-a']!.isDisabled, isTrue);
      expect(models['id-b']!.isDisabled, isFalse);

      expect(await locator.deleteAppModel('id-b'), isTrue);
      expect(appModelsById().keys, ['id-a']);
      expect(await locator.deleteAppModel('id-b'), isFalse);
    });

    test('updateAppModel 按 hashid 替换，不影响其他模型', () async {
      await locator.addAppModel(appModel('com.a', 'id-a'));
      await locator.addAppModel(appModel('com.b', 'id-b'));

      final replaced = await locator.updateAppModel(
        'id-b',
        AppModelData(
          id: 'id-b',
          name: 'renamed',
          task: 'chat',
          baseUrl: 'http://127.0.0.1:1',
          appBundleId: 'com.b',
          appName: 'com.b',
        ),
      );

      expect(replaced, isTrue);
      final models = appModelsById();
      expect(models['id-b']!.name, 'renamed');
      expect(models['id-a']!.name, 'id-a-name');
    });

    test('未知 id 不命中，也不改动任何数据', () async {
      await locator.addAppModel(appModel('com.a', 'id-a'));

      expect(await locator.toggleAppModelDisabled('missing'), isFalse);
      expect(await locator.deleteAppModel('missing'), isFalse);
      expect(
        await locator.updateAppModel('missing', appModel('com.a', 'missing')),
        isFalse,
      );

      final models = appModelsById();
      expect(models.keys, ['id-a']);
      expect(models['id-a']!.isDisabled, isFalse);
    });

    test('组装期去重：自定义模型 id 与应用模型 id 相同时，第一方保留、应用模型被忽略', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'same-id',
          name: 'custom-x',
          baseUrl: 'http://127.0.0.1:3',
        ),
      ]);
      await locator.addAppModel(appModel('com.a', 'same-id'));

      final hits = (await locator.getLlmModelList())
          .where((m) => m.id == 'same-id')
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
      await locator.toggleAppModelDisabled('a-off');

      final ids = await locator.collectModelIds();

      expect(ids, containsAll(['c-on', 'c-off', 'a-on', 'a-off']));
      // A platform model is exposed as a 12-character hex (one each for enabled and disabled).
      final hexIds = ids.where(RegExp(r'^[0-9a-f]{12}$').hasMatch);
      expect(hexIds, hasLength(2));
    });
  });
}
