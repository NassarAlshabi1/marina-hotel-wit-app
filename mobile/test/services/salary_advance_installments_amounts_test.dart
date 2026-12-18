import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/salary_advance_installments_service.dart';

void main() {
  group('SalaryAdvanceInstallmentsService.installmentAmounts', () {
    test('10000 على 3 أقساط: قسمة صحيحة والباقي للأخير', () {
      final amounts = SalaryAdvanceInstallmentsService.installmentAmounts(
        10000,
        3,
      );
      expect(amounts, [3333, 3333, 3334]);
      expect(amounts.fold<int>(0, (sum, a) => sum + a), 10000);
    });

    test('قسمة تامة بلا باقٍ', () {
      expect(
        SalaryAdvanceInstallmentsService.installmentAmounts(300, 2),
        [150, 150],
      );
    });

    test('إجمالي بكسور يُقتطع قبل القسمة (لا كسور عشرية)', () {
      final amounts = SalaryAdvanceInstallmentsService.installmentAmounts(
        10000.99,
        3,
      );
      expect(amounts, [3333, 3333, 3334]);
    });

    test('قسط واحد يأخذ الإجمالي كاملاً', () {
      expect(
        SalaryAdvanceInstallmentsService.installmentAmounts(5000, 1),
        [5000],
      );
    });

    test('عدد أقساط غير صالح يُرجع قائمة فارغة', () {
      expect(
        SalaryAdvanceInstallmentsService.installmentAmounts(10000, 0),
        isEmpty,
      );
    });
  });
}
