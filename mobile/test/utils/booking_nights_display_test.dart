import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/booking_nights_display.dart';

void main() {
  group('BookingNightsDisplay.forList', () {
    test('legacy checked-out stay stops at actual checkout', () {
      final nights = BookingNightsDisplay.forList(
        status: 'completed',
        storedExpectedNights: 0,
        checkin: DateTime(2024, 3, 1, 15),
        actualCheckout: DateTime(2024, 3, 4, 10),
        now: DateTime(2024, 3, 10, 15),
      );

      expect(nights.expectedNights, 3);
      expect(nights.actualNights, 3);
    });

    test('inactive legacy stay without checkout keeps its stored nights', () {
      final nights = BookingNightsDisplay.forList(
        status: 'completed',
        storedExpectedNights: 5,
        checkin: DateTime(2024, 3, 1, 15),
        now: DateTime(2024, 3, 10, 15),
      );

      expect(nights.expectedNights, 5);
      expect(nights.actualNights, 5);
    });

    test('future actual checkout is capped at now for active stay', () {
      final nights = BookingNightsDisplay.forList(
        status: 'checked_in',
        storedExpectedNights: 0,
        checkin: DateTime(2024, 3, 1, 15),
        actualCheckout: DateTime(2024, 3, 10, 15),
        now: DateTime(2024, 3, 4, 15),
      );

      expect(nights.expectedNights, 10);
      expect(nights.actualNights, 4);
    });

    test('open active stay advances dynamically to the supplied moment', () {
      final nights = BookingNightsDisplay.forList(
        status: 'checked_in',
        storedExpectedNights: 0,
        checkin: DateTime(2024, 3, 1, 15),
        now: DateTime(2024, 3, 4, 15),
      );

      expect(nights.expectedNights, 4);
      expect(nights.actualNights, 4);
    });
  });
}
