// #62: the job list, history and job detail open on the data the app already
// holds, with no spinner, while the refresh runs behind them.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/dispatch/dispatch_constants.dart';
import 'package:fms/core/theme/theme_controller.dart';
import 'package:fms/data/dispatch/datasource/dispatch_jobs_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_job_history_page.dart';
import 'package:fms/page/dispatch/presentation/dispatch_jobs_overview_page.dart';
import 'package:fms/page/dispatch/service/dispatch_notice_service.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A history fetch that is still in flight for the whole test.
class _SlowDatasource extends DispatchJobsDatasource {
  @override
  Future<List<DispatchJob>> jobsHistory({int limit = 50}) =>
      Completer<List<DispatchJob>>().future;
}

/// A history fetch that fails, as with no signal.
class _FailingDatasource extends DispatchJobsDatasource {
  @override
  Future<List<DispatchJob>> jobsHistory({int limit = 50}) async =>
      throw const SocketException('no signal');
}

class _FakeJobsController extends DispatchJobsController {
  _FakeJobsController([DispatchJobsDatasource? datasource])
      : super(datasource: datasource ?? _SlowDatasource());

  @override
  // ignore: must_call_super
  void onInit() {}
}

final _done = DispatchJob(
  id: 7,
  jobName: 'Meter change',
  status: 2,
  address: 'Brgy. Lalud',
  finishWhen: '2026-10-29 15:00:00',
);

void main() {
  late _FakeJobsController jobs;

  setUp(() {
    SharedPreferences.setMockInitialValues(
        {DispatchConstants.prefToken: 'test-token'});
    Get.put(ThemeController());
    Get.put(DispatchNoticeController());
    jobs = Get.put<DispatchJobsController>(_FakeJobsController())
        as _FakeJobsController;
  });

  tearDown(Get.reset);

  testWidgets('job list leaves out finished jobs (#85)', (tester) async {
    jobs.jobs.assignAll([
      DispatchJob(id: 1, jobName: 'Meter check', routeOrder: 1),
      DispatchJob(id: 2, jobName: 'Reconnection', routeOrder: 2),
      _done,
    ]);
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobsOverviewPage()));

    expect(find.text('Meter check'), findsOneWidget);
    expect(find.text('Reconnection'), findsOneWidget);
    expect(find.text('Meter change'), findsNothing);
    expect(find.text('STOP 3'), findsNothing);
  });

  testWidgets('a day with every job finished does not read as an empty day',
      (tester) async {
    jobs.jobs.assignAll([_done]);
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobsOverviewPage()));

    expect(find.text('No jobs for today.'), findsNothing);
    expect(find.text('All jobs finished. See Job history.'), findsOneWidget);
  });

  testWidgets('a job with no route order never repeats another stop number',
      (tester) async {
    // Stop 1 was finished offline, so the server has not renumbered yet.
    jobs.jobs.assignAll([
      DispatchJob(id: 1, jobName: 'First', status: 2, routeOrder: 1),
      DispatchJob(id: 2, jobName: 'Second', routeOrder: 2),
      DispatchJob(id: 3, jobName: 'Third', routeOrder: 3),
      DispatchJob(id: 4, jobName: 'Unordered'),
    ]);
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobsOverviewPage()));

    expect(find.text('STOP 2'), findsOneWidget);
    expect(find.text('STOP 3'), findsOneWidget);
    expect(find.text('STOP 4'), findsOneWidget);
  });

  testWidgets('job list shows loaded jobs on the first frame, no spinner',
      (tester) async {
    jobs.jobs.assignAll([
      DispatchJob(id: 1, jobName: 'Meter check', status: 0, lat: 13.4, lng: 121.2),
    ]);
    jobs.isLoading.value = true; // a refresh is in flight
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobsOverviewPage()));

    expect(find.text('Meter check'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('history shows the last list on the first frame, no spinner',
      (tester) async {
    jobs.history = [_done];
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobHistoryPage()));

    expect(find.text('Meter change'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  // Held data hides the error view, so a failed refresh has to say so itself.
  testWidgets('history says so when the refresh behind a held list fails',
      (tester) async {
    Get.delete<DispatchJobsController>(force: true);
    Get.put<DispatchJobsController>(_FakeJobsController(_FailingDatasource()))
        .history = [_done];
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobHistoryPage()));
    await tester.pump();

    expect(find.text('Meter change'), findsOneWidget);
    final notice = Get.find<DispatchNoticeController>();
    expect(notice.current.value?.message,
        "Couldn't refresh the history. Showing the last loaded list.");
    notice.dismiss();
  });

  // The fetch behind the page fails here: the test binding answers every
  // request with a 400. (The mock client this test used to wrap the page in
  // was never the one the page used, so that failure went unseen.)
  testWidgets(
      'job detail shows the list\'s copy at once, and says so when the full '
      'record does not load', (tester) async {
    await tester.pumpWidget(GetMaterialApp(
        home: DispatchJobHistoryDetailPage(jobId: 7, initial: _done)));

    expect(find.text('Meter change'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pumpAndSettle();
    final notice = Get.find<DispatchNoticeController>();
    expect(notice.current.value?.message,
        "Couldn't load the full record. Photos and some details may be missing.");
    notice.dismiss();
  });
}
