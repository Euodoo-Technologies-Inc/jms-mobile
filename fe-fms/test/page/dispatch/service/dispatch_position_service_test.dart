// GPS pings belong to a signed-in session with a job on the way. Sign-out
// flips the session flag before the jobs controller is deleted, so the
// service must look at the flag itself, not only at the jobs it can still see.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_auth_controller.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/service/dispatch_position_service.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SignedIn extends DispatchAuthController {
  @override
  Future<void> checkSession() async => isAuthenticated.value = true;
}

/// Jobs controller with no polling, GPS or network.
class _Jobs extends DispatchJobsController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  late int gpsReads;
  late bool declined;
  late Duration answerAfter;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    gpsReads = 0;
    declined = false;
    answerAfter = Duration.zero;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async {
        switch (call.method) {
          case 'isLocationServiceEnabled':
            return true;
          case 'checkPermission':
            return 3; // while in use
          case 'getCurrentPosition':
            gpsReads++;
            await Future<void>.delayed(answerAfter);
            if (declined) {
              throw PlatformException(code: 'LOCATION_SERVICES_DISABLED');
            }
            return {
              'latitude': 13.4,
              'longitude': 121.2,
              'timestamp': DateTime.now().millisecondsSinceEpoch,
            };
        }
        return null;
      },
    );
  });
  tearDown(Get.reset);

  testWidgets('pings stop at sign-out, while the old job list still exists',
      (tester) async {
    final auth = Get.put<DispatchAuthController>(_SignedIn());
    final jobs = Get.put<DispatchJobsController>(_Jobs());
    jobs.jobs.assignAll([
      DispatchJob(id: 7, jobName: 'A', status: 1, lat: 13.45, lng: 121.2),
    ]);
    final service = await DispatchPositionService(
      pollInterval: const Duration(milliseconds: 100),
    ).init();
    addTearDown(service.onClose);
    await tester.pump(const Duration(milliseconds: 250));
    expect(gpsReads, greaterThan(0), reason: 'pings run while signed in');

    // What sign-out does first: the flag, with the jobs controller still up.
    auth.isAuthenticated.value = false;
    await tester.pump();
    gpsReads = 0;
    await tester.pump(const Duration(milliseconds: 500));

    expect(gpsReads, 0);
  });

  testWidgets('a declined location dialog is not re-opened by every ping',
      (tester) async {
    declined = true;
    Get.put<DispatchAuthController>(_SignedIn());
    final jobs = Get.put<DispatchJobsController>(_Jobs());
    jobs.jobs.assignAll([
      DispatchJob(id: 7, jobName: 'A', status: 1, lat: 13.45, lng: 121.2),
    ]);
    final service = await DispatchPositionService(
      pollInterval: const Duration(milliseconds: 100),
    ).init();
    addTearDown(service.onClose);

    await tester.pump(const Duration(milliseconds: 550));

    expect(gpsReads, 1);
    expect(jobs.locationPromptDeclined.value, isTrue);
  });

  testWidgets('a decline that comes after the ping\'s time limit still counts',
      (tester) async {
    declined = true;
    answerAfter = const Duration(seconds: 10);
    Get.put<DispatchAuthController>(_SignedIn());
    final jobs = Get.put<DispatchJobsController>(_Jobs());
    jobs.jobs.assignAll([
      DispatchJob(id: 7, jobName: 'A', status: 1, lat: 13.45, lng: 121.2),
    ]);
    final service = await DispatchPositionService(
      pollInterval: const Duration(seconds: 20),
    ).init();
    addTearDown(service.onClose);

    // The first ping asks; the rider declines at 10 s; two more pings follow.
    await tester.pump(const Duration(seconds: 11));
    await tester.pump(const Duration(seconds: 45));

    expect(gpsReads, 1);
    expect(jobs.locationPromptDeclined.value, isTrue);
  });

  // The service starts after the first frame. By then the map's own ask can
  // already have Android's location dialog up, which pauses the app; a ping
  // then opened a second dialog on top, and one more every interval, since
  // the first dialog's answer only arrives once the app is back.
  testWidgets('a service that starts while the app is paused does not ping',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    Get.put<DispatchAuthController>(_SignedIn());
    final jobs = Get.put<DispatchJobsController>(_Jobs());
    jobs.jobs.assignAll([
      DispatchJob(id: 7, jobName: 'A', status: 1, lat: 13.45, lng: 121.2),
    ]);
    final service = await DispatchPositionService(
      pollInterval: const Duration(milliseconds: 100),
    ).init();
    addTearDown(service.onClose);

    await tester.pump(const Duration(milliseconds: 350));
    expect(gpsReads, 0);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 50));
    expect(gpsReads, greaterThan(0), reason: 'pings start once it is back');
  });
}
