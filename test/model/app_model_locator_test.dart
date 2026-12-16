import 'dart:io';

import 'package:agentos_api/agentos_api.dart' hide ModelTask;
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:agentos_runtime/src/model/model_repository.dart';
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
    endpointProtocol: CustomModelEndpoint.values
        .firstWhere((e) => e.task == task)
        .path,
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

    test('old App records stay manageable but require a protocol to be discoverable', () async {
      await locator.addAppModel(
        const AppModelData(
          id: 'old',
          name: 'old',
          appBundleId: 'com.example',
          baseUrl: 'http://localhost:9000',
        ),
      );
      expect(locator.appModels.single.id, 'old');
      expect(
        (await locator.getLlmModelList()).where((m) => m.id == 'old'),
        isEmpty,
      );
      await locator.updateAppModel(
        'old',
        const AppModelData(
          id: 'old',
          name: 'old',
          appBundleId: 'com.example',
          task: 'music',
          provider: 'stable-audio-3',
          endpointProtocol: '/v1/music',
          baseUrl: 'http://localhost:9000',
        ),
      );
      await locator.toggleAppModelDisabled('old');
      await locator.toggleAppModelDisabled('old');
      final active = (await locator.getLlmModelList()).singleWhere(
        (m) => m.id == 'old',
      );
      expect(active.provider, 'stable-audio-3');
      expect(active.endpointProtocol, '/v1/music');
    });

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

    test('preserves Realtime routes for persisted custom and app models', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-live',
          name: 'voice-cloud',
          task: ModelTask.realtime,
          provider: 'qwen',
          modelEndpoints: ['/v1/realtime'],
          adapterSettings: '{"inputRate":16000}',
          inputModalities: [Modality.text, Modality.audio],
          outputModalities: [Modality.audio],
          baseUrl: 'wss://example.test',
        ),
      ]);
      await locator.addAppModel(
        _model(id: 'app-live', task: 'realtime', stream: true),
      );
      expect(
        HiveStorage.customRemoteModelsBox.get('custom-live')?.task,
        ModelTask.realtime,
      );
      expect(HiveStorage.appModelsBox.get('app-live')?.task, ModelTask.realtime);

      final models = await locator.getLlmModelList();
      final custom = byId(models, 'custom-live');
      final app = byId(models, 'app-live');
      expect(custom.source, LlmModelSource.custom);
      expect(app.source, LlmModelSource.app);
      expect(custom.adapterSettings, '{"inputRate":16000}');
      for (final model in [custom, app]) {
        expect(model.task, 'realtime');
        expect(model.declaredEndpoints, [CustomModelEndpoint.realtime]);
        expect(model.agentEndpoint, isNull);
      }
      expect(app.inputModalities, ['text', 'audio']);
      expect(app.outputModalities, ['text', 'audio']);
    });

    test('preserves media tasks for discoverable custom and app models', () async {
      const outputByTask = {
        ModelTask.image: Modality.image,
        ModelTask.video: Modality.video,
        ModelTask.music: Modality.audio,
      };
      await ModelStore.instance.setCustomRemoteModels([
        for (final entry in outputByTask.entries)
          RemoteModelRecord(
            id: 'custom-${entry.key.name}',
            name: 'custom-${entry.key.name}',
            task: entry.key,
            outputModalities: [entry.value],
            baseUrl: 'http://127.0.0.1:1',
          ),
      ]);
      for (final task in outputByTask.keys) {
        await locator.addAppModel(_model(id: 'app-${task.name}', task: task.name));
      }

      final models = await locator.getLlmModelList();
      for (final entry in outputByTask.entries) {
        final task = entry.key.name;
        final custom = byId(models, 'custom-$task');
        final app = byId(models, 'app-$task');
        expect(custom.source, LlmModelSource.custom);
        expect(app.source, LlmModelSource.app);
        for (final model in [custom, app]) {
          expect(model.task, task);
          expect(model.inputModalities, ['text']);
          expect(model.outputModalities, [entry.value.value]);
        }
      }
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
          endpointProtocol: '/v1/chat/completions',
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
          endpointProtocol: '/v1/chat/completions',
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
          endpointProtocol: '/v1/chat/completions',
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
          endpointProtocol: '/v1/chat/completions',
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

    test('自定义模型切换禁用状态后保留计费字段', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-card',
          name: 'custom-card-model',
          baseUrl: 'http://127.0.0.1:3',
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card X',
        ),
        RemoteModelRecord(
          id: 'custom-plan',
          name: 'custom-plan-model',
          baseUrl: 'http://127.0.0.1:3',
          billingType: LlmModelBillingType.inPlan,
          planNameZh: '专业版',
          planNameEn: 'Pro',
        ),
      ]);

      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(
          'custom-card',
        ),
        isTrue,
      );
      expect(
        await ModelStore.instance.toggleCustomRemoteModelDisabled(
          'custom-plan',
        ),
        isTrue,
      );
      final toggled = {
        for (final m in ModelStore.instance.customRemoteModels) m.id: m,
      };
      expect(toggled['custom-card']!.billingType, LlmModelBillingType.benefitCard);
      expect(toggled['custom-card']!.cardName, 'Card X');
      expect(toggled['custom-plan']!.billingType, LlmModelBillingType.inPlan);
      expect(toggled['custom-plan']!.planNameZh, '专业版');
      expect(toggled['custom-plan']!.planNameEn, 'Pro');
    });

    test('权益卡模型仍是 platform，名称与别名保持原样，并平铺服务端计费字段', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'card-binding',
          name: 'gpt-x',
          alias: 'gpt',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card A',
        ),
        RemoteModelRecord(
          id: 'plan-binding',
          name: 'gpt-x',
          alias: 'gpt',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.inPlan,
          planNameZh: '专业版',
          planNameEn: 'Pro',
        ),
      ], persist: false);

      final models = await locator.getLlmModelList();
      final card = models.singleWhere(
        (m) => m.billingType == LlmModelBillingType.benefitCard,
      );
      final plan = models.singleWhere(
        (m) => m.billingType == LlmModelBillingType.inPlan,
      );

      expect(card.source, LlmModelSource.platform);
      expect(card.name, 'gpt-x');
      expect(card.alias, 'gpt');
      expect(card.cardName, 'Card A');
      expect(card.toJson()['billingType'], 'benefit card');
      expect(card.toJson()['cardName'], 'Card A');
      expect(card.toJson().containsKey('isBenefitCard'), isFalse);
      expect(card.toJson().containsKey('benefitCardId'), isFalse);

      // The plan model carries its plan names and no card name.
      expect(plan.source, LlmModelSource.platform);
      expect(plan.alias, 'gpt');
      expect(plan.cardName, isNull);
      expect(plan.toJson()['billingType'], 'in plan');
      expect(plan.toJson()['planNameZh'], '专业版');
      expect(plan.toJson()['planNameEn'], 'Pro');
      expect(plan.toJson().containsKey('cardName'), isFalse);

      // Same plain name twice, told apart by the id and the billing fields.
      expect(card.id, isNot(plan.id));
    });

    test('计费字段不改变模型 id，存储记录保持原样', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'binding-1',
          name: 'gpt-x',
          baseUrl: 'http://127.0.0.1:2',
        ),
      ], persist: false);
      final withoutCard = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'gpt-x');

      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'binding-1',
          name: 'gpt-x',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card A',
        ),
      ], persist: false);
      final withCard = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'gpt-x');

      expect(withCard.id, withoutCard.id);
      expect(withCard.billingType, LlmModelBillingType.benefitCard);
      expect(withoutCard.billingType, isNull);

      final stored = ModelStore.instance.platformRemoteModels.single;
      expect(stored.name, 'gpt-x');
      expect(stored.cardName, 'Card A');
    });

    test('卡名为空白时不下发 cardName', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'blank-card',
          name: 'blank-card-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.benefitCard,
          cardName: '   ',
        ),
      ], persist: false);

      final model = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'blank-card-model');

      expect(model.toJson()['billingType'], 'benefit card');
      expect(model.toJson().containsKey('cardName'), isFalse);
    });

    test('系统模型下发服务端的 billingType 取值', () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'free-binding',
          name: 'free-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.free,
          planNameEn: 'Free',
        ),
        RemoteModelRecord(
          id: 'plan-binding',
          name: 'plan-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.inPlan,
        ),
        RemoteModelRecord(
          id: 'payg-binding',
          name: 'payg-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.payAsYouGo,
        ),
        RemoteModelRecord(
          id: 'card-binding',
          name: 'card-model',
          baseUrl: 'http://127.0.0.1:2',
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card A',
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
      expect(models['free-model']!.toJson()['planNameEn'], 'Free');
      expect(models['plan-model']!.toJson()['billingType'], 'in plan');
      expect(models['payg-model']!.toJson()['billingType'], 'pay as you go');
      expect(models['card-model']!.toJson()['billingType'], 'benefit card');
      expect(models['card-model']!.toJson()['cardName'], 'Card A');

      expect(models['unknown-model']!.billingType, isNull);
      for (final key in ['billingType', 'cardName', 'planNameZh', 'planNameEn']) {
        expect(models['unknown-model']!.toJson().containsKey(key), isFalse, reason: key);
      }
    });

    RemoteModelRecord record(
      String name, {
      LlmModelBillingType? billingType,
      String? cardName,
      bool isDisabled = false,
    }) => RemoteModelRecord(
      id: '$name-binding',
      name: name,
      baseUrl: 'http://127.0.0.1:2',
      billingType: billingType,
      cardName: cardName,
      isDisabled: isDisabled,
    );

    List<String> platformNames(List<LlmModelInfo> models) => [
      for (final m in models)
        if (m.source == LlmModelSource.platform) m.name,
    ];

    test('系统模型按 free、in plan、pay as you go、未知、benefit card 的默认顺序列出', () async {
      await ModelStore.instance.setPlatformRemoteModels([
        record('payg-1', billingType: LlmModelBillingType.payAsYouGo),
        record('card-1', billingType: LlmModelBillingType.benefitCard, cardName: 'Card B'),
        record('unknown-1'),
        record('free-1', billingType: LlmModelBillingType.free),
        record('plan-1', billingType: LlmModelBillingType.inPlan),
        record('payg-2', billingType: LlmModelBillingType.payAsYouGo),
        record('free-off', billingType: LlmModelBillingType.free, isDisabled: true),
        record('card-2', billingType: LlmModelBillingType.benefitCard, cardName: 'Card A'),
        record('free-2', billingType: LlmModelBillingType.free),
        record('plan-2', billingType: LlmModelBillingType.inPlan),
      ], persist: false);

      final names = platformNames(await locator.getLlmModelList());

      // One billing type keeps the order of the server; disabled models stay out.
      expect(names, [
        'free-1',
        'free-2',
        'plan-1',
        'plan-2',
        'payg-1',
        'payg-2',
        'unknown-1',
        'card-1',
        'card-2',
      ]);
    });

    test('没有计费类型的系统模型（开源服务端）保持服务端顺序', () async {
      await ModelStore.instance.setPlatformRemoteModels([
        record('m-3'),
        record('m-1'),
        record('m-2'),
      ], persist: false);

      expect(platformNames(await locator.getLlmModelList()), ['m-3', 'm-1', 'm-2']);
    });

    test('只重排系统模型，自定义模型和应用模型仍排在系统模型之后', () async {
      await ModelStore.instance.setPlatformRemoteModels([
        record('payg-1', billingType: LlmModelBillingType.payAsYouGo),
        record('free-1', billingType: LlmModelBillingType.free),
      ], persist: false);
      await ModelStore.instance.setCustomRemoteModels([
        const RemoteModelRecord(id: 'custom-1', name: 'custom-model', baseUrl: 'http://127.0.0.1:3'),
      ]);
      await locator.addAppModel(_model(id: 'app-1', task: 'chat'));

      final models = await locator.getLlmModelList();
      final sources = [
        for (final m in models)
          if (m.source != LlmModelSource.local) m.source,
      ];

      expect(sources, [
        LlmModelSource.platform,
        LlmModelSource.platform,
        LlmModelSource.custom,
        LlmModelSource.app,
      ]);
      expect(platformNames(models), ['free-1', 'payg-1']);
    });

    test('自定义模型即使记录里有计费字段也不下发', () async {
      await ModelStore.instance.setCustomRemoteModels(const [
        RemoteModelRecord(
          id: 'custom-billing',
          name: 'custom-billing-model',
          baseUrl: 'http://127.0.0.1:3',
          billingType: LlmModelBillingType.free,
          cardName: 'Card',
          planNameZh: '套餐',
          planNameEn: 'Plan',
        ),
      ]);

      final model = (await locator.getLlmModelList())
          .singleWhere((m) => m.name == 'custom-billing-model');

      expect(model.source, LlmModelSource.custom);
      expect(model.billingType, isNull);
      expect(model.cardName, isNull);
      expect(model.planNameZh, isNull);
      expect(model.planNameEn, isNull);
      for (final key in ['billingType', 'cardName', 'planNameZh', 'planNameEn']) {
        expect(model.toJson().containsKey(key), isFalse, reason: key);
      }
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
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card A',
        ),
      );
      await customBox.put(
        'persist-billing',
        const RemoteModelRecord(
          id: 'persist-billing',
          name: 'persist-billing-model',
          billingType: LlmModelBillingType.inPlan,
          planNameZh: '专业版',
          planNameEn: 'Pro',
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
          task: ModelTask.image,
          provider: 'local-qwen-image',
          endpointProtocol: '/api/v1/images',
          adapterSettings: '{"workflow":{"1":{}},"inputs":{"prompt":"1.text"}}',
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
        expect(custom.billingType, LlmModelBillingType.benefitCard);
        expect(custom.cardName, 'Card A');
        final ungrouped = reopenedCustom.get('persist-ungrouped')!;
        expect(ungrouped.cardName, isNull);
        expect(ungrouped.billingType, isNull);
        expect(ungrouped.planNameZh, isNull);
        expect(ungrouped.planNameEn, isNull);
        final billing = reopenedCustom.get('persist-billing')!;
        expect(billing.billingType, LlmModelBillingType.inPlan);
        expect(billing.planNameZh, '专业版');
        expect(billing.planNameEn, 'Pro');
        expect(billing.cardName, isNull);

        final app = reopenedApp.get('persist-app')!;
        expect(app.endpointProtocol, '/api/v1/images');
        expect(app.provider, 'local-qwen-image');
        expect(
          app.adapterSettings,
          '{"workflow":{"1":{}},"inputs":{"prompt":"1.text"}}',
        );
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
      endpointProtocol: '/v1/chat/completions',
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
          endpointProtocol: '/v1/chat/completions',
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
