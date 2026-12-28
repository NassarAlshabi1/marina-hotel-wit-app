import 'dart:convert';

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/services/price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/repositories/payments_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// مطابقة التزامَي Kotlin فوق 7a886f6fc9d0 في Dart:
/// 85cbd466 (نقل دفعة بالUUID، فك إبطال ممنوع، غرفة بلا UUID،
/// تدقيق بهوية التعديل، رابط تسوية السعر، ربط Worker المُطبَّع)
/// و1aa92215 (استعلامات مستهدفة بمطابقة UUID مُطبَّعة).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late AppDatabase db;
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'cloudflare_sync_local_override': true,
      'cf_device_id': 'parity-20261228b-device',
    });
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  Future<int> room(String number, String uuid, {double price = 10000}) {
    return db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: uuid,
            roomNumber: number,
            type: 'standard',
            price: price,
            status: 'محجوزة',
            createdAt: 1000,
            updatedAt: 1000,
            lastModified: 1000,
          ),
        );
  }

  Future<int> booking(
    String roomNumber,
    String uuid, {
    int? serverBookingId,
    String? actualCheckout,
    String status = 'نشط',
  }) {
    return db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: uuid,
            serverBookingId: d.Value(serverBookingId),
            roomNumber: roomNumber,
            guestName: 'نزيل',
            guestPhone: '777',
            guestNationality: 'يمني',
            checkinDate: '2026-12-20',
            checkoutDate: const d.Value('2026-12-30'),
            actualCheckout: d.Value(actualCheckout),
            status: status,
            createdAt: 1000,
            updatedAt: 1000,
            lastModified: 1000,
          ),
        );
  }

  Future<int> payment({
    required String uuid,
    int? bookingLocalId,
    String? bookingUuidCache,
    String? roomNumber,
    double amount = 10000,
    bool isVoided = false,
    String? referenceNumber,
    String hotelDayKey = '2026-12-28',
  }) {
    return db
        .into(db.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: uuid,
            bookingLocalId: d.Value(bookingLocalId),
            bookingUuidCache: d.Value(bookingUuidCache),
            roomNumber: d.Value(roomNumber),
            amount: amount,
            paymentDate: '2026-12-28T15:00:00',
            paymentMethod: 'cash',
            revenueType: 'room',
            referenceNumber: d.Value(referenceNumber),
            hotelDayKey: d.Value(hotelDayKey),
            isVoided: d.Value(isVoided),
            createdAt: 1000,
            updatedAt: 1000,
            lastModified: 1000,
          ),
        );
  }

  group('PaymentsRepository.update (85cbd466)', () {
    const bookingAUuid = 'aaaaaaaa-1111-4111-8111-111111111111';
    const bookingBUuid = 'bbbbbbbb-2222-4222-8222-222222222222';

    Future<({int a, int b, int pay})> seed() async {
      await room('101', 'room-101-uuid');
      await room('102', 'room-102-uuid');
      final a = await booking('101', bookingAUuid, serverBookingId: 501);
      final b = await booking('102', bookingBUuid, serverBookingId: 502);
      final pay = await payment(
        uuid: 'pay-move-1',
        bookingLocalId: a,
        bookingUuidCache: bookingAUuid,
        roomNumber: '101',
      );
      return (a: a, b: b, pay: pay);
    }

    test('نقل بالUUID المضغوط وحده يحدّث كل الرفقاء', () async {
      final s = await seed();
      final updated = await PaymentsRepository(db).update(
        s.pay,
        bookingUuidCache: bookingBUuid.replaceAll('-', '').toUpperCase(),
        amount: 12000,
      );
      expect(updated, 1);
      final row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(s.pay))).getSingle();
      expect(row.bookingLocalId, s.b);
      expect(row.bookingUuidCache, bookingBUuid);
      expect(row.roomNumber, '102');
      expect(row.serverBookingId, 502);
      expect(row.amount, 12000);
    });

    test('غياب وسائط الحجز لا يفك الربط القائم', () async {
      final s = await seed();
      expect(
        await PaymentsRepository(db).update(s.pay, amount: 9000),
        1,
      );
      final row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(s.pay))).getSingle();
      expect(row.bookingLocalId, s.a);
      expect(row.bookingUuidCache, bookingAUuid);
      expect(row.roomNumber, '101');
    });

    test('نقل لحجز غائب يرفض ولا يغيّر شيئاً', () async {
      final s = await seed();
      await expectLater(
        PaymentsRepository(db).update(
          s.pay,
          bookingUuidCache: 'cccccccc-3333-4333-8333-333333333333',
        ),
        throwsStateError,
      );
      final row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(s.pay))).getSingle();
      expect(row.bookingLocalId, s.a);
      expect(row.bookingUuidCache, bookingAUuid);
    });

    test('فك إبطال دفعة ملغاة مرفوض', () async {
      await room('101', 'room-101-uuid');
      final a = await booking('101', bookingAUuid);
      final pay = await payment(
        uuid: 'pay-voided-1',
        bookingLocalId: a,
        bookingUuidCache: bookingAUuid,
        isVoided: true,
      );
      await expectLater(
        PaymentsRepository(db).update(pay, isVoided: false),
        throwsStateError,
      );
      final row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(pay))).getSingle();
      expect(row.isVoided, isTrue);
    });

    test('رد مغادرة بصيغة UUID مختلفة لا يُحتسب وحجزه نشط', () async {
      await room('101', 'room-101-uuid');
      final a = await booking('101', bookingAUuid);
      await payment(
        uuid: 'pay-normal-1',
        bookingLocalId: a,
        bookingUuidCache: bookingAUuid,
        amount: 15000,
      );
      await payment(
        uuid: 'pay-refund-1',
        bookingUuidCache: bookingAUuid.replaceAll('-', '').toUpperCase(),
        amount: -15000,
        referenceNumber: 'CHECKOUT_REFUND',
      );
      final total = await PaymentsRepository(
        db,
      ).getTotalByHotelDayKey('2026-12-28');
      expect(total, 15000);
    });
  });

  group('PriceAdjustmentService (85cbd466 + 1aa92215)', () {
    test('غرفة بلا UUID تُرفض بلا أي كتابة', () async {
      await room('201', '');
      final result = await PriceAdjustmentService(db).applyRoomPriceChange(
        roomNumber: '201',
        oldPrice: 10000,
        newPrice: 12000,
        appliedBy: 'مدير',
      );
      expect(result.success, isFalse);
      expect(result.error, contains('بلا معرّف UUID'));
      expect(await db.select(db.priceAdjustments).get(), isEmpty);
    });

    test('مغادرة فارغة إقامة مفتوحة والتدقيق بهوية التعديل', () async {
      await room('202', 'room-202-uuid');
      final b = await booking(
        '202',
        'dddddddd-4444-4444-8444-444444444444',
        actualCheckout: '  ',
      );
      await db
          .into(db.bookingNights)
          .insert(
            BookingNightsCompanion.insert(
              localUuid: 'night-202-1',
              bookingLocalId: b,
              hotelDayKey: '2026-12-28',
              nightStart: '2026-12-28T14:01:00',
              nightEnd: '2026-12-29T14:00:59',
              nightlyRate: const d.Value(10000),
              baseRate: const d.Value(10000),
              finalRate: const d.Value(10000),
              createdAt: 1000,
              updatedAt: 1000,
              lastModified: 1000,
            ),
          );
      final result = await PriceAdjustmentService(db).applyRoomPriceChange(
        roomNumber: '202',
        oldPrice: 10000,
        newPrice: 12000,
        appliedBy: 'مدير',
        effectiveFrom: DateTime(2026, 12, 28),
      );
      expect(result.success, isTrue, reason: '${result.error}');
      expect(result.bookingsAffected, greaterThan(0));
      final audits = await db.select(db.auditLogs).get();
      expect(audits, isNotEmpty);
      expect(
        audits.every((a) => a.entityUuid == result.adjustmentUuid),
        isTrue,
      );
      final outbox = await db.select(db.outbox).get();
      final auditPayloads = outbox
          .where((o) => o.entity == 'audit_logs')
          .map((o) => o.payload)
          .join();
      expect(auditPayloads, contains(result.adjustmentUuid as String));
    });
  });

  group('booking_price_adjustments pull (85cbd466)', () {
    const bookingUuid = 'eeeeeeee-5555-4555-8555-555555555555';

    CloudflareSyncManager manager() {
      final m = CloudflareSyncManager();
      m.reset();
      m.configureForTesting(
        database: db,
        httpClient: _NoNetworkClient(),
        deviceId: 'parity-20261228b-device',
      );
      return m;
    }

    Map<String, dynamic> wireRow(
      String localUuid,
      Map<String, dynamic> data,
    ) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      return <String, dynamic>{
        ...data,
        'id': 910,
        'local_uuid': localUuid,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
        'version': 1,
        'origin': 'cloud',
        'device_id': 'other-device',
        'vector_clock': jsonEncode({'other-device': 1}),
        'last_modified': now,
        'created_at_epoch': 0,
        'last_modified_epoch': 0,
      };
    }

    Future<void> seedBooking(CloudflareSyncManager m) async {
      await m.applyPulledRecords([
        (
          entity: 'rooms',
          record: wireRow('room-701-uuid', {
            'room_number': '701',
            'type': 'standard',
            'price': 15000.0,
            'status': 'محجوزة',
          }),
        ),
        (
          entity: 'bookings',
          record: wireRow(bookingUuid, {
            'room_number': '701',
            'guest_name': 'نزيل',
            'guest_phone': '777',
            'guest_nationality': 'يمني',
            'checkin_date': '2026-12-20',
            'checkout_date': '2026-12-30',
            'status': 'نشط',
          }),
        ),
      ]);
    }

    test('رجل واحدة مضغوطة تُحل وتُقنَّن الرجلان', () async {
      final m = manager();
      await seedBooking(m);
      final report = await m.applyPulledRecords([
        (
          entity: 'booking_price_adjustments',
          record: wireRow('adj-parity-1', {
            'booking_local_uuid': bookingUuid.replaceAll('-', '').toUpperCase(),
            'booking_local_id': 55,
            'amount': 2000.0,
            'effective_hotel_day': '2026-12-28',
            'is_active': 1,
            'reason': 'زيادة',
          }),
        ),
      ]);
      expect(report.unresolvable, isEmpty, reason: '${report.errors}');
      expect(report.errors, isEmpty);
      final row = await db
          .customSelect(
            'SELECT booking_local_id, booking_local_uuid, booking_uuid '
            'FROM booking_price_adjustments WHERE local_uuid = ?',
            variables: [d.Variable.withString('adj-parity-1')],
          )
          .getSingle();
      expect(row.data['booking_local_uuid'], bookingUuid);
      expect(row.data['booking_uuid'], bookingUuid);
      expect(row.data['booking_local_id'], isNot(55));
      expect(row.data['booking_local_id'], isNotNull);
    });

    test('رجل واردة بلا حجز محلي تأجيل لا كتابة يتيمة', () async {
      final m = manager();
      await seedBooking(m);
      final report = await m.applyPulledRecords([
        (
          entity: 'booking_price_adjustments',
          record: wireRow('adj-parity-2', {
            'booking_local_uuid': 'ffffffff-6666-4666-8666-666666666666',
            'booking_local_id': 99,
            'amount': 2000.0,
            'effective_hotel_day': '2026-12-28',
            'is_active': 1,
            'reason': 'زيادة',
          }),
        ),
      ]);
      expect(report.unresolvable, isNotEmpty);
      final rows = await db
          .customSelect(
            'SELECT * FROM booking_price_adjustments '
            'WHERE local_uuid = ?',
            variables: [d.Variable.withString('adj-parity-2')],
          )
          .get();
      expect(rows, isEmpty);
    });
  });

  group('getVoidForPayment (1aa92215)', () {
    Future<void> voidRow(
      String uuid,
      String originalUuid, {
      String? paymentUuid,
      int? deletedAt,
    }) {
      return db
          .into(db.paymentVoids)
          .insert(
            PaymentVoidsCompanion.insert(
              localUuid: uuid,
              originalPaymentUuid: originalUuid,
              originalPaymentId: 1,
              bookingUuid: 'booking-uuid',
              voidedAmount: 10000,
              voidReason: 'خطأ',
              voidedBy: 'مدير',
              voidedAt: 1000,
              voidedAtIso: '2026-12-28T15:00:00',
              hotelDayKey: '2026-12-28',
              paymentUuid: d.Value(paymentUuid),
              deletedAt: d.Value(deletedAt),
              createdAt: 1000,
              updatedAt: 1000,
              lastModified: 1000,
            ),
          );
    }

    test('مطابقة مُطبَّعة على الرجلين، الأحدث، بلا محذوفة', () async {
      const payUuid = '99999999-7777-4777-8777-777777777777';
      await voidRow('void-old', payUuid);
      await voidRow(
        'void-new',
        'other-payment-uuid',
        paymentUuid: payUuid.replaceAll('-', '').toUpperCase(),
      );
      await voidRow(
        'void-deleted',
        payUuid.replaceAll('-', ''),
        deletedAt: 2000,
      );
      final found = await PaymentVoidService(db).getVoidForPayment(payUuid);
      expect(found?.localUuid, 'void-new');
    });
  });
}

class _NoNetworkClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    fail('السحب العكسي لا يجوز أن يلمس الشبكة: ${request.url}');
  }
}
