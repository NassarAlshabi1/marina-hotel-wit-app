part of 'payments_repository.dart';

/// مسؤولية مستخرجة من PaymentsRepository (class-metrics).
/// بلا `on` لأن `on C` مع `class C with M` غير صالح في Dart؛
/// الأعضاء المطلوبة معلنة هنا كمجردة ويوفّرها الصنف.
mixin PaymentsRepositoryActions {
  PaymentsDao get dao;
  AppDatabase get db;
  BookingDerivedFieldsService get derivedFields;

  Future<int> create({
    required double amount,
    required String paymentDate,
    required String paymentMethod,
    required String revenueType,
    int? bookingLocalId,
    int? serverBookingId,
    String? roomNumber,
    String? notes,
    bool isPendingBalance = false,
    // ✅ رابط دفعة بدين مسدَّد من شاشة الديون (Debts.localUuid) — يجعل
    // تسديد الدين دفعة حقيقية في جدول payments فتظهر في مدفوعات اليوم
    // الفندقي وفي الداشبورد تلقائياً (نفس الاستعلام الموحّد SUM(amount)
    // WHERE hotel_day_key = ...)، بدل أن تبقى تحديثاً معزولاً داخل جدول
    // debts فقط. العمود موجود أصلاً في الجدول والمزامنة (migration قديم)
    // لكنه لم يكن يُملأ من أي مسار إنشاء دفعة قبل هذا الإصلاح.
    String? linkedDebtUuid,
  }) async {
    try {
      if (!PaymentSessionContext.isActive) {
        throw StateError('لا يمكن تسجيل دفعة دون جلسة مستخدم نشطة');
      }
      final hotelDayKey =
          HotelTimeEngine.resolvePaymentHotelDayKey(
            storedHotelDayKey: null,
            paymentDate: paymentDate,
          ) ??
          HotelTimeEngine.getHotelDayKey();

      String? bookingUuidCache;
      if (bookingLocalId != null) {
        final booking = await (db.select(
          db.bookings,
        )..where((b) => b.id.equals(bookingLocalId))).getSingleOrNull();
        bookingUuidCache = booking?.localUuid;
      }

      // ✅ تغليف العملية في معاملة لضمان اتساق البيانات
      final result = await db.transaction(() async {
        final id = await dao.insertOne(
          PaymentsCompanion(
            bookingLocalId: d.Value(bookingLocalId),
            serverBookingId: d.Value(serverBookingId),
            roomNumber: d.Value(roomNumber),
            amount: d.Value(amount),
            paymentDate: d.Value(paymentDate),
            notes: d.Value(notes),
            paymentMethod: d.Value(paymentMethod),
            revenueType: d.Value(revenueType),
            hotelDayKey: d.Value(hotelDayKey),
            bookingUuidCache: d.Value(bookingUuidCache),
            isPendingBalance: d.Value(isPendingBalance),
            linkedDebtUuid: d.Value(linkedDebtUuid),
            receivedByUserId: d.Value(PaymentSessionContext.userId),
            receivedByName: d.Value(PaymentSessionContext.userName),
            receivedSessionUuid: d.Value(PaymentSessionContext.sessionUuid),
            receivedByCloudId: d.Value(PaymentSessionContext.cloudUserId),
          ),
        );
        if (bookingLocalId != null) {
          await derivedFields.refreshForBookingId(bookingLocalId);
        }
        return id;
      });

      unawaited(
        AutoBackupManager.instance.onDataChange(
          'payments',
          'INSERT',
          recordData: {'amount': amount},
        ),
      );
      // إشعارات فورية (fire-and-forget)
      unawaited(_notifyPaymentReceived(result));
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'PaymentsRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {
          'amount': '$amount',
          'method': paymentMethod,
          'bookingId': '$bookingLocalId',
        },
      );
      rethrow;
    }
  }

  Future<void> _notifyPaymentReceived(int paymentId) async {
    try {
      final payment = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(paymentId))).getSingleOrNull();
      if (payment == null) return;

      // الحصول على معلومات الحجز إن وجد
      String roomNumber = payment.roomNumber ?? '-';
      String guestName = '-';
      if (payment.bookingLocalId != null) {
        try {
          final booking =
              await (db.select(db.bookings)
                    ..where((b) => b.id.equals(payment.bookingLocalId!)))
                  .getSingleOrNull();
          if (booking != null) {
            roomNumber = booking.roomNumber;
            guestName = booking.guestName;
          }
        } catch (_) {}
      }

      unawaited(
        WhatsAppNotificationService.instance.notifyPayment(
          roomNumber: roomNumber,
          guestName: guestName,
          amount: payment.amount,
          paymentMethod: payment.paymentMethod,
        ),
      );
      unawaited(
        TelegramNotificationService.instance.notifyPayment(
          roomNumber: roomNumber,
          guestName: guestName,
          amount: payment.amount,
          paymentMethod: payment.paymentMethod,
        ),
      );
    } catch (e) {
      dlog(() => '⚠️ فشل إرسال إشعار الدفعة: $e');
    }
  }
}
