// حارس NaN/Infinity معمّم على مسارات المال: محوّل سلك وارد
// ونماذج مالية — غير المنتهي يأخذ الافتراضي، والصحيح كما هو.
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/models/financial_models.dart';
import 'package:marina_hotel_mobile/services/adapters/id_resolver.dart';
import 'package:marina_hotel_mobile/services/adapters/resolve_result.dart';
import 'package:marina_hotel_mobile/services/adapters/rooms_adapter.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

void main() {
  test('RoomsAdapter: سعر NaN/Infinity نصاً أو رقماً لا ينهار', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final adapter = RoomsAdapter(IdResolver(db));
    for (final bad in <Object>['NaN', 'Infinity', '1e999', double.nan]) {
      final companion = adapter.fromJson(
        <String, dynamic>{
          'localUuid': 'room-bad-price',
          'roomNumber': '101',
          'price': bad,
          'serverId': 'Infinity',
        },
        src: Source.appwrite,
        refs: ResolveResult.empty,
      );
      // الافتراضي (غياب القيمة) لا مبلغ مخترع ولا انهيار.
      expect(companion.price.present, isFalse, reason: '$bad');
      expect(companion.serverId.present, isFalse, reason: '$bad');
    }
    final good = adapter.fromJson(
      <String, dynamic>{
        'localUuid': 'room-good-price',
        'roomNumber': '101',
        'price': 42900,
        'serverId': 77,
      },
      src: Source.appwrite,
      refs: ResolveResult.empty,
    );
    expect(good.price.value, 42900);
    expect(good.serverId.value, 77);
  });

  test('FinancialSummary.fromJson: غير المنتهي صفر والصحيح كما هو', () {
    final summary = FinancialSummary.fromJson(<String, dynamic>{
      'subtotal': double.nan,
      'totalDue': double.infinity,
      'totalPaid': 20000,
      'remainingBalance': 22900.9,
      'totalNights': 3,
      'isFullyPaid': false,
    });
    expect(summary.subtotal, 0);
    expect(summary.totalDue, 0);
    expect(summary.totalPaid, 20000);
    expect(summary.remainingBalance, 22900);
  });
}
