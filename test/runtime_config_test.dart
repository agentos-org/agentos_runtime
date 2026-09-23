import 'package:agentos_runtime/agentos_runtime.dart';
import 'package:test/test.dart';

void main() {
  test('Harness sidecar remains opt-in for shared runtime consumers', () {
    const defaults = RuntimeConfig();
    expect(defaults.startHarness, isFalse);
    expect(defaults.harnessPort, ApiConfig.defaultHarnessPort);

    const enabled = RuntimeConfig(
      startHarness: true,
      harnessPort: 19538,
      harnessNodeBin: '/opt/node/bin/node',
    );
    expect(enabled.startHarness, isTrue);
    expect(enabled.harnessPort, 19538);
    expect(enabled.harnessNodeBin, '/opt/node/bin/node');
  });
}
