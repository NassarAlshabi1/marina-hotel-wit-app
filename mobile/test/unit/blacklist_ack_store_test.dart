import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/blacklist_ack_store.dart';
import 'package:marina_hotel_mobile/services/blacklist_name_matcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// إقرار موثّق ومنع تكرار بعقد Kotlin الموحّد: نفس الحجز والسجل
/// والاسم المطبّع ومستوى لا يرتفع ولا دليل هوية/هاتف جديد لا يُعاد
/// التنبيه، وأي تغيّر يعيده. الربط بالUUID حصرًا. التخزين محلي
/// SharedPreferences (Kotlin: audit_logs المزامَن — فرق تخزين فقط).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late BlacklistAckStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = BlacklistAckStore();
  });

  BlacklistAcknowledgement ack({
    String bookingUuid = 'booking-uuid-1',
    String blacklistUuid = 'blacklist-uuid-1',
    BlacklistMatchLevel level = BlacklistMatchLevel.review,
    String name = 'محمد أحمد علي العريقي',
    bool identityMatch = false,
    bool phoneMatch = false,
  }) => BlacklistAcknowledgement(
    bookingUuid: bookingUuid,
    blacklistUuid: blacklistUuid,
    level: level,
    userName: 'موظف الاستقبال',
    acknowledgedAtIso: '2026-12-18T20:00:00.000Z',
    nameFingerprint: BlacklistNameMatcher.nameFingerprint(name),
    summary: 'مستوى التنبيه: تنبيه للمراجعة',
    identityMatch: identityMatch,
    phoneMatch: phoneMatch,
  );

  test('إقرار محفوظ يمنع تكرار نفس التنبيه', () async {
    await store.recordAck(ack());
    final acked = await store.isAcknowledged(
      bookingUuid: 'booking-uuid-1',
      blacklistUuid: 'blacklist-uuid-1',
      level: BlacklistMatchLevel.review,
      nameFingerprint: BlacklistNameMatcher.nameFingerprint(
        'محمد احمد علي العريقي',
      ),
    );
    expect(acked, isTrue);
  });

  test('تغيّر الاسم يعيد التنبيه', () async {
    await store.recordAck(ack());
    final acked = await store.isAcknowledged(
      bookingUuid: 'booking-uuid-1',
      blacklistUuid: 'blacklist-uuid-1',
      level: BlacklistMatchLevel.review,
      nameFingerprint: BlacklistNameMatcher.nameFingerprint(
        'محمد أحمد صالح القحطاني',
      ),
    );
    expect(acked, isFalse);
  });

  test('ارتفاع المستوى يعيد التنبيه', () async {
    await store.recordAck(ack());
    final acked = await store.isAcknowledged(
      bookingUuid: 'booking-uuid-1',
      blacklistUuid: 'blacklist-uuid-1',
      level: BlacklistMatchLevel.high,
      nameFingerprint: BlacklistNameMatcher.nameFingerprint(
        'محمد أحمد علي العريقي',
      ),
    );
    expect(acked, isFalse);
  });

  test('مستوى لا يرتفع عن المُقرّ به يُكتم', () async {
    await store.recordAck(ack(level: BlacklistMatchLevel.high));
    final acked = await store.isAcknowledged(
      bookingUuid: 'booking-uuid-1',
      blacklistUuid: 'blacklist-uuid-1',
      level: BlacklistMatchLevel.review,
      nameFingerprint: BlacklistNameMatcher.nameFingerprint(
        'محمد أحمد علي العريقي',
      ),
    );
    expect(acked, isTrue);
  });

  test('دليل هوية أو هاتف جديد يعيد التنبيه ولو بقي الاسم', () async {
    await store.recordAck(ack());
    final fp = BlacklistNameMatcher.nameFingerprint('محمد أحمد علي العريقي');
    expect(
      await store.isAcknowledged(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
        nameFingerprint: fp,
        identityMatch: true,
      ),
      isFalse,
    );
    expect(
      await store.isAcknowledged(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
        nameFingerprint: fp,
        phoneMatch: true,
      ),
      isFalse,
    );
    // دليل كان حاضرًا وقت الإقرار لا يعيده.
    await store.recordAck(ack(phoneMatch: true));
    expect(
      await store.isAcknowledged(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
        nameFingerprint: fp,
        phoneMatch: true,
      ),
      isTrue,
    );
  });

  test('سجل جديد أو حجز آخر يعيد التنبيه', () async {
    await store.recordAck(ack());
    final fp = BlacklistNameMatcher.nameFingerprint('محمد أحمد علي العريقي');
    expect(
      await store.isAcknowledged(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-2',
        level: BlacklistMatchLevel.review,
        nameFingerprint: fp,
      ),
      isFalse,
    );
    expect(
      await store.isAcknowledged(
        bookingUuid: 'booking-uuid-2',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
        nameFingerprint: fp,
      ),
      isFalse,
    );
  });

  test('الإقرار يحفظ المستخدم والوقت والمستوى والملخص', () async {
    await store.recordAck(ack(level: BlacklistMatchLevel.high));
    final acks = await store.loadAcks();
    expect(acks, hasLength(1));
    expect(acks.single.userName, 'موظف الاستقبال');
    expect(acks.single.acknowledgedAtIso, '2026-12-18T20:00:00.000Z');
    expect(acks.single.level, BlacklistMatchLevel.high);
    expect(acks.single.summary, contains('تنبيه للمراجعة'));
  });

  test('منع تكرار الإشعار لنفس الحجز والسجل والمستوى', () async {
    expect(
      await store.wasNotified(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
      ),
      isFalse,
    );
    await store.markNotified(
      bookingUuid: 'booking-uuid-1',
      blacklistUuid: 'blacklist-uuid-1',
      level: BlacklistMatchLevel.review,
    );
    expect(
      await store.wasNotified(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.review,
      ),
      isTrue,
    );
    // مستوى لا يرتفع يُكتم أيضًا.
    expect(
      await store.wasNotified(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.weak,
      ),
      isTrue,
    );
    // مستوى أعلى أو سجل جديد = إشعار جديد.
    expect(
      await store.wasNotified(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-1',
        level: BlacklistMatchLevel.veryHigh,
      ),
      isFalse,
    );
    expect(
      await store.wasNotified(
        bookingUuid: 'booking-uuid-1',
        blacklistUuid: 'blacklist-uuid-2',
        level: BlacklistMatchLevel.review,
      ),
      isFalse,
    );
  });
}
