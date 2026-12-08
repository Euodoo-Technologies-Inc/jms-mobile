// The connectivity service starts after the first frame (#62). A restored 2W
// session can open the Jobs tab before it is up, and offline that is exactly
// when the tab matters: it has to read "no internet", not fail.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/page/jobs/controller/jobs_controller.dart';
import 'package:get/get.dart';

void main() {
  tearDown(Get.reset);

  test('with no connectivity service yet, an offline start reads as offline',
      () async {
    final ctrl = JobsController()..probeConnection = () async => false;

    await ctrl.fetchAllJobs();

    expect(ctrl.errorAllJobs.value, startsWith('No internet connection'));
  });
}
