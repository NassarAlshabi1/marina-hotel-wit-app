import 'dart:async';

import 'package:drift/drift.dart' as d;

import '../utils/status_utils.dart';
import '../utils/time.dart';
import '../services/backup/backup_change_notifier.dart';
import '../services/booking_derived_fields_service.dart';
import '../services/crashlytics_service.dart';
import '../services/daos/bookings_dao.dart';
import '../services/daos/outbox_dao.dart';
import '../services/local_db.dart';
import '../services/telegram/telegram_notification_service.dart';
import '../services/telegram/whatsapp_notification_service.dart';
import 'rooms_repository.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';
part 'bookings_write_actions.dart';

class BookingsRepository with BookingsWriteActions {
  BookingsRepository(this.db) {
    outbox = OutboxDao(db);
    dao = BookingsDao(db, outbox);
    derivedFields = BookingDerivedFieldsService(db);
  }
  final AppDatabase db;
  late final OutboxDao outbox;
  late final BookingsDao dao;
  late final BookingDerivedFieldsService derivedFields;

  Stream<List<Booking>> watch({
    String? roomNumber,
    String? status,
    List<String>? statuses,
  }) =>
      dao.watchList(
        roomNumber: roomNumber,
        status: status,
        statuses: statuses,
      );
  Stream<List<Booking>> watchList({
    String? roomNumber,
    String? status,
    List<String>? statuses,
  }) =>
      dao.watchList(
        roomNumber: roomNumber,
        status: status,
        statuses: statuses,
      );
  Stream<Booking?> watchOne(int id) => dao.watchById(id);

  Future<int> create({
    required String roomNumber,
    required String guestName,
    required String guestPhone,
    required String guestNationality,
    required String checkinDate,
    required String status,
    String guestIdType = 'بطاقة شخصية',
    String guestIdNumber = '',
    String? guestIdIssueDate,
    String? guestIdIssuePlace,
    String? guestEmail,
    String? guestAddress,
    String? checkoutDate,
    String? actualCheckout,
    String? notes,
    int expectedNights = 1,
    int? calculatedNights,
    double discount = 0,
    String discountType = 'per_night',
    String? discountStartDate,
  }) async {
    // ─── منع الحجز المزدوج: غرفة واحدة = حجز نشط واحد فقط ───
    if (StatusUtils.isActiveBooking(status)) {
      final existing = await getActiveBookingForRoom(roomNumber);
      if (existing != null) {
        throw StateError(
          'يوجد حجز نشط بالفعل للغرفة $roomNumber ' //
          '(الضيف: ${existing.guestName})',
        );
      }
    }

    try {
      // ✅ تغليف العملية في معاملة لضمان اتساق البيانات
      final result = await db.transaction(() async {
        final id = await dao.insertOne(
          BookingsCompanion(
            roomNumber: d.Value(roomNumber),
            guestName: d.Value(guestName),
            guestPhone: d.Value(guestPhone),
            guestIdType: d.Value(guestIdType),
            guestIdNumber: d.Value(guestIdNumber),
            guestIdIssueDate: d.Value(guestIdIssueDate),
            guestIdIssuePlace: d.Value(guestIdIssuePlace),
            guestNationality: d.Value(guestNationality),
            guestEmail: d.Value(guestEmail),
            guestAddress: d.Value(guestAddress),
            checkinDate: d.Value(checkinDate),
            checkoutDate: d.Value(checkoutDate),
            actualCheckout: d.Value(actualCheckout),
            status: d.Value(status),
            notes: d.Value(notes),
            expectedNights: d.Value(expectedNights),
            calculatedNights: calculatedNights != null
                ? d.Value(calculatedNights)
                : const d.Value.absent(),
            discount: d.Value(discount),
            discountType: d.Value(discountType),
            discountStartDate: d.Value(discountStartDate),
          ),
        );
        await syncLegacyDiscountToAdjustments(id);
        await derivedFields.refreshForBookingId(id);
        return id;
      });

      unawaited(
        BackupChangeNotifier.instance.notify(
          'bookings',
          'INSERT',
          recordData: {'id': result},
        ),
      );
      // إشعارات فورية (fire-and-forget)
      unawaited(_notifyNewBooking(result));
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'BookingsRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'room': roomNumber, 'guest': guestName, 'status': status},
      );
      rethrow;
    }
  }


  /// Completes checkout and recalculates room occupancy as one local commit.
  /// Side effects are deferred until commit so rollback cannot emit a false
  /// notification or backup event.
  Future<int> completeCheckoutAndRefreshRoomOccupancy({
    required int id,
    required String actualCheckout,
    required int calculatedNights,
  }) async {
    final roomsRepository = RoomsRepository(db);
    final changedRoomNumbers = <String>[];

    final updated = await db.transaction(() async {
      final result = await update(
        id,
        status: 'مكتمل',
        actualCheckout: actualCheckout,
        calculatedNights: calculatedNights,
        emitPostCommitEffects: false,
      );
      if (result == 0) return 0;

      changedRoomNumbers.addAll(
        await roomsRepository.refreshAllRoomOccupancy(
          emitPostCommitEffects: false,
        ),
      );
      return result;
    });

    if (updated > 0) {
      unawaited(
        BackupChangeNotifier.instance.notify(
          'bookings',
          'UPDATE',
          recordData: {'id': id},
        ),
      );
      for (final roomNumber in changedRoomNumbers) {
        unawaited(
          BackupChangeNotifier.instance.notify(
            'rooms',
            'UPDATE',
            recordData: {'room_number': roomNumber},
          ),
        );
      }
      unawaited(_notifyBookingUpdate(id, 'مكتمل'));
    }
    return updated;
  }

  Future<int> delete(int id) async {
    try {
      final result = await dao.softDelete(id);
      if (result > 0) {
        unawaited(
          BackupChangeNotifier.instance.notify(
            'bookings',
            'DELETE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'BookingsRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  // دوال النسخ الاحتياطي

  /// تصدير بيانات الحجوزات
  Future<Map<String, dynamic>> exportData() async {
    final bookingsData = await dao.exportToJson();
    final recordCount = await dao.getRecordCount();

    return {'data': bookingsData, 'count': recordCount, 'entity': 'bookings'};
  }

  /// استيراد بيانات الحجوزات
  Future<void> importData(Map<String, dynamic> data) async {
    if (data.containsKey('data') && data['data'] is List) {
      await dao.importFromJson(
        List<Map<String, dynamic>>.from(data['data'] as List),
      );
    }
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await dao.clearAllData();
  }

  /// الحصول على إجمالي عدد السجلات
  Future<int> getRecordCount() async {
    return dao.getRecordCount();
  }

  /// مزامنة التخفيض القديم (legacy discount) مع جدول التعديلات.
  ///
  /// ─── ملاحظة مهمة (BUG #2 + #3): ───
  /// سجلات legacy_discount في booking_price_adjustments هي سجلات ميتة لا تُستخدم
  /// في الحساب الفعلي. EnhancedBookingCalculationService يستبعدها دائماً في
  /// _fetchActiveAdjustments ويطبق التخفيض القديم مباشرة عبر booking.discount.
  ///
  /// لذلك هذه الدالة تقوم بـ:
  /// 1. إلغاء أي سجلات legacy_discount يتيمة (عند عدم وجود تخفيض)
  /// 2. عدم إنشاء سجلات جديدة (كانت ميتة ولا فائدة منها)

  /// إلغاء جميع سجلات legacy_discount النشطة لحجز معين.
  /// تُستدعى عندما يُزال التخفيض من الحجز (discount <= 0) لمنع سجلات يتيمة.

  /// الحصول على أي حجز نشط للغرفة (التحقق من جميع حالات الحجز النشط)
  Future<Booking?> getActiveBookingForRoom(String roomNumber) async {
    return (db.select(db.bookings)
          ..where((b) => b.roomNumber.equals(roomNumber))
          ..where((b) => b.deletedAt.isNull())
          ..where((b) => b.status.isIn(StatusUtils.activeBookingStatuses))
          ..orderBy([(b) => d.OrderingTerm.desc(b.checkinDate)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// إرسال إشعارات (WhatsApp + Telegram) لحجز جديد
  Future<void> _notifyNewBooking(int id) async {
    try {
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(id))).getSingleOrNull();
      if (booking == null) return;

      final roomNumber = booking.roomNumber;
      final guestName = booking.guestName;
      final guestPhone = booking.guestPhone;
      final checkinDate = booking.checkinDate;
      final checkoutDate = booking.checkoutDate;
      final nights = booking.expectedNights;

      unawaited(
        WhatsAppNotificationService.instance.notifyNewBooking(
          roomNumber: roomNumber,
          guestName: guestName,
          guestPhone: guestPhone,
          checkinDate: checkinDate,
          checkoutDate: checkoutDate,
          nights: nights,
        ),
      );
      unawaited(
        TelegramNotificationService.instance.notifyNewBooking(
          roomNumber: roomNumber,
          guestName: guestName,
          guestPhone: guestPhone,
          checkinDate: checkinDate,
          checkoutDate: checkoutDate,
          nights: nights,
        ),
      );
    } catch (e) {
      dlog(() => '⚠️ فشل إرسال إشعار الحجز الجديد: $e');
    }
  }

  /// إرسال إشعارات (WhatsApp + Telegram) عند تغيير حالة الحجز
  Future<void> _notifyBookingUpdate(int id, String newStatus) async {
    try {
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(id))).getSingleOrNull();
      if (booking == null) return;

      final roomNumber = booking.roomNumber;
      final guestName = booking.guestName;

      // حالة تسجيل دخول (check-in): نشط/active/confirmed
      if (newStatus == 'نشط' ||
          newStatus == 'active' ||
          newStatus == 'confirmed') {
        unawaited(
          WhatsAppNotificationService.instance.notifyCheckIn(
            roomNumber: roomNumber,
            guestName: guestName,
            guestPhone: booking.guestPhone,
            expectedNights: booking.expectedNights,
          ),
        );
        unawaited(
          TelegramNotificationService.instance.notifyCheckIn(
            roomNumber: roomNumber,
            guestName: guestName,
            guestPhone: booking.guestPhone,
            expectedNights: booking.expectedNights,
          ),
        );
      } else if (newStatus == 'مكتمل') {
        final totalPaid = booking.totalPaidCached;
        final remaining = booking.remainingBalanceCached;

        unawaited(
          WhatsAppNotificationService.instance.notifyCheckOut(
            roomNumber: roomNumber,
            guestName: guestName,
            actualNights: booking.calculatedNights,
            totalPaid: totalPaid,
            remaining: remaining > 0 ? remaining : null,
          ),
        );
        unawaited(
          TelegramNotificationService.instance.notifyCheckOut(
            roomNumber: roomNumber,
            guestName: guestName,
            actualNights: booking.calculatedNights,
            totalPaid: totalPaid,
            remaining: remaining > 0 ? remaining : null,
          ),
        );
      }
    } catch (e) {
      dlog(() => '⚠️ فشل إرسال إشعار تحديث الحجز: $e');
    }
  }
}
