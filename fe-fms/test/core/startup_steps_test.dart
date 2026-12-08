// One start-up service failing must not cost the app the ones after it.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/services/startup_steps.dart';

void main() {
  test('a step that throws is skipped; the steps after it still run',
      () async {
    final ran = <String>[];
    await runStartupSteps({
      'database': () async => ran.add('database'),
      'connectivity': () async => throw StateError('probe failed'),
      'push': () async => ran.add('push'),
    });
    expect(ran, ['database', 'push']);
  });
}
