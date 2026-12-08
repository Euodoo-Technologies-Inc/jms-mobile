import 'dart:developer';

/// Runs the start-up steps in order. A step that throws is logged and
/// skipped, so the steps after it still run: the app is already on screen by
/// then (#62), and a failed database open must not also cost it its push,
/// sync and GPS services for the whole session.
Future<void> runStartupSteps(
  Map<String, Future<void> Function()> steps,
) async {
  for (final MapEntry(key: name, value: step) in steps.entries) {
    try {
      await step();
    } catch (e, stack) {
      log(
        'Start-up step "$name" failed: $e',
        name: 'startup',
        level: 1000,
        stackTrace: stack,
      );
    }
  }
}
