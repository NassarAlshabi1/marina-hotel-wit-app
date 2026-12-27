// HotelDayTicker — مصدر اليوم الفندقي التفاعلي الوحيد (14:01 عدن).
library marina_hotel_mobile.test.hotel_day_ticker_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/hotel_day_ticker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var nowUtc = DateTime.utc(2026, 12, 25, 11, 0, 59); // 14:00:59 عدن

  setUp(() {
    nowUtc = DateTime.utc(2026, 12, 25, 11, 0, 59);
    HotelDayTicker.instance.resetForTesting(nowProvider: () => nowUtc);
  });

  tearDown(() {
    HotelDayTicker.instance.resetForTesting();
    HotelDayTicker.instance.dispose();
  });

  test('تيار مفاتيح + نبضة فورية لكل مستمع', () async {
    expect(HotelDayTicker.instance.stream, isA<Stream<String>>());
    final first = await HotelDayTicker.instance.dayChanges.first;
    expect(first, '2026-12-24');
    final second = await HotelDayTicker.instance.dayChanges.first;
    expect(second, '2026-12-24');
  });

  test('عبور 14:00:59 ← 14:01:00 عدن يبث اليوم الجديد', () async {
    final events = <String>[];
    final sub = HotelDayTicker.instance.dayChanges.listen(events.add);
    await Future<void>.delayed(Duration.zero);
    nowUtc = DateTime.utc(2026, 12, 25, 11, 1); // 14:01:00 عدن
    expect(HotelDayTicker.instance.checkNow(), '2026-12-25');
    await Future<void>.delayed(Duration.zero);
    expect(events, ['2026-12-24', '2026-12-25']);
    // مستمع ينضم بعد العبور يستلم اليوم الجديد فوراً.
    expect(await HotelDayTicker.instance.dayChanges.first, '2026-12-25');
    await sub.cancel();
  });

  test('manualTick يصدر مفتاح اليوم الحالي', () async {
    final events = <String>[];
    final sub = HotelDayTicker.instance.stream.listen(events.add);
    await Future<void>.delayed(Duration.zero);
    HotelDayTicker.instance.manualTick();
    await Future<void>.delayed(Duration.zero);
    expect(events.last, '2026-12-24');
    await sub.cancel();
  });

  test('خلفية/عودة: checkNow بعد تقدم الساعة يبث العبور', () async {
    final events = <String>[];
    final sub = HotelDayTicker.instance.dayChanges.listen(events.add);
    await Future<void>.delayed(Duration.zero);
    nowUtc = nowUtc.add(const Duration(hours: 3)); // 17:00 عدن
    HotelDayTicker.instance.checkNow(); // resumed
    await Future<void>.delayed(Duration.zero);
    expect(events.last, '2026-12-25');
    await sub.cancel();
  });

  test('منطقة مختلفة: 11:01 UTC هي 14:01 عدن', () {
    nowUtc = DateTime.utc(2026, 12, 25, 11, 1);
    expect(HotelDayTicker.instance.currentDayKey, '2026-12-25');
  });

  test('قفزة ساعة للأمام تنبّه وتعيد فحص اليوم', () {
    nowUtc = nowUtc.add(const Duration(hours: 2));
    expect(HotelDayTicker.instance.checkNow(), '2026-12-25');
    expect(HotelDayTicker.instance.clockSkewWarning.value, isNotNull);
  });

  test('رجوع الساعة: حارس الرتابة يبقي اليوم ويحذّر', () {
    nowUtc = DateTime.utc(2026, 12, 25, 11, 1);
    expect(HotelDayTicker.instance.checkNow(), '2026-12-25');
    nowUtc = DateTime.utc(2026, 12, 25, 8); // 11:00 عدن — يوم سابق
    expect(HotelDayTicker.instance.checkNow(), '2026-12-25');
    expect(
      HotelDayTicker.instance.clockSkewWarning.value,
      contains('رجعت'),
    );
  });

  test('انحراف خادمي ينبّه ويزول عند التطابق', () {
    final deviceEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    HotelDayTicker.instance.noteServerTimeEpoch(deviceEpoch - 600);
    expect(
      HotelDayTicker.instance.clockSkewWarning.value,
      contains('الخادم'),
    );
    HotelDayTicker.instance.noteServerTimeEpoch(deviceEpoch);
    expect(HotelDayTicker.instance.clockSkewWarning.value, isNull);
  });

  test('requirePreviewDay يرفض معاينة قديمة', () {
    expect(
      () => HotelDayTicker.instance.requirePreviewDay('2026-12-23'),
      throwsA(isA<HotelDayChangedException>()),
    );
    HotelDayTicker.instance.requirePreviewDay('2026-12-24');
  });
}
