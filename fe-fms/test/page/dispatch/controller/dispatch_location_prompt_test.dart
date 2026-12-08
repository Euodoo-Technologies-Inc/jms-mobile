// When Android's "turn on location accuracy" dialog is declined, every
// further request for a fresh fix opens it again. The map asks for one every
// 10 seconds, so a rider who said no was asked again within seconds, forever.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late int asks;
  late Duration answerAfter;

  setUp(() {
    asks = 0;
    answerAfter = Duration.zero;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async {
        if (call.method == 'getCurrentPosition') {
          asks++;
          await Future<void>.delayed(answerAfter);
          // What the plugin reports when the dialog is declined.
          throw PlatformException(code: 'LOCATION_SERVICES_DISABLED');
        }
        return null; // no last known position either
      },
    );
  });

  test('after a decline the 10 s tracker stops asking; recenter asks again',
      () async {
    final ctrl = DispatchJobsController();

    // The tracker's ticks.
    for (var tick = 0; tick < 3; tick++) {
      await ctrl.refreshRiderPosition(force: true, silent: true);
    }
    expect(asks, 1);

    // The rider taps recenter: that is them asking.
    await ctrl.refreshRiderPosition(force: true);
    expect(asks, 2);
  });

  // The plugin answers when the rider taps, not when the fix's time limit
  // runs out. A rider who reads the dialog first must not get it again.
  testWidgets('a decline that comes after the time limit still counts',
      (tester) async {
    answerAfter = const Duration(seconds: 8);
    final ctrl = DispatchJobsController();

    for (var tick = 0; tick < 3; tick++) {
      final done = ctrl.refreshRiderPosition(force: true, silent: true);
      await tester.pump(const Duration(seconds: 10));
      await done;
    }

    expect(asks, 1);
  });
}
