import 'dart:io';

import 'package:agentos_api/agentos_api.dart' show LlmModelBillingType;
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:agentos_runtime/src/model/model_repository.dart';
import 'package:agentos_runtime/src/model/model_store.dart';
import 'package:agentos_runtime/src/storage/hive_storage.dart';
import 'package:agentos_runtime/src/storage/model_records.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;
  late RuntimeServiceLocator locator;

  // getLlmModelList reads the context length cache in Hive, so Hive needs to be initialized first.
  setUpAll(() async {
    tempRoot = await Directory.systemTemp.createTemp(
      'agentos_platform_adapter_',
    );
    await HiveStorage.init(tempRoot.path);
  });

  tearDownAll(() async {
    await HiveStorage.close();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  setUp(() {
    locator = RuntimeServiceLocator();
  });

  tearDown(() async {
    await ModelStore.instance.setPlatformRemoteModels(const [], persist: false);
    await ModelStore.instance.setCustomRemoteModels(const []);
  });

  Future<Map<String, String>> adaptersByName() async {
    final models = await locator.getLlmModelList();
    return {for (final model in models) model.name: model.provider};
  }

  test('platform Claude models use the anthropic adapter', () async {
    await ModelStore.instance.setPlatformRemoteModels(const [
      RemoteModelRecord(
        id: 'platform-claude',
        name: 'claude-haiku-5-5',
        provider: 'openai_compatible',
        baseUrl: 'https://platform.example/v1',
        capabilities: ModelCapabilities(stream: true, toolCall: true),
      ),
      RemoteModelRecord(
        id: 'platform-gpt',
        name: 'gpt-6-luna',
        provider: 'openai_compatible',
        baseUrl: 'https://platform.example/v1',
        capabilities: ModelCapabilities(stream: true, toolCall: true),
      ),
      RemoteModelRecord(
        id: 'platform-deepseek',
        name: 'deepseek-v4-flash',
        provider: 'deepseek',
        baseUrl: 'https://platform.example/v1',
        capabilities: ModelCapabilities(stream: true, toolCall: true),
      ),
    ], persist: false);

    final adapters = await adaptersByName();

    expect(adapters['claude-haiku-5-5'], 'anthropic');
    expect(adapters['gpt-6-luna'], 'openai');
    expect(adapters['deepseek-v4-flash'], 'deepseek');
  });

  test(
    'benefit card Claude models use the anthropic adapter as well',
    () async {
      await ModelStore.instance.setPlatformRemoteModels(const [
        RemoteModelRecord(
          id: 'card-claude',
          name: 'claude-sonnet-5',
          provider: 'openai_compatible',
          baseUrl: 'https://platform.example/v1',
          billingType: LlmModelBillingType.benefitCard,
          cardName: 'Card',
          capabilities: ModelCapabilities(stream: true, toolCall: true),
        ),
      ], persist: false);

      expect((await adaptersByName())['claude-sonnet-5'], 'anthropic');
    },
  );

  test('custom models keep the provider chosen by the user', () async {
    await ModelStore.instance.setCustomRemoteModels(const [
      RemoteModelRecord(
        id: 'custom-claude-compatible',
        name: 'claude-via-openrouter',
        provider: 'openai_compatible',
        baseUrl: 'https://openrouter.example/v1',
        capabilities: ModelCapabilities(stream: true, toolCall: true),
      ),
      RemoteModelRecord(
        id: 'custom-claude-native',
        name: 'claude-native',
        provider: 'anthropic',
        baseUrl: 'https://api.anthropic.com',
        capabilities: ModelCapabilities(stream: true, toolCall: true),
      ),
    ]);

    final adapters = await adaptersByName();

    expect(adapters['claude-via-openrouter'], 'openai');
    expect(adapters['claude-native'], 'anthropic');
  });
}
