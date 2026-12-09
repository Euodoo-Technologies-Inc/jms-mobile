// A job with no route order gets one stop number, the same on the Job list,
// the map pin, its card and its panel, and never another stop's. Numbering
// it by its position repeated a route order once finished stops were hidden.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/theme/theme_controller.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:fms/page/dispatch/presentation/dispatch_jobs_overview_page.dart';
import 'package:fms/page/dispatch/presentation/dispatch_jobs_page.dart';
import 'package:fms/page/dispatch/service/dispatch_notice_service.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Jobs controller with no polling, GPS or network.
class _Jobs extends DispatchJobsController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  late DispatchJobsController jobs;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Get.put(ThemeController());
    Get.put(DispatchNoticeController());
    jobs = Get.put<DispatchJobsController>(_Jobs());
    jobs.lastFetchedAt.value = DateTime.now();
    // Stop 1 was finished offline, so the server has not renumbered yet.
    jobs.jobs.assignAll([
      DispatchJob(id: 1, jobName: 'First', status: 2, routeOrder: 1),
      DispatchJob(
          id: 2, jobName: 'Second', routeOrder: 2, lat: 13.40, lng: 121.20),
      DispatchJob(id: 3, jobName: 'Unordered', lat: 13.41, lng: 121.21),
    ]);
  });
  tearDown(Get.reset);

  Future<void> pumpMap(WidgetTester tester) async {
    await tester.pumpWidget(const GetMaterialApp(home: DispatchJobsPage()));
    await tester.pump();
  }

  Future<void> unmountMap(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('the Job list numbers it after the last ordered stop',
      (tester) async {
    await tester.pumpWidget(
        const GetMaterialApp(home: DispatchJobsOverviewPage()));

    expect(find.text('STOP 2'), findsOneWidget);
    expect(find.text('STOP 3'), findsOneWidget);
  });

  testWidgets('its map pin and card carry that number, not stop 2\'s',
      (tester) async {
    await pumpMap(tester);

    // One pin and one card each.
    expect(find.text('2'), findsNWidgets(2));
    expect(find.text('3'), findsNWidgets(2));
    await unmountMap(tester);
  });

  testWidgets('its panel carries that number too', (tester) async {
    await pumpMap(tester);
    jobs.selectedJobId.value = 3;
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('panel-layer')),
        matching: find.text('3'),
      ),
      findsOneWidget,
    );
    await unmountMap(tester);
  });
}
