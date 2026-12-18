import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/blacklist_ack_store.dart';
import 'package:marina_hotel_mobile/services/blacklist_alert_service.dart';
import 'package:marina_hotel_mobile/services/blacklist_name_matcher.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/repositories/blacklist_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// خدمة تنبيه Blacklist بالمحرك الموحّد حرفيًا مع Kotlin: تصنيف
/// بالعدد الفعّال، هوية/هاتف مستقلان، جزء واحد لا يُنبّه، ومنع
/// تكرار الإشعار لنفس الحجز والسجل ما لم يرتفع المستوى، بالUUID.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late BlacklistRepository repo;
  late BlacklistAlertService alerts;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = BlacklistRepository(db);
    alerts = BlacklistAlertService(repo, ackStore: BlacklistAckStore());
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> seedWanted() async {
    await repo.addEntry(
      name: 'محمد أحمد صالح القحطاني',
      nationalId: '123456789',
      phone: '777123456',
      reason: 'مطلوب أمني',
    );
  }

  test('يعيد المطابقة عند تسجيل اسم مطابق (ويطلق التنبيه)', () async {
    await seedWanted();

    // قناة إشعارات النظام غير متاحة في الاختبار — يجب أن يعيد
    // المطابقة رغم ذلك (فشل الإشعار لا يلغي النتيجة).
    final match = await alerts.notifyIfBlacklisted(
      guestName: 'محمد أحمد علي العريقي',
      bookingUuid: 'booking-uuid-1',
      roomNumber: '101',
    );

    expect(match, isNotNull);
    expect(match!.name, 'محمد أحمد صالح القحطاني');
  });

  test('يعيد null للاسم غير المسجل دون إطلاق تنبيه', () async {
    await seedWanted();

    final match = await alerts.notifyIfBlacklisted(
      guestName: 'خالد عبدالله سالم',
    );

    expect(match, isNull);
  });

  test('جزء واحد متطابق مؤشر ضعيف لا يُنبّه', () async {
    await seedWanted();

    final match = await alerts.notifyIfBlacklisted(
      guestName: 'محمد خالد علي العريقي',
    );

    expect(match, isNull);
  });

  test('هوية مطابقة وحدها تنبّه بمستوى مرتفع جدًا', () async {
    await seedWanted();

    final matches = await repo.findBlacklistMatches(
      'خالد سالم علي العريقي',
      nationalId: '١٢٣٤٥٦٧٨٩',
    );

    expect(matches, hasLength(1));
    expect(matches.single.result.level, BlacklistMatchLevel.veryHigh);
    expect(matches.single.result.identityMatch, isTrue);
  });

  test('هاتف مطابق وحده ينبّه بمستوى مرتفع', () async {
    await seedWanted();

    final matches = await repo.findBlacklistMatches(
      'خالد سالم علي العريقي',
      phone: '+967 777 123 456',
    );

    expect(matches, hasLength(1));
    expect(matches.single.result.level, BlacklistMatchLevel.high);
    expect(matches.single.result.phoneMatch, isTrue);
  });

  test('كل التطابقات مرتبة بالمستوى والمعطّل مستبعد', () async {
    await seedWanted();
    await repo.addEntry(name: 'محمد أحمد علي العريقي');
    final inactiveId = await repo.addEntry(
      name: 'محمد أحمد صالح القحطاني',
      active: false,
    );
    expect(inactiveId, greaterThan(0));

    final matches = await repo.findBlacklistMatches('محمد أحمد علي العريقي');

    // السجل الثاني رباعي كامل (مرتفع جدًا) قبل الأول (مراجعة)،
    // والمعطّل لا يظهر أصلًا.
    expect(matches, hasLength(2));
    expect(matches.first.result.level, BlacklistMatchLevel.veryHigh);
    expect(matches.last.result.level, BlacklistMatchLevel.review);
  });

  test('منع تكرار الإشعار لنفس الحجز والسجل والمستوى', () async {
    await seedWanted();
    final matches = await repo.findBlacklistMatches('محمد أحمد علي العريقي');
    expect(matches, hasLength(1));

    final first = await alerts.notifyMatches(
      matches: matches,
      bookingUuid: 'booking-uuid-1',
      roomNumber: '101',
    );
    expect(first, hasLength(1));

    final second = await alerts.notifyMatches(
      matches: matches,
      bookingUuid: 'booking-uuid-1',
      roomNumber: '101',
    );
    expect(second, isEmpty);

    // حجز آخر بنفس الاسم يُشعَر من جديد.
    final otherBooking = await alerts.notifyMatches(
      matches: matches,
      bookingUuid: 'booking-uuid-2',
      roomNumber: '102',
    );
    expect(otherBooking, hasLength(1));
  });

  test('مؤشر الحجوزات المُعلَّمة بالUUID دون بيانات حساسة', () async {
    await seedWanted();
    final entries = await repo.listAll();

    final flagged = repo.flaggedBookingUuids(entries, [
      (
        uuid: 'booking-uuid-1',
        name: 'محمد أحمد علي العريقي',
        nationalId: null,
        phone: null,
      ),
      (
        uuid: 'booking-uuid-2',
        name: 'خالد سالم علي العريقي',
        nationalId: null,
        phone: null,
      ),
    ]);

    expect(flagged, {'booking-uuid-1'});
  });

  test('لا يكسر مسار الحجز أبداً (لا يرمي استثناء)', () async {
    // قاعدة فارغة تمامًا — يجب أن يعيد null بهدوء.
    final match = await alerts.notifyIfBlacklisted(guestName: 'أي اسم');

    expect(match, isNull);
  });
}
