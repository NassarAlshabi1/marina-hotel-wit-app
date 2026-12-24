import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

/// ✅ REPLACE لا يحذف أبناء الحجز: تطبيق تحديث حجز وارد (سحب دلتا لا
/// يعيد إرسال الليالي/المدفوعات غير المتغيرة) يجب أن يكون تحديثاً في
/// المكان بهوية local_uuid — لا حذفاً ثم إعادة إدراج قد يُسقط
/// booking_nights/payments المرتبطة بـ FK أو يغيّر id المحلي الذي
/// تشير إليه، ولا يمس صف outbox المعلّق. تعارض unique آخر (رقم غرفة
/// بهوية مختلفة) يجب أن يظهر خطأً صريحاً بدل حذف الصف القائم صمتاً.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late AdapterRegistry adapters;

  const roomUuid = 'room-replace-1';
  const bookingUuid = 'booking-replace-1';

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    adapters = AdapterRegistry(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<({int bookingId, List<int> nightIds, int paymentId, int outboxId})>
  seedBookingWithChildren() async {
    await db
        .into(db.rooms)
        .insert(
          const RoomsCompanion(
            localUuid: d.Value(roomUuid),
            roomNumber: d.Value('101'),
            type: d.Value('single'),
            price: d.Value(100.0),
            status: d.Value('occupied'),
            createdAt: d.Value(0),
            updatedAt: d.Value(0),
            lastModified: d.Value(0),
          ),
        );
    final bookingId = await db
        .into(db.bookings)
        .insert(
          const BookingsCompanion(
            localUuid: d.Value(bookingUuid),
            roomNumber: d.Value('101'),
            guestName: d.Value('ضيف أصلي'),
            guestPhone: d.Value('123'),
            guestNationality: d.Value('YEM'),
            checkinDate: d.Value('2025-06-10'),
            status: d.Value('checked_in'),
            createdAt: d.Value(0),
            updatedAt: d.Value(0),
            lastModified: d.Value(0),
          ),
        );
    final nightIds = <int>[];
    for (var i = 0; i < 2; i++) {
      nightIds.add(
        await db
            .into(db.bookingNights)
            .insert(
              BookingNightsCompanion(
                localUuid: d.Value('night-replace-$i'),
                bookingLocalId: d.Value(bookingId),
                bookingUuidCache: const d.Value(bookingUuid),
                hotelDayKey: d.Value('2025-06-${10 + i}'),
                nightStart: d.Value('2025-06-${10 + i}T14:01:00'),
                nightEnd: d.Value('2025-06-${11 + i}T14:01:00'),
                nightlyRate: const d.Value(100.0),
                createdAt: const d.Value(0),
                updatedAt: const d.Value(0),
                lastModified: const d.Value(0),
              ),
            ),
      );
    }
    final paymentId = await db
        .into(db.payments)
        .insert(
          PaymentsCompanion(
            localUuid: const d.Value('payment-replace-1'),
            bookingLocalId: d.Value(bookingId),
            bookingUuidCache: const d.Value(bookingUuid),
            amount: const d.Value(150.0),
            paymentDate: const d.Value('2025-06-10'),
            paymentMethod: const d.Value('cash'),
            revenueType: const d.Value('room'),
            createdAt: const d.Value(0),
            updatedAt: const d.Value(0),
            lastModified: const d.Value(0),
          ),
        );
    final outboxId = await db
        .into(db.outbox)
        .insert(
          const OutboxCompanion(
            entity: d.Value('bookings'),
            op: d.Value('update'),
            localUuid: d.Value(bookingUuid),
            payload: d.Value('{"localUuid":"booking-replace-1"}'),
            clientTs: d.Value(100),
          ),
        );
    return (
      bookingId: bookingId,
      nightIds: nightIds,
      paymentId: paymentId,
      outboxId: outboxId,
    );
  }

  Map<String, dynamic> remoteBookingUpdate(String guestName) => {
    // id بعيد مختلف عمداً: الهوية local_uuid فقط، وid المحلي يُحفظ.
    'id': 999,
    'localUuid': bookingUuid,
    'roomNumber': '101',
    'guestName': guestName,
    'guestPhone': '456',
    'guestNationality': 'YEM',
    'checkinDate': '2025-06-10',
    'status': 'checked_in',
    'createdAt': 0,
    'updatedAt': 200,
    'lastModified': 200,
  };

  Future<void> expectChildrenPreserved(
    ({int bookingId, List<int> nightIds, int paymentId, int outboxId}) seed,
  ) async {
    final booking = await db.select(db.bookings).getSingle();
    expect(booking.id, seed.bookingId);
    expect(booking.localUuid, bookingUuid);

    final nights = await db.select(db.bookingNights).get();
    expect(nights.map((n) => n.id).toSet(), seed.nightIds.toSet());
    expect(
      nights.every((n) => n.bookingLocalId == seed.bookingId),
      isTrue,
    );

    final payments = await db.select(db.payments).get();
    expect(payments, hasLength(1));
    expect(payments.single.id, seed.paymentId);
    expect(payments.single.bookingLocalId, seed.bookingId);
    expect(payments.single.amount, 150.0);

    final outbox = await db.select(db.outbox).get();
    expect(outbox, hasLength(1));
    expect(outbox.single.id, seed.outboxId);
    expect(outbox.single.localUuid, bookingUuid);
    expect(outbox.single.payload, '{"localUuid":"booking-replace-1"}');
  }

  test(
    'batchUpsertFromJson لتحديث حجز يحفظ الليالي والمدفوعات وoutbox وid المحلي',
    () async {
      final seed = await seedBookingWithChildren();

      final result = await adapters.bookings.batchUpsertFromJson(
        [remoteBookingUpdate('ضيف محدّث')],
        src: Source.appwrite,
      );

      expect(result.inserted, 1);
      expect(result.skipped, 0);
      final booking = await db.select(db.bookings).getSingle();
      expect(booking.guestName, 'ضيف محدّث');
      await expectChildrenPreserved(seed);
    },
  );

  test(
    'upsertFromJson لتحديث حجز يحفظ الليالي والمدفوعات وoutbox وid المحلي',
    () async {
      final seed = await seedBookingWithChildren();

      final id = await adapters.bookings.upsertFromJson(
        remoteBookingUpdate('ضيف محدّث فردياً'),
        src: Source.appwrite,
      );

      expect(id, seed.bookingId);
      final booking = await db.select(db.bookings).getSingle();
      expect(booking.guestName, 'ضيف محدّث فردياً');
      await expectChildrenPreserved(seed);
    },
  );

  test(
    'تعارض unique(room_number) بهوية مختلفة يرمي خطأً ولا يحذف الغرفة أو حجزها',
    () async {
      final seed = await seedBookingWithChildren();

      await expectLater(
        adapters.rooms.upsertFromJson(
          {
            'id': 888,
            'localUuid': 'room-replace-other',
            'roomNumber': '101',
            'type': 'double',
            'price': 200,
            'status': 'available',
            'createdAt': 0,
            'updatedAt': 200,
            'lastModified': 200,
          },
          src: Source.appwrite,
        ),
        throwsA(anything),
      );

      final rooms = await db.select(db.rooms).get();
      expect(rooms, hasLength(1));
      expect(rooms.single.localUuid, roomUuid);
      expect(rooms.single.type, 'single');
      await expectChildrenPreserved(seed);
    },
  );

  test(
    'ليلة واردة بهوية مختلفة لنفس الحجز/اليوم لا تحذف الليلة القائمة ولا تغيّر id',
    () async {
      final seed = await seedBookingWithChildren();

      final result = await adapters.nights.batchUpsertFromJson(
        [
          {
            'id': 777,
            'localUuid': 'night-replace-alias',
            'bookingUuidCache': bookingUuid,
            'hotelDayKey': '2025-06-10',
            'nightStart': '2025-06-10T14:01:00',
            'nightEnd': '2025-06-11T14:01:00',
            'nightlyRate': 120,
            'createdAt': 0,
            'updatedAt': 200,
            'lastModified': 200,
          },
        ],
        src: Source.appwrite,
      );

      expect(result.skipped, 0);
      final nights = await db.select(db.bookingNights).get();
      expect(nights, hasLength(2));
      expect(nights.map((n) => n.id).toSet(), seed.nightIds.toSet());
      final updated = nights.singleWhere((n) => n.hotelDayKey == '2025-06-10');
      expect(updated.localUuid, 'night-replace-0');
      expect(updated.nightlyRate, 120.0);
    },
  );
}
