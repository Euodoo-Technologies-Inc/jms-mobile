// A driver may hold one job in progress. A job that is only rescheduled to a
// later date sits in the same "ongoing" list and must not block starting
// another one: the server only refuses when a job has status 1.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/data/models/response/get_job_ongoing_response_model.dart';
import 'package:fms/page/jobs/controller/jobs_controller.dart';

JobsController _with(List<int> statuses) => JobsController()
  ..ongoingJobsResponse.value = GetJobOngoingResponseModel(
    success: true,
    data: [for (final s in statuses) Data(status: s)],
  );

void main() {
  test('a job with status 1 is in progress', () {
    expect(_with([1]).hasJobInProgress, isTrue);
  });

  test('a rescheduled job (status 3) alone is not', () {
    expect(_with([3]).hasJobInProgress, isFalse);
  });

  test('nothing ongoing is not', () {
    expect(_with([]).hasJobInProgress, isFalse);
    expect(JobsController().hasJobInProgress, isFalse);
  });
}
