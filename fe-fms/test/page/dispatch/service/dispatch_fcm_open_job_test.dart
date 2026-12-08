// A tapped job push opens that job on the map, but not over a Finish form:
// popping back to the map would skip the form's "Discard this finish?" prompt
// and drop the crew's photos, meter number and notes.
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/dispatch/dispatch_api_client.dart';
import 'package:fms/core/dispatch/dispatch_constants.dart';
import 'package:fms/core/models/geo.dart';
import 'package:fms/core/theme/theme_controller.dart';
import 'package:fms/data/dispatch/datasource/dispatch_jobs_datasource.dart';
import 'package:fms/data/dispatch/datasource/dispatch_osrm_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_auth_controller.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_finish_job_page.dart';
import 'package:fms/page/dispatch/service/dispatch_fcm_service.dart';
import 'package:fms/page/dispatch/service/dispatch_notice_service.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoRoute extends DispatchOsrmDatasource {
  @override
  Future<DispatchRoute?> route(List<GeoPoint> waypoints) async => null;
}

/// Jobs controller with no polling and no server.
class _Controller extends DispatchJobsController {
  _Controller()
      : super(
          osrm: _NoRoute(),
          datasource: DispatchJobsDatasource(
            client: DispatchApiClient(
              httpClient: MockClient((_) async => http.Response('{}', 404)),
            ),
          ),
        );

  @override
  // ignore: must_call_super
  void onInit() {}
}

/// Mid cold start: the saved session is being checked.
class _Restoring extends DispatchAuthController {
  @override
  Future<void> checkSession() async => isLoading.value = true;
}

class _SignedOut extends DispatchAuthController {
  @override
  Future<void> checkSession() async {}
}

void main() {
  late DispatchJobsController jobs;
  late DispatchNoticeController notices;

  setUp(() {
    SharedPreferences.setMockInitialValues({DispatchConstants.prefToken: 't'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async => {'latitude': 13.4, 'longitude': 121.2},
    );
    Get.put(ThemeController());
    notices = Get.put(DispatchNoticeController());
    jobs = Get.put<DispatchJobsController>(_Controller());
    jobs.jobs.assignAll([
      DispatchJob(id: 7, jobName: 'A', status: 1, lat: 13.45, lng: 121.2),
      DispatchJob(id: 9, jobName: 'B', status: 0, lat: 13.40, lng: 121.25),
    ]);
  });
  tearDown(Get.reset);

  Future<void> pumpMap(WidgetTester tester) => tester.pumpWidget(
        const GetMaterialApp(home: Scaffold(body: Text('the map'))),
      );

  testWidgets('a tapped job push leaves a half-filled Finish form alone',
      (tester) async {
    await pumpMap(tester);
    Get.to(() => const DispatchFinishJobPage(jobId: 7));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'MTR-004');

    DispatchFcmService().openJob(jobs, 9);
    await tester.pumpAndSettle();

    expect(find.text('MTR-004'), findsOneWidget);
    expect(jobs.selectedJobId.value, isNull);
    expect(notices.current.value?.message, contains('Finish'));
    notices.dismiss();
  });

  // A tap that arrives during a cold start waits for the session to come
  // back. One that arrives while nobody is signed in is not for whoever
  // signs in next.
  group('a job push tapped before the session is up', () {
    const tap = RemoteMessage(data: {'job_id': '9'});

    testWidgets('opens the job once the session is restored', (tester) async {
      final auth = Get.put<DispatchAuthController>(_Restoring());
      await pumpMap(tester);

      DispatchFcmService().onMessage(tap, opened: true);
      auth.isAuthenticated.value = true;
      auth.isLoading.value = false;
      await tester.pumpAndSettle();

      expect(jobs.selectedJobId.value, 9);
    });

    testWidgets('is dropped when nobody is signed in, not replayed at the '
        'next sign-in', (tester) async {
      final auth = Get.put<DispatchAuthController>(_SignedOut());
      await pumpMap(tester);

      DispatchFcmService().onMessage(tap, opened: true);
      // Hours later someone signs in on this phone.
      auth.isLoading.value = true;
      auth.isAuthenticated.value = true;
      auth.isLoading.value = false;
      await tester.pumpAndSettle();

      expect(jobs.selectedJobId.value, isNull);
    });
  });

  testWidgets('with no Finish form open the tap goes back to the map and '
      'selects the job', (tester) async {
    await pumpMap(tester);
    Get.to(() => const Scaffold(body: Text('profile')));
    await tester.pumpAndSettle();

    DispatchFcmService().openJob(jobs, 9);
    await tester.pumpAndSettle();

    expect(find.text('the map'), findsOneWidget);
    expect(jobs.selectedJobId.value, 9);
  });
}
