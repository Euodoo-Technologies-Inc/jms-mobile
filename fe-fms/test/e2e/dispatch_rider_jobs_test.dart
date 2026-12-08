// End-to-end, WITH WRITES: the 4W app starts and finishes jobs against a
// running laravel-jms as an EXISTING rider, online and through the offline
// queue. Unlike the board-driven dispatch e2e tests it needs no dispatcher
// login and activates nobody; it only touches the two jobs named by id.
//
//   E2E_4W_PHONE=… E2E_4W_PASSWORD=… \
//   E2E_4W_ONLINE_JOB=<id> E2E_4W_OFFLINE_JOB=<id> flutter test \
//     test/e2e/dispatch_rider_jobs_test.dart \
//     --dart-define=DISPATCH_BASE_URL=http://localhost:8081/api/dispatch
//
// Both jobs must be assigned to that rider and not started. Each run
// finishes both, so it is for a local/dev database only. One login per run;
// no FCM token is sent.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/dispatch/dispatch_api_client.dart';
import 'package:fms/core/dispatch/dispatch_constants.dart';
import 'package:fms/core/dispatch/dispatch_idempotency.dart';
import 'package:fms/core/dispatch/dispatch_uuid.dart';
import 'package:fms/core/services/connectivity_service.dart';
import 'package:fms/data/dispatch/datasource/dispatch_auth_datasource.dart';
import 'package:fms/data/dispatch/datasource/dispatch_jobs_datasource.dart';
import 'package:fms/data/dispatch/datasource/dispatch_position_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_auth_controller.dart';
import 'package:fms/page/dispatch/service/dispatch_sync_service.dart';
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _env = Platform.environment;
final _phone = _env['E2E_4W_PHONE'] ?? '';
final _password = _env['E2E_4W_PASSWORD'] ?? '';
final _onlineJob = int.tryParse(_env['E2E_4W_ONLINE_JOB'] ?? '');
final _offlineJob = int.tryParse(_env['E2E_4W_OFFLINE_JOB'] ?? '');

// A 1x1 GIF: passes the server's `image` rule without an image library.
final _photoBytes = base64Decode(
    'R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==');

void main() {
  // The sync service needs a binding (lifecycle listener, path_provider), but
  // the binding stubs every HttpClient to answer 400; this test wants the
  // real server.
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  final skip = _phone.isEmpty ||
          _password.isEmpty ||
          _onlineJob == null ||
          _offlineJob == null
      ? 'set E2E_4W_PHONE / E2E_4W_PASSWORD / E2E_4W_ONLINE_JOB / '
          'E2E_4W_OFFLINE_JOB to run'
      : null;

  final auth = DispatchAuthDatasource();
  final jobs = DispatchJobsDatasource();
  // No signal: every request dies the way a dropped connection does.
  final noSignal = DispatchJobsDatasource(
    client: DispatchApiClient(
      httpClient: MockClient((_) => throw const SocketException('no signal')),
    ),
  );

  late List<File> photos;
  late DispatchSyncService sync;
  late ConnectivityService connectivity;

  group('4W app ↔ /api/dispatch, existing rider, start and finish', skip: skip,
      () {
    final online = _onlineJob ?? 0;
    final offline = _offlineJob ?? 0;

    setUpAll(() async {
      SharedPreferences.setMockInitialValues({});
      final docs = await Directory.systemTemp.createTemp('e2e_docs');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => docs.path,
      );
      photos = [
        for (var i = 0; i < DispatchConstants.minPhotos; i++)
          await File('${docs.path}/p$i.gif').writeAsBytes(_photoBytes),
      ];

      final res = await auth.login(
        phone: _phone,
        password: _password,
        deviceName: 'e2e jobs ${DateTime.now().millisecondsSinceEpoch}',
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(DispatchConstants.prefToken, res.token);

      connectivity = Get.put(ConnectivityService()); // starts offline
      Get.put<DispatchAuthController>(_SignedIn());
      sync = await Get.putAsync(() => DispatchSyncService().init());
    });

    tearDownAll(() async {
      await auth.logout();
      Get.reset();
    });

    test("today's list has both jobs, assigned and not started", () async {
      final mine =
          (await jobs.jobsTodayJson()).map(DispatchJob.fromJson).toList();
      for (final id in [online, offline]) {
        final job = mine.firstWhere((j) => j.id == id,
            orElse: () => fail('job $id is not on the rider\'s list'));
        expect(job.status, isNull, reason: 'job $id: assigned = not started');
        expect(job.actualArrival, isNull, reason: 'job $id');
        expect(job.lat, isNotNull, reason: 'job $id');
        expect(job.lng, isNotNull, reason: 'job $id');
        // ignore: avoid_print
        print('job $id: name="${job.jobName}" customer="${job.customer}" '
            'type="${job.serviceType}" date=${job.jobDate} '
            'scheduled=${job.scheduledArrival} address="${job.address}"');
      }
    });

    // ---- online ----------------------------------------------------------

    late String startKey;
    late String? startedAtOnServer;

    test('online start: the job reads as on the way', () async {
      startKey = generateUuidV4();
      final started = await jobs.startJob(online, idempotencyKey: startKey);
      expect(started.status, DispatchConstants.statusOnTheWay);
      expect(started.actualArrival, isNotNull);
      startedAtOnServer = started.actualArrival;
    });

    test('the same start sent again with its key changes nothing', () async {
      final again = await jobs.startJob(online, idempotencyKey: startKey);
      expect(again.status, DispatchConstants.statusOnTheWay);
      expect(again.actualArrival, startedAtOnServer);
    });

    test('a GPS position is accepted', () async {
      await DispatchPositionDatasource()
          .postPosition(lat: 13.4117, lng: 121.1803);
    });

    late DispatchJob finished;

    test('online finish with photos, meter number and notes', () async {
      finished = await jobs.finishJob(
        online,
        idempotencyKey: generateUuidV4(),
        notes: 'e2e online: meter checked',
        meterNumber: 'E2E-ON-1',
        photos: photos,
      );
      expect(finished.status, DispatchConstants.statusFinished);
      expect(finished.finishWhen, isNotNull);
      expect(finished.notes, 'e2e online: meter checked');
      expect(finished.meterNumber, 'E2E-ON-1');
      expect(finished.photos, hasLength(photos.length));
    });

    test('the finish photos load through their signed links', () async {
      for (final p in finished.photos!) {
        final res = await http.get(Uri.parse(p.url!));
        expect(res.statusCode, 200, reason: p.url);
        expect(res.headers['content-type'], startsWith('image/'));
        expect(res.bodyBytes, isNotEmpty);
      }
    });

    test('the finished job leaves today and shows in history', () async {
      final today =
          (await jobs.jobsTodayJson()).map(DispatchJob.fromJson).toList();
      expect(today.map((j) => j.id), isNot(contains(online)));
      final history = await jobs.jobsHistory();
      expect(history.map((j) => j.id), contains(online));
    });

    test('starting a finished job is a conflict the app recognises', () async {
      await expectLater(
        jobs.startJob(online, idempotencyKey: generateUuidV4()),
        throwsA(isA<DispatchApiException>()
            .having((e) => e.isConflict, 'isConflict', true)),
      );
    });

    // ---- offline queue ---------------------------------------------------

    late DateTime crewStartedAt;
    late DateTime crewFinishedAt;
    late DateTime syncedAt;
    late String? keysWhileOffline;

    test('offline start and finish are queued, not sent', () async {
      // What DispatchJobsController does: key first, try, queue on failure.
      crewStartedAt = DateTime.now();
      await expectLater(
        noSignal.startJob(offline,
            idempotencyKey: await _key('start', offline),
            startedAt: crewStartedAt),
        throwsA(isA<DispatchApiException>()
            .having((e) => e.isNetwork, 'isNetwork', true)),
      );
      await sync.enqueueStart(offline, startedAt: crewStartedAt);

      // Time passes offline, so a sync-time stamp can't pass for the crew's.
      await Future<void>.delayed(const Duration(seconds: 3));

      crewFinishedAt = DateTime.now();
      await expectLater(
        noSignal.finishJob(
          offline,
          idempotencyKey: await _key('finish', offline),
          notes: 'e2e offline: meter replaced',
          meterNumber: 'E2E-OFF-1',
          photos: photos,
          finishedAt: crewFinishedAt,
        ),
        throwsA(isA<DispatchApiException>()
            .having((e) => e.isNetwork, 'isNetwork', true)),
      );
      await sync.enqueueFinish(
        offline,
        notes: 'e2e offline: meter replaced',
        meterNumber: 'E2E-OFF-1',
        photos: photos,
        finishedAt: crewFinishedAt,
      );
      keysWhileOffline = (await SharedPreferences.getInstance())
          .getString(DispatchConstants.prefIdempotencyKeys);
      await Future<void>.delayed(const Duration(seconds: 3));

      expect(sync.pendingCount.value, 2);
      final onServer = await jobs.jobDetail(offline);
      expect(onServer.status, isNull);
      expect(onServer.actualArrival, isNull);
    });

    late DispatchJob synced;

    test('signal returns: the queue drains and the job is finished', () async {
      syncedAt = DateTime.now();
      connectivity.isConnected.value = true;
      await _drained(sync);

      synced = await jobs.jobDetail(offline);
      expect(synced.status, DispatchConstants.statusFinished);
      expect(synced.notes, 'e2e offline: meter replaced');
      expect(synced.meterNumber, 'E2E-OFF-1');
      expect(synced.photos, hasLength(photos.length));
    });

    test("the server keeps the crew's own times, not the sync time", () async {
      // ignore: avoid_print
      print('crew started $crewStartedAt, finished $crewFinishedAt, synced '
          '$syncedAt; server says started=${synced.actualArrival} '
          'finished=${synced.finishWhen}');
      final started = DateTime.parse(synced.actualArrival!).toLocal();
      final done = DateTime.parse(synced.finishWhen!).toLocal();
      expect(started.difference(crewStartedAt).inSeconds.abs(), lessThan(2));
      expect(done.difference(crewFinishedAt).inSeconds.abs(), lessThan(2));
      expect(done.isBefore(started), isFalse);
    });

    test('replaying the finish does not record a second one', () async {
      // The app died after the server took the finish but before the entry
      // left the queue: the same finish, with the same key, is sent again.
      connectivity.isConnected.value = false;
      await sync.enqueueFinish(
        offline,
        notes: 'e2e offline: meter replaced',
        meterNumber: 'E2E-OFF-1',
        photos: photos,
        finishedAt: crewFinishedAt,
      );
      await (await SharedPreferences.getInstance())
          .setString(DispatchConstants.prefIdempotencyKeys, keysWhileOffline!);
      connectivity.isConnected.value = true;
      await _drained(sync);

      final after = await jobs.jobDetail(offline);
      expect(after.finishWhen, synced.finishWhen);
      expect(after.photos, hasLength(photos.length));
    });
  });
}

/// Signed in, without the session side effects (jobs controller, GPS, FCM)
/// the real controller starts.
class _SignedIn extends DispatchAuthController {
  @override
  Future<void> checkSession() async => isAuthenticated.value = true;
}

Future<String> _key(String action, int jobId) =>
    DispatchIdempotencyStore.getOrCreate(action: action, jobId: jobId);

Future<void> _drained(DispatchSyncService sync) async {
  for (var i = 0; i < 120 && sync.pendingCount.value > 0; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  expect(sync.pendingCount.value, 0, reason: 'queue did not drain');
}
