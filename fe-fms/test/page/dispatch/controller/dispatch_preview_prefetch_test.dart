// #87: the all-stops preview route is fetched once per stop set, so opening
// the preview reuses the fetch started when the jobs changed.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/models/geo.dart';
import 'package:fms/data/dispatch/datasource/dispatch_osrm_datasource.dart';
import 'package:fms/data/dispatch/models/dispatch_job_model.dart';
import 'package:fms/page/dispatch/controller/dispatch_jobs_controller.dart';
import 'package:get/get.dart';

class _CountingOsrm extends DispatchOsrmDatasource {
  int calls = 0;
  bool fail = false;

  @override
  Future<DispatchRoute?> route(List<GeoPoint> waypoints) async {
    calls++;
    if (fail) throw StateError('router down');
    return DispatchRoute(
        points: waypoints, durationSeconds: 60, distanceMeters: 1000);
  }
}

void main() {
  const a = [GeoPoint(13.1, 121.1), GeoPoint(13.2, 121.2)];
  const b = [GeoPoint(13.1, 121.1), GeoPoint(13.3, 121.3)];

  test('same stops reach the router once; new stops fetch again', () async {
    final osrm = _CountingOsrm();
    final ctrl = DispatchJobsController(osrm: osrm);

    await ctrl.previewRouteFor(a);
    await ctrl.previewRouteFor(a);
    expect(osrm.calls, 1);

    await ctrl.previewRouteFor(b);
    expect(osrm.calls, 2);
  });

  test('a failed fetch is not kept: the next call retries', () async {
    final osrm = _CountingOsrm()..fail = true;
    final ctrl = DispatchJobsController(osrm: osrm);

    await expectLater(ctrl.previewRouteFor(a), throwsStateError);
    osrm.fail = false;
    expect((await ctrl.previewRouteFor(a))?.points, a);
    expect(osrm.calls, 2);
  });

  // The prefetch runs on every jobs change: each 30 s poll and each job tap.
  test('with the router down, unchanged stops are prefetched once', () async {
    final osrm = _CountingOsrm()..fail = true;
    final ctrl = DispatchJobsController(osrm: osrm);
    ctrl.jobs.assignAll([
      DispatchJob(id: 1, jobName: 'A', status: 0, lat: 13.1, lng: 121.1),
      DispatchJob(id: 2, jobName: 'B', status: 0, lat: 13.2, lng: 121.2),
    ]);

    for (var poll = 0; poll < 3; poll++) {
      ctrl.prefetchPreview();
      await pumpEventQueue();
    }
    expect(osrm.calls, 1);

    // Opening the preview is the rider asking: that still retries.
    await expectLater(ctrl.previewRouteFor(a), throwsStateError);
    expect(osrm.calls, 2);

    // And a changed stop set is prefetched again.
    ctrl.jobs.add(
      DispatchJob(id: 3, jobName: 'C', status: 0, lat: 13.3, lng: 121.3),
    );
    ctrl.prefetchPreview();
    await pumpEventQueue();
    expect(osrm.calls, 3);
  });
}
