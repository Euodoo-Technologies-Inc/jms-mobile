// A driver whose reschedule request was refused has to be told, also when
// the dispatcher gave no reason: the "Reschedule rejected" pill is gone from
// the header, so the notice card is the only sign.
import 'package:flutter_test/flutter_test.dart';
import 'package:fms/page/jobs/presentation/job_details_page.dart';

void main() {
  test('rejected with a reason shows that reason', () {
    expect(rescheduleRejectedMessage(status: 3, reason: 'No crew that day'),
        'No crew that day');
  });

  test('rejected with no reason still shows a notice', () {
    expect(rescheduleRejectedMessage(status: 3, reason: null),
        'Your request to reschedule was not approved.');
    expect(rescheduleRejectedMessage(status: 3, reason: '  '),
        'Your request to reschedule was not approved.');
  });

  test('anything else shows none', () {
    expect(rescheduleRejectedMessage(status: 1, reason: 'x'), isNull);
    expect(rescheduleRejectedMessage(status: null, reason: null), isNull);
  });
}
