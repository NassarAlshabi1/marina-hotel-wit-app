import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/bounded_async_map.dart';

void main() {
  group('mapWithConcurrencyLimit', () {
    test('bounds in-flight actions and retains input order', () async {
      var active = 0;
      var peak = 0;

      final results = await mapWithConcurrencyLimit<int, int>(
        [1, 2, 3, 4, 5],
        maxConcurrent: 2,
        action: (value) async {
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(Duration.zero);
          active--;
          return value * 10;
        },
      );

      expect(peak, 2);
      expect(active, 0);
      expect(results, [10, 20, 30, 40, 50]);
    });

    test('rejects a zero concurrency limit', () async {
      await expectLater(
        mapWithConcurrencyLimit<int, int>(
          const [],
          maxConcurrent: 0,
          action: (value) async => value,
        ),
        throwsArgumentError,
      );
    });
  });
}
