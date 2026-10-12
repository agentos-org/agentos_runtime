import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_runtime/src/locator/runtime_service_locator.dart';
import 'package:agentos_runtime/src/model/model_store.dart';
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
}
