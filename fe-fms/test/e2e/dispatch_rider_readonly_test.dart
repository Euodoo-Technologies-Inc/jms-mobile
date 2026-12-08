// End-to-end, read-only: the 4W app against a running laravel-jms with an
// EXISTING rider login. Unlike the other dispatch e2e tests it grants no
// access, activates nobody, and starts or finishes nothing, so it is safe on
// a shared dev database. Skips unless a rider login is given:
//
//   E2E_4W_PHONE=… E2E_4W_PASSWORD=… flutter test \
//     test/e2e/dispatch_rider_readonly_test.dart \
//     --dart-define=DISPATCH_BASE_URL=http://localhost:8081/api/dispatch
//
// One login per run (the endpoint allows 5 a minute). No FCM token is sent,
// so the handset this "logs in" receives no pushes. The only records it
// leaves are the device row and the token for that login; the token is
// revoked at the end.
import 'dart:io';

import 'package:fms/core/dispatch/dispatch_api_client.dart';
import 'package:fms/core/dispatch/dispatch_constants.dart';
import 'package:fms/core/models/geo.dart';
import 'package:fms/data/dispatch/datasource/dispatch_auth_datasource.dart';
import 'package:fms/data/dispatch/datasource/dispatch_jobs_datasource.dart';
import 'package:fms/data/dispatch/datasource/dispatch_osrm_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _env = Platform.environment;
final _phone = _env['E2E_4W_PHONE'] ?? '';
final _password = _env['E2E_4W_PASSWORD'] ?? '';

void main() {
  final skip = _phone.isEmpty || _password.isEmpty
      ? 'set E2E_4W_PHONE / E2E_4W_PASSWORD to run'
      : null;

  final auth = DispatchAuthDatasource();
  final jobs = DispatchJobsDatasource();
  late int userId;
  late List<DispatchJob> today;

  group('4W app ↔ /api/dispatch, existing rider, read-only', skip: skip, () {
    setUpAll(() => SharedPreferences.setMockInitialValues({}));

    test('login returns a token and the rider', () async {
      final res = await auth.login(
        phone: _phone,
        password: _password,
        deviceName: 'e2e read-only ${DateTime.now().millisecondsSinceEpoch}',
      );
      expect(res.token, isNotEmpty);
      expect(res.rider.fullname, isNotEmpty);
      userId = res.rider.userId;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(DispatchConstants.prefToken, res.token);
    });

    test('/me is the same rider', () async {
      final me = await auth.me();
      expect(me.rider.userId, userId);
      // ignore: avoid_print
      print('rider: vehicle=${me.rider.vehicleName} '
          'source=${me.rider.externalSource} company=${me.company?.name}');
    });

    test("today's jobs parse into the app's model", () async {
      final raw = await jobs.jobsTodayJson();
      today = raw.map(DispatchJob.fromJson).toList();
      for (final j in today) {
        expect(j.id, greaterThan(0));
        expect(j.jobName, isNotEmpty, reason: 'job ${j.id}');
      }
      // ignore: avoid_print
      print('today: ${today.length} job(s) '
          '${today.map((j) => '#${j.id} status=${j.status}').join(', ')}');
    });

    test('history parses', () async {
      final history = await jobs.jobsHistory();
      for (final j in history) {
        expect(j.isFinished, isTrue, reason: 'job ${j.id} in history');
      }
      // ignore: avoid_print
      print('history: ${history.length} job(s)');
    });

    test('a job detail is the job it was asked for', () async {
      if (today.isEmpty) {
        markTestSkipped('this rider has no job today');
        return;
      }
      final detail = await jobs.jobDetail(today.first.id);
      expect(detail.id, today.first.id);
    });

    test('the route proxy answers with a line', () async {
      // Calapan city proper to the pier: a few km of real road.
      final route = await DispatchOsrmDatasource().route(const [
        GeoPoint(13.4117, 121.1803),
        GeoPoint(13.4290, 121.1960),
      ]);
      expect(route, isNotNull);
      expect(route!.points.length, greaterThan(1));
      expect(route.distanceMeters, greaterThan(0));
    });

    test('logout revokes the token', () async {
      await auth.logout();
      await expectLater(
        auth.me(),
        throwsA(isA<DispatchApiException>()
            .having((e) => e.isUnauthorized, 'isUnauthorized', isTrue)),
      );
    });
  });
}
