// One notice for a whole 2W sync run. The banner holds one notice at a
// time, so per-job notices replaced each other: "Job #1 failed after 3
// attempts. Discarded." vanished under the next job's "synced successfully"
// and the driver never learned that job's finish and photos were gone.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/core/services/sync_service.dart';

void main() {
  test('a discarded job is always the headline, and an error', () {
    final s = syncSummary(synced: [2, 3], discarded: [1], retrying: [])!;
    expect(s.isError, isTrue);
    expect(s.message,
        'Job #1 could not be synced after 3 attempts and was discarded. '
        '2 other jobs synced.');
  });

  test('several discarded jobs are all named', () {
    final s = syncSummary(synced: [], discarded: [1, 4], retrying: [])!;
    expect(s.isError, isTrue);
    expect(s.message,
        'Jobs #1, #4 could not be synced after 3 attempts and were discarded.');
  });

  test('a job that will be retried is mentioned, not as an error', () {
    final s = syncSummary(synced: [2], discarded: [], retrying: [5])!;
    expect(s.isError, isFalse);
    expect(s.message, '1 job synced. Job #5 will be retried.');
  });

  test('all synced', () {
    expect(syncSummary(synced: [7], discarded: [], retrying: [])!.message,
        'Job #7 synced successfully.');
    expect(syncSummary(synced: [7, 8, 9], discarded: [], retrying: [])!.message,
        '3 jobs synced successfully.');
  });

  test('nothing happened: no notice', () {
    expect(syncSummary(synced: [], discarded: [], retrying: []), isNull);
  });
}
