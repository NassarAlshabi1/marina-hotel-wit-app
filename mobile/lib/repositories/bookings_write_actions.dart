part of 'bookings_repository.dart';

/// مسؤولية مستخرجة من BookingsRepository (class-metrics).
/// بلا `on` لأن `on C` مع `class C with M` غير صالح في Dart؛
/// الأعضاء المطلوبة معلنة هنا كمجردة ويوفّرها الصنف.
mixin BookingsWriteActions {
  Future<void> _notifyBookingUpdate(int id, String newStatus);
  BookingsDao get dao;
  AppDatabase get db;
  BookingDerivedFieldsService get derivedFields;
  Future<Booking?> getActiveBookingForRoom(String roomNumber);

  Future<int> update(
    int id, {
    String? roomNumber,
    String? guestName,
    String? guestPhone,
    String? guestIdType,
    String? guestIdNumber,
    String? guestIdIssueDate,
    String? guestIdIssuePlace,
    String? guestNationality,
    String? guestEmail,
    String? guestAddress,
    String? checkinDate,
    String? checkoutDate,
    String? actualCheckout,
    String? status,
    String? notes,
    int? expectedNights,
    int? calculatedNights,
    double? discount,
    String? discountType,
    String? discountStartDate,
    bool emitPostCommitEffects = true,
  }) async {
    // ✅ فحص الحجز المزدوج عند تغيير الغرفة
    if (roomNumber != null) {
      final existing = await getActiveBookingForRoom(roomNumber);
      if (existing != null && existing.id != id) {
        throw StateError(
          'يوجد حجز نشط بالفعل للغرفة $roomNumber '
          '(الضيف: ${existing.guestName})',
        );
      }
    }

    try {
      // ✅ تغليف العملية في معاملة لضمان اتساق البيانات
      final result = await db.transaction(() async {
        // ✅ P1 (double-checkout): حرس حتمية المغادرة — بعد تسجيل وقت
        // المغادرة لا يجوز استبداله بقيمة مختلفة (إعادة ضغط «تسجيل
        // المغادرة»/«مغادرة مبكرة» تستبدل actualCheckout بوقت أحدث فتمدد
        // الليالي وتضخّم الفاتورة). المسارات الشرعية لا تتأثر:
        //  - booking_edit يمرر actualCheckout = null للحجز المكتمل مسبقاً.
        //  - settings_guests يغادر الحجوزات النشطة فقط (أول مغادرة).
        //  - مزامنة Appwrite/السحب تستخدم upsert عبر DAO لا هذه الدالة.
        //  - القيمة نفسها (idempotent) مسموحة، والغياب (null) لا يغيّر شيئاً.
        final current = await dao.getById(id);
        final recorded = current?.actualCheckout;
        final hasRecordedCheckout = recorded != null && recorded.isNotEmpty;
        final isFirstCheckout =
            current != null &&
            !hasRecordedCheckout &&
            actualCheckout != null &&
            actualCheckout.isNotEmpty;
        if (current != null) {
          if (hasRecordedCheckout &&
              actualCheckout != null &&
              actualCheckout != recorded) {
            throw StateError(
              'لا يمكن تسجيل المغادرة مرتين للحجز $id — '
              'غادر فعلياً بتاريخ $recorded '
              '(الحالة: ${current.status})',
            );
          }
        }
        final updated = await dao.updateById(
          id,
          BookingsCompanion(
            roomNumber: roomNumber != null
                ? d.Value(roomNumber)
                : const d.Value.absent(),
            guestName: guestName != null
                ? d.Value(guestName)
                : const d.Value.absent(),
            guestPhone: guestPhone != null
                ? d.Value(guestPhone)
                : const d.Value.absent(),
            guestIdType: guestIdType != null
                ? d.Value(guestIdType)
                : const d.Value.absent(),
            guestIdNumber: guestIdNumber != null
                ? d.Value(guestIdNumber)
                : const d.Value.absent(),
            guestIdIssueDate: guestIdIssueDate != null
                ? d.Value(guestIdIssueDate)
                : const d.Value.absent(),
            guestIdIssuePlace: guestIdIssuePlace != null
                ? d.Value(guestIdIssuePlace)
                : const d.Value.absent(),
            guestNationality: guestNationality != null
                ? d.Value(guestNationality)
                : const d.Value.absent(),
            guestEmail: guestEmail != null
                ? d.Value(guestEmail)
                : const d.Value.absent(),
            guestAddress: guestAddress != null
                ? d.Value(guestAddress)
                : const d.Value.absent(),
            checkinDate: checkinDate != null
                ? d.Value(checkinDate)
                : const d.Value.absent(),
            checkoutDate: checkoutDate != null
                ? d.Value(checkoutDate)
                : const d.Value.absent(),
            actualCheckout: actualCheckout != null
                ? d.Value(actualCheckout)
                : const d.Value.absent(),
            status: status != null ? d.Value(status) : const d.Value.absent(),
            notes: notes != null ? d.Value(notes) : const d.Value.absent(),
            expectedNights: expectedNights != null
                ? d.Value(expectedNights)
                : const d.Value.absent(),
            calculatedNights: calculatedNights != null
                ? d.Value(calculatedNights)
                : const d.Value.absent(),
            discount: discount != null
                ? d.Value(discount)
                : const d.Value.absent(),
            discountType: discountType != null
                ? d.Value(discountType)
                : const d.Value.absent(),
            discountStartDate: discountStartDate != null
                ? d.Value(discountStartDate)
                : const d.Value.absent(),
          ),
        );
        if (updated > 0) {
          await syncLegacyDiscountToAdjustments(id);
          // The first checkout must trim nights to the actual departure time.
          // Later refreshes (for example after a payment) must preserve them.
          await derivedFields.refreshForBookingId(
            id,
            forceRebuild: isFirstCheckout,
          );
        }
        return updated;
      });

      if (result > 0 && emitPostCommitEffects) {
        unawaited(
          BackupChangeNotifier.instance.notify(
            'bookings',
            'UPDATE',
            recordData: {'id': id},
          ),
        );
        if (status != null) {
          unawaited(_notifyBookingUpdate(id, status));
        }
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'BookingsRepository',
        action: 'update',
        error: e,
        stackTrace: stack,
        extra: {
          'id': '$id',
          'newStatus': status ?? '',
          'newRoom': roomNumber ?? '',
        },
      );
      rethrow;
    }
  }

  Future<void> syncLegacyDiscountToAdjustments(
    int bookingId, {
    bool enqueueOutbox = true,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    final discount = booking.discount;
    if (discount <= 0 || booking.discountType == 'total') {
      // لا يوجد تخفيض — ألغِ أي سجلات يتيمة
      await _cancelLegacyDiscountAdjustments(
        bookingId,
        enqueueOutbox: enqueueOutbox,
      );
      return;
    }

    // التخفيض موجود — لا حاجة لإنشاء سجل legacy_discount لأن:
    // 1. EnhancedBookingCalculationService يستبعدها دائماً
    // 2. التخفيض يُطبق مباشرة عبر booking.discount في المسار القديم
    // فقط تأكد من تنظيف أي سجلات يتيمة بمبلغ مختلف
    await _cancelLegacyDiscountAdjustments(
      bookingId,
      enqueueOutbox: enqueueOutbox,
    );
  }

  Future<void> _cancelLegacyDiscountAdjustments(
    int bookingId, {
    bool enqueueOutbox = true,
  }) async {
    final now = Time.nowEpoch();
    final nowIso = DateTime.now().toUtc().toIso8601String();

    // جلب السجلات قبل التحديث لإنشاء outbox entries
    final orphans =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalId.equals(bookingId))
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull())
              ..where((a) => a.reason.equals('legacy_discount')))
            .get();

    if (orphans.isEmpty) return;

    await (db.update(db.bookingPriceAdjustments)
          ..where((a) => a.bookingLocalId.equals(bookingId))
          ..where((a) => a.isActive.equals(true))
          ..where((a) => a.deletedAt.isNull())
          ..where((a) => a.reason.equals('legacy_discount')))
        .write(
          BookingPriceAdjustmentsCompanion(
            isActive: const d.Value(false),
            cancelledAt: d.Value(nowIso),
            cancelledBy: const d.Value('auto_cleanup'),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            updatedAtIso: d.Value(nowIso),
            lastModifiedEpoch: d.Value(now),
          ),
        );

    // لا تُرحّل صيانة السجلات المسحوبة من Appwrite إلى Outbox. أمّا صيانة
    // التعديل المحلي فتحتفظ بالسلوك الحالي وتُرفع تلقائياً.
    if (enqueueOutbox) {
      final outboxDao = OutboxDao(db);
      await outboxDao.mergeBatch(
        orphans
            .map(
              (orphan) => <String, dynamic>{
                'entity': 'booking_price_adjustments',
                'op': 'update',
                'localUuid': orphan.localUuid,
                'payload': <String, dynamic>{
                  'isActive': false,
                  'cancelledAt': nowIso,
                  'cancelledBy': 'auto_cleanup',
                },
                'clientTs': now,
              },
            )
            .toList(),
      );
    }
  }
}
