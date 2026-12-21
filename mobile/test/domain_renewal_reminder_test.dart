import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/widgets/domain_renewal_reminder.dart';

void main() {
  test('reminder starts 120 days before 2027-09-28', () {
    expect(DomainRenewalReminder.visible(DateTime(2027, 5, 30)), isFalse);
    expect(DomainRenewalReminder.visible(DateTime(2027, 5, 31)), isTrue);
    expect(DomainRenewalReminder.daysLeft(DateTime(2027, 9, 28)), 0);
  });
}
