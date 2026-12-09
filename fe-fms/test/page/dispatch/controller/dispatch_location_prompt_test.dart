// When Android's "turn on location accuracy" dialog is declined, every
// further request for a fresh fix opens it again. The map asks for one every
// 10 seconds, so a rider who said no was asked again within seconds, forever.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/theme/theme_controller.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_jobs_page.dart';
import 'package:fms/page/dispatch/service/dispatch_notice_service.dart';
import 'package:geolocator/geolocator.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Jobs controller with no polling or network; its GPS calls are real.
class _Jobs extends DispatchJobsController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late int asks;
  late Duration answerAfter;
  late bool accepted;

  setUp(() {
    asks = 0;
    answerAfter = Duration.zero;
    accepted = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async {
        if (call.method == 'getCurrentPosition') {
          asks++;
          await Future<void>.delayed(answerAfter);
          if (accepted) {
            return {
              'latitude': 13.4,
              'longitude': 121.2,
              'timestamp': DateTime.now().millisecondsSinceEpoch,
            };
          }
          // What the plugin reports when the dialog is declined.
          throw PlatformException(code: 'LOCATION_SERVICES_DISABLED');
        }
        return switch (call.method) {
          'isLocationServiceEnabled' => true,
          'checkPermission' => 3, // while in use
          _ => null, // no last known position either
        };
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

  // At a cold start with a job on the way, the map and the GPS ping both
  // ask in the same instant. Each ask opens Android's dialog, so two at once
  // put two on screen, one behind the other.
  testWidgets('two asks at once open one dialog, and a decline answers both',
      (tester) async {
    answerAfter = const Duration(seconds: 8);
    final ctrl = DispatchJobsController();

    final map = ctrl.freshFix(LocationAccuracy.medium, const Duration(seconds: 6));
    final ping = ctrl.freshFix(LocationAccuracy.high, const Duration(seconds: 8));
    unawaited(map.then((_) {}, onError: (_) {}));
    unawaited(ping.then((_) {}, onError: (_) {}));
    await tester.pump(const Duration(seconds: 1));
    expect(asks, 1, reason: 'the second waits for the first');

    // The dialog is up, which pauses the app; the rider declines at 8 s.
    ctrl.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 10));
    expect(asks, 1, reason: 'the second does not ask behind the dialog');
    expect(ctrl.locationPromptDeclined.value, isTrue);
  });

  // No GPS indoors: the plugin may not answer for minutes.
  testWidgets('an ask that gets no answer does not hold up the next one',
      (tester) async {
    answerAfter = const Duration(minutes: 5);
    final ctrl = DispatchJobsController();

    for (var tick = 0; tick < 2; tick++) {
      final done = ctrl.refreshRiderPosition(force: true, silent: true);
      await tester.pump(const Duration(seconds: 10));
      await done;
    }

    expect(asks, 2);
    await tester.pump(const Duration(minutes: 6));
  });

  // Indoors the first fix after "Turn on" can take longer than the limit.
  // The rider said yes, so the tracker goes back to work.
  testWidgets('a fix that comes after the time limit ends the decline',
      (tester) async {
    final ctrl = DispatchJobsController();
    await tester.runAsync(
      () => ctrl.refreshRiderPosition(force: true, silent: true),
    );
    expect(ctrl.locationPromptDeclined.value, isTrue);

    // The rider taps recenter and accepts; the fix takes 8 s.
    accepted = true;
    answerAfter = const Duration(seconds: 8);
    final asked = ctrl.refreshRiderPosition(force: true);
    await tester.pump(const Duration(seconds: 10));
    await asked;

    expect(ctrl.locationPromptDeclined.value, isFalse);
  });

  // Location itself is on, so the "Location is off" banner does not show;
  // without this one the rider sees no dot, "—" for every distance, and no
  // reason.
  testWidgets('after a decline the map says why there is no position',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    addTearDown(Get.reset);
    Get.put(ThemeController());
    Get.put(DispatchNoticeController());
    Get.put<DispatchJobsController>(_Jobs());

    await tester.pumpWidget(const GetMaterialApp(home: DispatchJobsPage()));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.textContaining('Location accuracy is off'), findsOneWidget);
    expect(find.text('Enable'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });
}
