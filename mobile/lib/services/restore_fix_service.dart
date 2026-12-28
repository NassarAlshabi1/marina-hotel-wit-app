import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/booking_payment_matcher.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'daos/bookings_dao.dart';
import 'daos/debts_dao.dart';
import 'daos/outbox_dao.dart';
import 'daos/payments_dao.dart';
import 'daos/rooms_dao.dart';
import 'enhanced_booking_calculation_service.dart';
import 'local_db.dart';

/// استثناء يُرمى عند فشل التحقق من صحة بيانات النسخة الاحتياطية
class RestoreValidationException implements Exception {
  RestoreValidationException(this.message);
  final String message;

  @override
  String toString() => 'RestoreValidationException: $message';
}

/// نموذج لتخزين معلومات اللقطة الاحتياطية
class RestoreSnapshot {
  RestoreSnapshot({
    required this.filePath,
    required this.createdAt,
    required this.recordCounts,
    required this.totalSizeBytes,
  });

  factory RestoreSnapshot.fromJson(Map<String, dynamic> json) =>
      RestoreSnapshot(
        filePath: json['filePath'] as String,
        createdAt: DateTime.parse(json['createdAt'] as String),
        recordCounts: Map<String, int>.from(json['recordCounts'] as Map),
        totalSizeBytes: json['totalSizeBytes'] as int,
      );
  final String filePath;
  final DateTime createdAt;
  final Map<String, int> recordCounts;
  final int totalSizeBytes;

  Map<String, dynamic> toJson() => {
    'filePath': filePath,
    'createdAt': createdAt.toIso8601String(),
    'recordCounts': recordCounts,
    'totalSizeBytes': totalSizeBytes,
  };
}

/// تقرير شامل عن عملية الإصلاح التلقائي
class RestoreFixReport {
  RestoreFixReport({
    required this.success,
    required this.bookingsFixed,
    required this.roomsUpdated,
    required this.paymentsRecalculated,
    required this.changes,
    required this.executedAt,
    required this.durationMs,
    this.error,
  });

  factory RestoreFixReport.fromJson(Map<String, dynamic> json) =>
      RestoreFixReport(
        success: json['success'] as bool,
        bookingsFixed: json['bookingsFixed'] as int,
        roomsUpdated: json['roomsUpdated'] as int,
        paymentsRecalculated: json['paymentsRecalculated'] as int,
        changes: List<String>.from(json['changes'] as List),
        error: json['error'] as String?,
        executedAt: DateTime.parse(json['executedAt'] as String),
        durationMs: json['durationMs'] as int,
      );
  final bool success;
  final int bookingsFixed;
  final int roomsUpdated;
  final int paymentsRecalculated;
  final List<String> changes;
  final String? error;
  final DateTime executedAt;
  final int durationMs;

  Map<String, dynamic> toJson() => {
    'success': success,
    'bookingsFixed': bookingsFixed,
    'roomsUpdated': roomsUpdated,
    'paymentsRecalculated': paymentsRecalculated,
    'changes': changes,
    'error': error,
    'executedAt': executedAt.toIso8601String(),
    'durationMs': durationMs,
  };
}

/// خدمة الإصلاح التلقائي للنسخة الاحتياطية
/// تقوم بإعادة حساب الليالي، حالات الغرف، والمدفوعات بعد استعادة النسخة الاحتياطية
class RestoreFixService {
  RestoreFixService(this.db, {this.onBeforeCommit})
    : bookingsDao = BookingsDao(db, OutboxDao(db)),
      roomsDao = RoomsDao(db, OutboxDao(db)),
      paymentsDao = PaymentsDao(db, OutboxDao(db)),
      debtsDao = DebtsDao(db, OutboxDao(db));
  final AppDatabase db;
  final BookingsDao bookingsDao;
  final RoomsDao roomsDao;
  final PaymentsDao paymentsDao;
  final DebtsDao debtsDao;
  final Future<void> Function()? onBeforeCommit;
  bool _conflictTableReady = false;

  // ملاحظة: جميع المبالغ المالية تستخدم int (الريال اليمني بدون كسور)

  /// إنشاء لقطة احتياطية محلية قبل بدء عملية الإصلاح
  Future<RestoreSnapshot> createLocalSnapshot(
    String prefix, {
    bool useTransaction = true,
  }) async {
    dlog(
      () =>
          '📸 إنشاء لقطة احتياطية أمان: ${prefix}_restore_snapshot_${Time.nowEpoch()}.json',
    );

    Future<RestoreSnapshot> doCreate() async {
      final directory = await _resolveCacheDirectory();
      final timestamp = Time.nowEpoch();
      final filename = '${prefix}_restore_snapshot_$timestamp.json';
      final filePath = '${directory.path}/$filename';

      try {
        final bookingsData = await bookingsDao.exportToJson();
        final roomsData = await roomsDao.exportToJson();
        final paymentsData = await paymentsDao.exportToJson();
        final debtsData = await debtsDao.exportToJson(includeDeleted: true);

        final snapshotData = {
          'metadata': {
            'timestamp': timestamp,
            'createdAt': DateTime.now().toIso8601String(),
            'deviceId': 'local_device',
            'version': '1.0',
          },
          'bookings': bookingsData,
          'rooms': roomsData,
          'payments': paymentsData,
          'debts': debtsData,
        };

        final jsonString = jsonEncode(snapshotData);
        final file = File(filePath);
        await file.writeAsString(jsonString);

        final recordCounts = {
          'bookings': bookingsData.length,
          'rooms': roomsData.length,
          'payments': paymentsData.length,
          'debts': debtsData.length,
        };

        return RestoreSnapshot(
          filePath: filePath,
          createdAt: DateTime.now(),
          recordCounts: recordCounts,
          totalSizeBytes: await file.length(),
        );
      } catch (e) {
        dlog(() => '❌ خطأ في إنشاء اللقطة الاحتياطية: $e');
        rethrow;
      }
    }

    if (useTransaction) {
      return db.transaction<RestoreSnapshot>(doCreate);
    }
    return doCreate();
  }

  Future<Directory> _resolveCacheDirectory() async {
    try {
      return await getApplicationCacheDirectory();
    } catch (_) {
      return Directory.systemTemp.createTemp('marina_cache_');
    }
  }

  /// الدالة الرئيسية لتشغيل الإصلاح التلقائي
  Future<RestoreFixReport> runAutoFixAfterRestore({
    DateTime? backupTimestamp,
  }) async {
    dlog('🔄 بدء عملية الإصلاح التلقائي للنسخة الاحتياطية...');

    final startTime = DateTime.now();
    int bookingsFixed = 0;
    int roomsUpdated = 0;
    int paymentsChecked = 0;
    final List<String> changes = [];
    RestoreSnapshot? snapshot;

    try {
      // تنفيذ الإصلاح داخل معاملة واحدة
      await db.transaction(() async {
        // إنشاء لقطة احتياطية للأمان داخل نفس المعاملة
        snapshot = await createLocalSnapshot('auto_fix', useTransaction: false);
        final now = DateTime.now();
        final fixId = IdGen.uuid();

        // البحث عن الحجوزات التي تحتاج إصلاح
        final bookingsToFix = await _getBookingsNeedingFix(
          backupTimestamp,
          now,
        );
        dlog(() => '🔍 العثور على ${bookingsToFix.length} حجز يحتاج إلى إصلاح');

        for (final booking in bookingsToFix) {
          final bookingChanges = await _fixBookingDatesAndNights(
            booking,
            now,
            fixId,
          );
          if (bookingChanges.isNotEmpty) {
            bookingsFixed++;
            changes.addAll(bookingChanges);
          }

          final updatedBooking = await (db.select(
            db.bookings,
          )..where((b) => b.id.equals(booking.id))).getSingleOrNull();

          if (updatedBooking != null) {
            final paymentChanges = await _recalculateBookingFinancials(
              updatedBooking,
              fixId,
            );
            if (paymentChanges.isNotEmpty) {
              paymentsChecked++;
              changes.addAll(paymentChanges);
            }
          }
        }

        // تحديث حالات الغرف
        final roomChanges = await _updateRoomStatusesFromBookings(fixId);
        changes.addAll(roomChanges);

        final _BookingStructuresResult structuresResult =
            await _rebuildBookingStructures(now);
        changes.addAll(structuresResult.changes);
        roomsUpdated = roomChanges.length + structuresResult.roomsTouched;
        paymentsChecked += structuresResult.paymentsProcessed;

        if (onBeforeCommit != null) {
          await onBeforeCommit!();
        }
      });

      // حذف اللقطة الاحتياطية عند النجاح
      final snapshotPath = snapshot?.filePath;
      if (snapshotPath != null) {
        await _deleteSnapshot(snapshotPath);
      }

      final duration = DateTime.now().difference(startTime).inMilliseconds;

      dlog('✅ اكتمل الإصلاح التلقائي بنجاح');
      dlog('📊 الإحصائيات:');
      dlog(() => '   - الحجوزات المصلحة: $bookingsFixed');
      dlog(() => '   - الغرف المحدثة: $roomsUpdated');
      dlog(() => '   - الدفعات المتحقق منها: $paymentsChecked');
      dlog(() => '   - المدة: ${(duration / 1000).toStringAsFixed(1)} ثانية');

      return RestoreFixReport(
        success: true,
        bookingsFixed: bookingsFixed,
        roomsUpdated: roomsUpdated,
        paymentsRecalculated: paymentsChecked,
        changes: changes,
        executedAt: startTime,
        durationMs: duration,
      );
    } catch (e, stackTrace) {
      dlog(() => '❌ فشل الإصلاح التلقائي: $e');
      dlog(() => 'Stack trace: $stackTrace');

      // استعادة اللقطة الاحتياطية في حالة الفشل
      final snapshotPath = snapshot?.filePath;
      if (snapshotPath != null) {
        try {
          await _restoreFromSnapshot(snapshotPath);
          dlog('✅ تم استعادة البيانات من اللقطة الاحتياطية');
        } catch (restoreError) {
          dlog(() => '❌ فشل في استعادة اللقطة الاحتياطية: $restoreError');
        }
      }

      final duration = DateTime.now().difference(startTime).inMilliseconds;

      return RestoreFixReport(
        success: false,
        bookingsFixed: 0,
        roomsUpdated: 0,
        paymentsRecalculated: 0,
        changes: [],
        error: e.toString(),
        executedAt: startTime,
        durationMs: duration,
      );
    }
  }

  /// البحث عن الحجوزات التي تحتاج إصلاح
  Future<List<Booking>> _getBookingsNeedingFix(
    DateTime? backupDate,
    DateTime now,
  ) async {
    final query = db.select(db.bookings);

    // استثناء الحجوزات المحذوفة
    query.where((b) => b.deletedAt.isNull());

    // البحث عن الحجوزات النشطة (لم تسجل مغادرة فعلية)
    query.where((b) => b.actualCheckout.isNull());

    // تصفية الحجوزات النشطة فقط - سيتم التحقق باستخدام StatusUtils بعد الاستعلام

    // التأكد من وجود تاريخ الدخول
    query.where((b) => b.checkinDate.isNotNull());

    final allBookings = await query.get();

    // تصفية الحجوزات النشطة باستخدام StatusUtils
    return allBookings
        .where((b) => StatusUtils.isActiveBooking(b.status))
        .toList();
  }

  /// إصلاح تواريخ وليالي الحجز
  Future<List<String>> _fixBookingDatesAndNights(
    Booking booking,
    DateTime now,
    String fixId,
  ) async {
    final List<String> changes = [];

    try {
      // تاريخ المغادرة المخطط لا يوقف الإقامة؛ النهاية المحاسبية هي
      // actualCheckout المسجل فقط، وإلا تستمر حتى لحظة الإصلاح.
      final checkinDate = DateTime.parse(booking.checkinDate);
      final checkoutDate = Time.effectiveStayEnd(
        actualCheckout: DateTime.tryParse(booking.actualCheckout ?? ''),
        now: now,
      );

      // حساب الليالي باستخدام قاعدة الساعة 14:00
      final calculatedNights = Time.nightsWithCutoff(
        checkinDate,
        checkout: checkoutDate,
      );

      // مقارنة مع القيم الحالية
      if (calculatedNights != booking.calculatedNights ||
          calculatedNights != booking.expectedNights) {
        // تسجيل التغيير
        await _logChange(
          fixId: fixId,
          targetTable: 'bookings',
          targetRecordId: booking.id,
          fieldName: 'calculatedNights',
          oldValue: booking.calculatedNights.toString(),
          newValue: calculatedNights.toString(),
          reason:
              'إعادة حساب الليالي بناءً على تاريخ الدخول والخروج مع قاعدة 14:00',
          fixType: 'nights_recalc',
        );

        await _logConflict(
          fixId: fixId,
          tableName: 'bookings',
          fixType: 'nights_recalc',
          localUuid: booking.localUuid,
          oldData: {
            'calculated_nights': booking.calculatedNights,
            'expected_nights': booking.expectedNights,
          },
          newData: {
            'calculated_nights': calculatedNights,
            'expected_nights': calculatedNights,
          },
        );

        // ✅ اشتقاق صامت: كتابة مباشرة بلا lastModified وبلا outbox —
        // updateById كان يرفع lastModified ويضع الحجز في طابور الرفع
        // فيبدو إعادة الحساب تعديل مستخدم يُصدى إلى بقية الأجهزة.
        await (db.update(
          db.bookings,
        )..where((b) => b.id.equals(booking.id))).write(
          BookingsCompanion(
            calculatedNights: Value(calculatedNights),
            expectedNights: Value(calculatedNights),
            updatedAt: Value(Time.nowEpoch()),
          ),
        );

        final changeMsg =
            'إصلاح الحجز #${booking.id}: تحديث الليالي من ${booking.calculatedNights} إلى $calculatedNights';
        changes.add(changeMsg);
        dlog(() => '✏️ $changeMsg');
      }
    } catch (e) {
      dlog(() => '⚠️ خطأ في إصلاح الحجز #${booking.id}: $e');
    }

    return changes;
  }

  /// إعادة حساب المعاملات المالية للحجز
  Future<List<String>> _recalculateBookingFinancials(
    Booking booking,
    String fixId,
  ) async {
    final changes = <String>[];
    try {
      final rawPayments =
          await (db.select(db.payments)
                // الربط بـ UUID الثابت + الرقم المحلي معًا لتجنّب تضارب bookingLocalId
                ..where(
                  (p) =>
                      p.bookingLocalId.equals(booking.id) |
                      p.bookingUuidCache.isIn(
                        BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                      ),
                )
                ..where((p) => p.deletedAt.isNull()))
              .get();
      final payments = rawPayments.where(
        (payment) => BookingPaymentMatcher.matches(payment, booking),
      );

      final totalPaid = payments.fold<double>(
        0,
        (sum, payment) => sum + payment.amount,
      );

      final room =
          await (db.select(db.rooms)
                ..where((r) => r.roomNumber.equals(booking.roomNumber)))
              .getSingleOrNull();
      double? expectedTotal;
      if (room != null) {
        // ✅ اتحاد الربطين (booking_local_id | booking_uuid_cache)
        // كنظيره Kotlin queryNightRates: ليلة مستعادة/مسحوبة قد
        // تحمل UUID الحجز فقط ورقماً محلياً آخر، فالقراءة بالرقمي
        // وحده كانت تُسقطها وتعيد التسعير بسعر الغرفة.
        final nights =
            await (db.select(db.bookingNights)
                  ..where(
                    (n) =>
                        n.bookingLocalId.equals(booking.id) |
                        n.bookingUuidCache.isIn(
                          BookingPaymentMatcher.uuidCandidates(
                            booking.localUuid,
                          ),
                        ),
                  )
                  ..where((n) => n.deletedAt.isNull()))
                .get();

        // أسعار الليالي الفعلية: final_rate (وصفر حقيقي لخصم
        // 100% يُجمع صفراً) لا nightly_rate الخام؛ وبلا دفتر
        // يُبنى الاحتياطي من سعر الغرفة + تعديلات السعر النشطة
        // المجدولة + الخصم القديم لكل ليلة (نظير Kotlin
        // fallbackNightRates).
        final List<double> nightRates;
        if (nights.isNotEmpty) {
          nightRates = [for (final n in nights) _effectiveNightRate(n)];
        } else {
          nightRates = await _fallbackNightRates(booking, room.price);
        }
        final subtotal = nightRates
            .fold<double>(0, (sum, rate) => sum + rate)
            .truncateToDouble();
        if (booking.discount > 0 && booking.discountType == 'total') {
          // الخصم الكلي يُطرح مرة واحدة في المسارين ولا يصنع
          // ليالٍ مجانية: حدّ ريال لكل ليلة موجبة (minNetTotal).
          final floor = math.min(_minNetTotal(nightRates), subtotal);
          expectedTotal = (subtotal - booking.discount.truncateToDouble())
              .clamp(floor, subtotal);
        } else {
          expectedTotal = subtotal;
        }

        // ✅ (مطابقة بيانات المزامنة 2026-11-29 — عقد فرع الأداء)
        // الثابت المالي remaining = due − paid بلا قصّ:
        // فائض الدفع بعد المغادرة المبكّرة يظهر رصيداً دائناً
        // سالباً في شاشات الدفع ويُعالج بمسار الاسترداد.
        final remainingBalance = expectedTotal - totalPaid;
        final isFullyPaid = remainingBalance <= 0;

        if (booking.totalDueCached != expectedTotal ||
            booking.totalPaidCached != totalPaid ||
            booking.remainingBalanceCached != remainingBalance ||
            booking.isFullyPaid != isFullyPaid) {
          // ✅ اشتقاق صامت (انظر _fixBookingDatesAndNights).
          await (db.update(
            db.bookings,
          )..where((b) => b.id.equals(booking.id))).write(
            BookingsCompanion(
              totalDueCached: Value(expectedTotal),
              totalPaidCached: Value(totalPaid),
              remainingBalanceCached: Value(remainingBalance),
              isFullyPaid: Value(isFullyPaid),
              updatedAt: Value(Time.nowEpoch()),
            ),
          );

          changes.add(
            'تحديث المبالغ المخزنة للحجز #${booking.id}: الإجمالي=$expectedTotal, المدفوع=$totalPaid, المتبقي=$remainingBalance',
          );
          dlog(() => '💰 ${changes.last}');
        }

        if ((totalPaid - expectedTotal).abs() > 0 &&
            totalPaid != expectedTotal) {
          await _logChange(
            fixId: fixId,
            targetTable: 'payments',
            targetRecordId: booking.id,
            fieldName: 'amount_check',
            oldValue: totalPaid.toString(),
            newValue: expectedTotal.toString(),
            reason:
                'مبلغ الدفع لا يتطابق مع المبلغ المتوقع (${booking.calculatedNights} × ${room.price})',
            fixType: 'payment_check',
          );
          await _logConflict(
            fixId: fixId,
            tableName: 'payments',
            fixType: 'payment_check',
            localUuid: booking.localUuid,
            oldData: {'total_paid': totalPaid},
            newData: {'expected_total': expectedTotal},
          );
          final warningMsg =
              'تنبيه: الحجز #${booking.id} - إجمالي المدفوعات ($totalPaid) لا يتطابق مع المتوقع ($expectedTotal)';
          changes.add(warningMsg);
          dlog(() => '⚠️ $warningMsg');
        }
      }

      // اتحاد الربطين كالليالي: دين مستعاد قد يحمل UUID الحجز فقط.
      final debts =
          await (db.select(db.debts)
                ..where(
                  (d) =>
                      d.bookingLocalId.equals(booking.id) |
                      d.bookingUuidCache.isIn(
                        BookingPaymentMatcher.uuidCandidates(
                          booking.localUuid,
                        ),
                      ),
                )
                ..where((d) => d.deletedAt.isNull()))
              .get();
      if (debts.isNotEmpty && expectedTotal != null) {
        // ✅ (مطابقة بيانات المزامنة) نفس الثابت — بلا قصّ.
        final remaining = expectedTotal - totalPaid;
        final isSettled = remaining <= 0 ? 1 : 0;
        for (final debt in debts) {
          final shouldUpdate =
              debt.totalAmount != expectedTotal ||
              debt.paidAmount != totalPaid ||
              debt.remainingAmount != remaining ||
              debt.isSettled != isSettled;
          if (shouldUpdate) {
            await _logConflict(
              fixId: fixId,
              tableName: 'debts',
              fixType: 'debt_recalc',
              localUuid: debt.localUuid,
              oldData: {
                'total_amount': debt.totalAmount,
                'paid_amount': debt.paidAmount,
                'remaining_amount': debt.remainingAmount,
                'is_settled': debt.isSettled,
              },
              newData: {
                'total_amount': expectedTotal,
                'paid_amount': totalPaid,
                'remaining_amount': remaining,
                'is_settled': isSettled,
              },
            );
            await (db.update(
              db.debts,
            )..where((t) => t.id.equals(debt.id))).write(
              DebtsCompanion(
                totalAmount: Value(expectedTotal),
                paidAmount: Value(totalPaid),
                remainingAmount: Value(remaining),
                isSettled: Value(isSettled),
                updatedAt: Value(Time.nowEpoch()),
                // بلا lastModified: إعادة حساب مشتقة لا تعديل مستخدم.
              ),
            );
            changes.add(
              'إعادة احتساب الدين للحجز #${booking.id}: المتبقي $remaining، تم ${isSettled == 1 ? 'إغلاق الدين' : 'تحديثه'}',
            );
          }
        }
      }
    } catch (e) {
      dlog(() => '⚠️ خطأ في فحص المدفوعات للحجز #${booking.id}: $e');
    }
    return changes;
  }

  /// سعر الليلة الفعلي بريال صحيح (نظير Kotlin
  /// BookingFinancials.effectiveNightRate): النهائي الموجب، أو
  /// صفر حقيقي لخصم 100% (base>0 وbase+adjustment<=0)، أو
  /// nightlyRate عند نهائي غير مضبوط.
  double _effectiveNightRate(BookingNight night) {
    final finalRate = night.finalRate.truncateToDouble();
    if (finalRate > 0) return finalRate;
    final base = night.baseRate.truncateToDouble();
    final adjustment = night.adjustment.truncateToDouble();
    if (finalRate == 0 && base > 0 && base + adjustment <= 0) return 0;
    return night.nightlyRate.truncateToDouble();
  }

  /// حدّ الخصم الكلي (نظير Kotlin minNetTotal): ريال على الأقل
  /// لكل ليلة موجبة بمقياس أرخص ليلة موجبة.
  double _minNetTotal(List<double> rates) {
    final positive = rates.where((rate) => rate > 0).toList();
    if (positive.isEmpty) return 0;
    final minRate = positive.reduce(math.min);
    return math
        .max(1, (positive.fold<double>(0, (s, r) => s + r) / minRate).ceil())
        .toDouble();
  }

  /// ليالي بلا دفتر (نظير Kotlin fallbackNightRates): سعر الغرفة
  /// لكل يوم فندقي + نصيبه من تعديلات السعر النشطة المجدولة +
  /// الخصم القديم لكل ليلة من يوم بدايته، مقيداً [0, الأساس×100].
  Future<List<double>> _fallbackNightRates(
    Booking booking,
    double roomPrice,
  ) async {
    final base = math.max(0, roomPrice.truncate()).toDouble();
    final adjustments = await _activeAdjustments(booking);
    final checkin = DateTime.tryParse(booking.checkinDate);
    final firstDay = checkin == null
        ? null
        : DateTime.parse(Time.hotelDayKey(now: checkin));
    final discountStartRaw = booking.discountStartDate?.trim() ?? '';
    final discountStartDay = discountStartRaw.length >= 10
        ? discountStartRaw.substring(0, 10)
        : null;
    final legacyPerNight =
        booking.discount > 0 && booking.discountType != 'total'
        ? booking.discount.truncate().toDouble()
        : 0.0;
    final count = math.max(0, booking.calculatedNights);
    return [
      for (var index = 0; index < count; index++)
        () {
          final day = firstDay?.add(Duration(days: index));
          var adjustment = day == null
              ? 0.0
              : _scheduledAdjustmentForDay(adjustments, day);
          if (legacyPerNight > 0 &&
              (discountStartDay == null ||
                  day == null ||
                  Time.dateToString(day).compareTo(discountStartDay) >= 0)) {
            adjustment -= legacyPerNight;
          }
          return (base + adjustment)
              .truncateToDouble()
              .clamp(0, base * 100)
              .toDouble();
        }(),
    ];
  }

  /// تعديلات السعر النشطة باتحاد روابط الأب (booking_local_id |
  /// booking_local_uuid | booking_uuid) — بلا فلتر room_number
  /// (فترة الغرفة القديمة بعد النقل تاريخ محسوب) ولا إسقاط
  /// تخفيض بلا سبب؛ الاستثناء الوحيد legacy_discount.
  Future<List<BookingPriceAdjustment>> _activeAdjustments(
    Booking booking,
  ) async {
    final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
      booking.localUuid,
    );
    final raw =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalId.equals(booking.id) |
                    a.bookingLocalUuid.isIn(uuidCandidates) |
                    a.bookingUuid.isIn(uuidCandidates),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final byUuid = <String, BookingPriceAdjustment>{};
    for (final adj in raw) {
      if (adj.reason == 'legacy_discount') continue;
      byUuid[adj.localUuid] = adj;
    }
    return byUuid.values.toList(growable: false);
  }

  /// نصيب يوم فندقي من تعديلات مجدولة (نظير Kotlin
  /// scheduledAdjustmentForDay): per_night كاملاً داخل النطاق،
  /// وtotal موزعاً على كامل مدة النطاق المعلنة، وtotal بلا نهاية
  /// مرة واحدة في يوم سريانه.
  double _scheduledAdjustmentForDay(
    List<BookingPriceAdjustment> adjustments,
    DateTime day,
  ) {
    var total = 0.0;
    for (final adj in adjustments) {
      if (!adj.isActive || adj.reason == 'legacy_discount') continue;
      final start = _parseHotelDay(adj.effectiveHotelDay);
      if (start == null) continue;
      final end = _parseHotelDay(adj.endHotelDay);
      if (day.isBefore(start) || (end != null && day.isAfter(end))) {
        continue;
      }
      final magnitude = adj.amount.abs().truncate().toDouble();
      if (magnitude <= 0) continue;
      final signed = adj.adjustmentType == 0 ? -magnitude : magnitude;
      final mode =
          (adj.adjustmentMode == null || adj.adjustmentMode!.trim().isEmpty)
          ? 'per_night'
          : adj.adjustmentMode!;
      if (mode == 'total') {
        if (end == null) {
          if (day == start) total += signed;
        } else {
          final span = math.max(1, end.difference(start).inDays + 1);
          final index = day.difference(start).inDays;
          final basePart = magnitude.toInt() ~/ span;
          final remainder = magnitude.toInt() % span;
          final share = basePart + (index < remainder ? 1 : 0);
          total += signed < 0 ? -share : share;
        }
      } else {
        total += signed;
      }
    }
    return total;
  }

  DateTime? _parseHotelDay(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.length < 10) return null;
    return DateTime.tryParse(trimmed.substring(0, 10));
  }

  /// تحديث حالات الغرف بناءً على الحجوزات النشطة
  Future<List<String>> _updateRoomStatusesFromBookings(String fixId) async {
    final changes = <String>[];
    try {
      final allBookings = await (db.select(
        db.bookings,
      )..where((b) => b.deletedAt.isNull())).get();

      // اليوم الفندقي الحالي (14:01 Asia/Aden) لا اليوم التقويمي:
      // تشغيل الإصلاح قبل 14:01 كان يحرّر غرفة خروجها اليوم التقويمي
      // وهي ما تزال ضمن اليوم الفندقي السابق حتى 14:00:59، أو يشغل
      // غرفة دخولها مجدول اليوم بعد 14:01. المفتاح المخزّن يغلب،
      // وبدونه يُشتق من وقت الدخول/الخروج بحدّ 14:01، والخروج
      // الفارغ يعني إقامة مفتوحة (نظير Kotlin 7a886f6).
      final todayHotelDay = HotelTimeEngine.getHotelDayKey();

      final activeBookings = allBookings.where((b) {
        if (!StatusUtils.isActiveBooking(b.status)) return false;
        if (b.actualCheckout != null && b.actualCheckout!.trim().isNotEmpty) {
          return false;
        }
        final checkinDay = HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: b.hotelDayCheckin,
          date: b.checkinDate,
        );
        if (checkinDay != null && checkinDay.compareTo(todayHotelDay) > 0) {
          return false;
        }
        final checkoutDay = HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: b.hotelDayCheckout,
          date: b.checkoutDate ?? '',
        );
        return checkoutDay == null || checkoutDay.compareTo(todayHotelDay) > 0;
      }).toList();
      final occupiedRooms = activeBookings.map((b) => b.roomNumber).toSet();
      final rooms = await (db.select(
        db.rooms,
      )..where((r) => r.deletedAt.isNull())).get();
      final updates = <_RoomStatusUpdate>[];
      for (final room in rooms) {
        // الصيانة حالة يدوية لا تمسّها إعادة الاشتقاق (نظير Kotlin:
        // الاستبعاد من تحديثَي المشغولة والشاغرة معاً).
        if (StatusUtils.isUnderMaintenance(room.status)) continue;
        final shouldBeOccupied = occupiedRooms.contains(room.roomNumber);
        final currentlyOccupied = StatusUtils.isRoomOccupied(room.status);
        if (shouldBeOccupied != currentlyOccupied) {
          final newStatus = StatusUtils.roomStatusForOccupancy(
            shouldBeOccupied,
          );
          await _logChange(
            fixId: fixId,
            targetTable: 'rooms',
            targetRecordId: room.id,
            fieldName: 'status',
            oldValue: room.status,
            newValue: newStatus,
            reason: 'تحديث الحالة بناءً على الحجوزات النشطة',
            fixType: 'room_status',
          );
          await _logConflict(
            fixId: fixId,
            tableName: 'rooms',
            fixType: 'room_status',
            localUuid: room.localUuid,
            oldData: {'status': room.status},
            newData: {'status': newStatus},
          );
          updates.add(_RoomStatusUpdate(room: room, status: newStatus));
          final changeMsg =
              'إصلاح الغرفة ${room.roomNumber}: تحديث الحالة من \'${room.status}\' إلى \'$newStatus\'';
          changes.add(changeMsg);
          dlog(() => '✏️ $changeMsg');
        }
      }
      if (updates.isNotEmpty) {
        final now = Time.nowEpoch();
        final isoNow = DateTime.now().toUtc().toIso8601String();
        await db.batch((batch) {
          for (final update in updates) {
            batch.update(
              db.rooms,
              RoomsCompanion(
                status: Value(update.status),
                updatedAt: Value(now),
                // حالة مشتقة من الحجوزات — بلا lastModified/رفع.
                updatedAtIso: Value(isoNow),
              ),
              where: (tbl) => tbl.id.equals(update.room.id),
            );
          }
        });
      }
    } catch (e) {
      dlog(() => '⚠️ خطأ في تحديث حالات الغرف: $e');
    }
    return changes;
  }

  Future<_BookingStructuresResult> _rebuildBookingStructures(
    DateTime restoreMoment,
  ) async {
    final context = await _prepareRebuildContext(restoreMoment);

    if (context.bookings.isEmpty) {
      return _handleEmptyBookings();
    }

    final nightsResult = await _rebuildBookingNights(context);
    final ledgerResult = await _rebuildHotelDayLedger(context, nightsResult);
    final roomsResult = await _updateRoomsLastOccupied(context, nightsResult);

    return _combineResults(nightsResult, ledgerResult, roomsResult);
  }

  Future<_RebuildContext> _prepareRebuildContext(DateTime restoreMoment) async {
    final bookings = await (db.select(
      db.bookings,
    )..where((b) => b.deletedAt.isNull())).get();

    final rooms = await (db.select(
      db.rooms,
    )..where((r) => r.deletedAt.isNull())).get();

    final roomsByNumber = <String, Room>{
      for (final room in rooms) room.roomNumber: room,
    };

    final int totalRooms = math.max(rooms.length, 1);

    // ✅ أداء + هوية: تحميل واحد بدل استعلام لكل حجز.
    // - دفعات الغرف مجمعة بمفتاح ملكيتها (UUID الحجز، أو الرقم
    //   المحلي للصفوف القديمة بلا UUID موثوق — نفس عقد المطابق).
    // - هوية الليالي القائمة (bookingLocalId|hotelDayKey → localUuid)
    //   كي تحفظ إعادة البناء localUuid الموجود بدل توليد بديل حتمي
    //   يكسر أي مرجع خارجي للّيلة.
    final paymentRows =
        await (db.select(db.payments)
              ..where((pay) => pay.deletedAt.isNull())
              ..where((pay) => pay.isPendingBalance.equals(false))
              ..where(
                (pay) =>
                    pay.revenueType.equals('room') |
                    pay.revenueType.equals('') |
                    pay.revenueType.isNull(),
              ))
            .get();
    final paymentsByBookingUuid = <String, List<Payment>>{};
    final legacyPaymentsByBookingId = <int, List<Payment>>{};
    for (final payment in paymentRows) {
      final uuid = BookingPaymentMatcher.normalizeUuid(
        payment.bookingUuidCache,
      );
      if (uuid.isNotEmpty) {
        paymentsByBookingUuid.putIfAbsent(uuid, () => []).add(payment);
      } else if (payment.bookingLocalId != null) {
        legacyPaymentsByBookingId
            .putIfAbsent(payment.bookingLocalId!, () => [])
            .add(payment);
      }
    }
    final existingNights = await db.select(db.bookingNights).get();
    final nightUuidByBookingDay = <String, String>{
      for (final night in existingNights)
        if (night.localUuid.isNotEmpty)
          '${night.bookingLocalId}|${night.hotelDayKey}': night.localUuid,
    };

    return _RebuildContext(
      bookings: bookings,
      rooms: rooms,
      roomsByNumber: roomsByNumber,
      totalRooms: totalRooms,
      restoreMoment: restoreMoment,
      paymentsByBookingUuid: paymentsByBookingUuid,
      legacyPaymentsByBookingId: legacyPaymentsByBookingId,
      nightUuidByBookingDay: nightUuidByBookingDay,
    );
  }

  Future<_BookingStructuresResult> _handleEmptyBookings() async {
    await db.delete(db.bookingNights).go();
    await db.delete(db.hotelDayLedger).go();
    return const _BookingStructuresResult(
      changes: [],
      paymentsProcessed: 0,
      roomsTouched: 0,
      bookingNightCount: 0,
      ledgerEntryCount: 0,
    );
  }

  Future<_NightsRebuildResult> _rebuildBookingNights(
    _RebuildContext context,
  ) async {
    final Map<String, _LedgerAccumulator> ledger = {};
    final List<BookingNightsCompanion> nightRows = [];
    final Map<int, String> roomLastOccupied = {};
    final List<String> changes = [];
    int bookingNightCount = 0;
    int paymentsProcessed = 0;

    await db.delete(db.bookingNights).go();

    for (final booking in context.bookings) {
      final room = context.roomsByNumber[booking.roomNumber];

      if (room == null) {
        dlog(
          () =>
              '⚠️ تحذير: الغرفة ${booking.roomNumber} غير موجودة للحجز #${booking.id}',
        );
        changes.add(
          'تحذير: حجز #${booking.id} مرتبط بغرفة غير موجودة (${booking.roomNumber})',
        );
        continue;
      }

      final bookingResult = await _processBookingForNights(
        booking: booking,
        room: room,
        restoreMoment: context.restoreMoment,
        ledger: ledger,
        context: context,
      );

      nightRows.addAll(bookingResult.nightRows);
      bookingNightCount += bookingResult.nightCount;
      paymentsProcessed += bookingResult.paymentsCount;

      if (bookingResult.lastOccupiedDay != null) {
        roomLastOccupied[room.id] = bookingResult.lastOccupiedDay!;
      }
    }

    if (nightRows.isNotEmpty) {
      await _insertNightRows(nightRows);
    }

    await _processExpenses(context, ledger);

    return _NightsRebuildResult(
      ledger: ledger,
      nightRows: nightRows,
      roomLastOccupied: roomLastOccupied,
      changes: changes,
      bookingNightCount: bookingNightCount,
      paymentsProcessed: paymentsProcessed,
    );
  }

  /// إدراج الليالي المعاد بناؤها بصفوف متعددة في عبارة واحدة —
  /// batch drift صف-بصف كان يكلف ~1.8s لكل 42 ألف ليلة. 40 صفاً ×
  /// 23 عموداً = 920 متغيراً، دون حد SQLite (999).
  Future<void> _insertNightRows(List<BookingNightsCompanion> rows) async {
    const columns =
        'local_uuid, created_at, updated_at, last_modified, '
        'created_at_iso, updated_at_iso, created_at_epoch, '
        'last_modified_epoch, version, origin, booking_local_id, '
        'booking_uuid_cache, hotel_day_key, night_start, night_end, '
        'nightly_rate, base_rate, adjustment, final_rate, '
        'applied_adjustment_uuid, applied_adjustments_json, sequence, '
        'is_processed_by_auto_fix';
    const rowPlaceholders = '(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)';
    const chunkSize = 40;
    for (var i = 0; i < rows.length; i += chunkSize) {
      final chunk = rows.sublist(
        i,
        i + chunkSize < rows.length ? i + chunkSize : rows.length,
      );
      final variables = <Object?>[];
      for (final row in chunk) {
        variables.addAll([
          row.localUuid.value,
          row.createdAt.value,
          row.updatedAt.value,
          row.lastModified.value,
          row.createdAtIso.value,
          row.updatedAtIso.value,
          row.createdAtEpoch.value,
          row.lastModifiedEpoch.value,
          row.version.value,
          row.origin.value,
          row.bookingLocalId.value,
          row.bookingUuidCache.value,
          row.hotelDayKey.value,
          row.nightStart.value,
          row.nightEnd.value,
          row.nightlyRate.value,
          row.baseRate.value,
          row.adjustment.value,
          row.finalRate.value,
          row.appliedAdjustmentUuid.value,
          row.appliedAdjustmentsJson.value,
          row.sequence.value,
          // ignore: prefer_if_elements_to_conditional_expressions
          row.isProcessedByAutoFix.value ? 1 : 0,
        ]);
      }
      await db.customStatement(
        'INSERT INTO booking_nights ($columns) VALUES '
        '${List.filled(chunk.length, rowPlaceholders).join(',')}',
        variables,
      );
    }
  }

  Future<_BookingProcessingResult> _processBookingForNights({
    required Booking booking,
    required Room room,
    required DateTime restoreMoment,
    required Map<String, _LedgerAccumulator> ledger,
    required _RebuildContext context,
  }) async {
    final calcService = EnhancedBookingCalculationService(db);
    final calculation = await calcService.calculateForBooking(
      booking,
      now: restoreMoment,
    );
    final breakdown = calculation.breakdown;

    final List<BookingNightsCompanion> nightRows = [];
    int sequence = 0;
    // طابع واحد للحجز كله — كان يُولَّد لكل ليلة (آلاف النداءات).
    final int rowEpoch = Time.nowEpoch();
    final String rowIso = DateTime.now().toUtc().toIso8601String();

    for (final night in breakdown) {
      sequence++;
      final appliedJson = night.appliedAdjustments.isEmpty
          ? null
          : jsonEncode(
              night.appliedAdjustments.map((a) => a.toJson()).toList(),
            );
      final appliedUuid = night.appliedAdjustments.length == 1
          ? night.appliedAdjustments.first.uuid
          : null;

      nightRows.add(
        BookingNightsCompanion(
          localUuid: Value(
            // ✅ حفظ هوية الليلة القائمة لنفس (الحجز، اليوم)؛ الحتمي
            // فقط لليلة جديدة فعلاً.
            context.nightUuidByBookingDay['${booking.id}|'
                    '${night.hotelDayKey}'] ??
                IdGen.bookingNightUuid(
                  bookingUuid: booking.localUuid,
                  hotelDayKey: night.hotelDayKey,
                ),
          ),
          createdAt: Value(rowEpoch),
          updatedAt: Value(rowEpoch),
          lastModified: Value(rowEpoch),
          createdAtIso: Value(rowIso),
          updatedAtIso: Value(rowIso),
          createdAtEpoch: Value(rowEpoch),
          lastModifiedEpoch: Value(rowEpoch),
          version: const Value(1),
          origin: const Value('auto_fix'),
          bookingLocalId: Value(booking.id),
          bookingUuidCache: Value(booking.localUuid),
          hotelDayKey: Value(night.hotelDayKey),
          nightStart: Value(night.nightStart.toIso8601String()),
          nightEnd: Value(night.nightEnd.toIso8601String()),
          nightlyRate: Value(night.finalRate.toDouble()),
          baseRate: Value(night.baseRate.toDouble()),
          adjustment: Value(night.adjustmentAmount.toDouble()),
          finalRate: Value(night.finalRate.toDouble()),
          appliedAdjustmentUuid: Value(appliedUuid),
          appliedAdjustmentsJson: Value(appliedJson),
          sequence: Value(sequence),
          isProcessedByAutoFix: const Value(true),
        ),
      );

      final accumulator = ledger.putIfAbsent(
        night.hotelDayKey,
        _LedgerAccumulator.new,
      );
      accumulator.totalIncome += night.finalRate;
      accumulator.bookingsProcessed += 1;
      if (calculation.bookingActive) {
        accumulator.occupiedRooms.add(booking.roomNumber);
      }
    }

    final int totalNights = math.max(breakdown.length, 1);
    final double totalDue = calculation.financialSummary.totalDue.toDouble();

    final paymentRows = <Payment>[
      ...?context.paymentsByBookingUuid[BookingPaymentMatcher.normalizeUuid(
        booking.localUuid,
      )],
      ...?context.legacyPaymentsByBookingId[booking.id],
    ];
    double totalPaid = 0;
    for (final payment in paymentRows) {
      totalPaid += payment.amount;
      final String key =
          payment.hotelDayKey ??
          _hotelDayKey(_parseDate(payment.paymentDate) ?? restoreMoment);
      final accumulator = ledger.putIfAbsent(key, _LedgerAccumulator.new);
      accumulator.paymentsProcessed += 1;
      accumulator.paymentsTotal += payment.amount;
    }

    // ✅ (مطابقة بيانات المزامنة 2026-11-29 — عقد فرع الأداء)
    // لا قصّ للرصيد الدائن: المتبقي السالب رصيد
    // دائن للنزيل ويُكتب كما هو — نفس ثابت المحرك
    // الموحد remaining = due − paid.
    final double remaining = totalDue - totalPaid;

    final bool isFullyPaid = remaining <= 0;
    final bool isOverdue =
        calculation.bookingActive &&
        calculation.checkout.isBefore(restoreMoment) &&
        breakdown.isNotEmpty;
    final bool needsReview = isOverdue || remaining > 0;

    final pendingAccumulator = ledger.putIfAbsent(
      calculation.hotelDayCheckout,
      _LedgerAccumulator.new,
    );
    if (remaining > 0) {
      pendingAccumulator.pendingBalance += remaining;
      pendingAccumulator.debtsProcessed += 1;
    }

    final int stamp = Time.nowEpoch();
    final String stampIso = DateTime.now().toUtc().toIso8601String();
    await (db.update(
      db.bookings,
    )..where((tbl) => tbl.id.equals(booking.id))).write(
      BookingsCompanion(
        calculatedNights: Value(totalNights),
        expectedNights: Value(totalNights),
        totalNightsCached: Value(totalNights),
        stayDurationIso: Value(calculation.stayDurationIso),
        lastNightEpoch: Value(calculation.lastNightEpoch),
        isOverdue: Value(isOverdue),
        needsCheckoutReview: Value(needsReview),
        totalDueCached: Value(totalDue),
        totalPaidCached: Value(totalPaid),
        remainingBalanceCached: Value(remaining),
        isFullyPaid: Value(isFullyPaid),
        hotelDayCheckin: Value(calculation.hotelDayCheckin),
        hotelDayCheckout: Value(calculation.hotelDayCheckout),
        updatedAt: Value(stamp),
        // ✅ حقول مشتقة فقط — لا lastModified (كان يرتفع ثانية فيبدو
        // الحجز معدّلاً من المستخدم ويُرفع صدىً لبقية الأجهزة).
        updatedAtIso: Value(stampIso),
      ),
    );

    return _BookingProcessingResult(
      nightRows: nightRows,
      nightCount: breakdown.length,
      paymentsCount: paymentRows.length,
      lastOccupiedDay: breakdown.isNotEmpty ? breakdown.last.hotelDayKey : null,
    );
  }

  Future<void> _processExpenses(
    _RebuildContext context,
    Map<String, _LedgerAccumulator> ledger,
  ) async {
    final expenses = await (db.select(
      db.expenses,
    )..where((e) => e.deletedAt.isNull())).get();
    for (final expense in expenses) {
      final String key =
          expense.hotelDayKey ??
          _hotelDayKey(_parseDate(expense.date) ?? context.restoreMoment);
      final accumulator = ledger.putIfAbsent(key, _LedgerAccumulator.new);
      accumulator.totalExpenses += expense.amount;
      accumulator.expensesProcessed += 1;
    }
  }

  Future<_LedgerRebuildResult> _rebuildHotelDayLedger(
    _RebuildContext context,
    _NightsRebuildResult nightsResult,
  ) async {
    await db.delete(db.hotelDayLedger).go();

    final List<HotelDayLedgerCompanion> ledgerRows = [];
    nightsResult.ledger.forEach((key, accumulator) {
      final int stamp = Time.nowEpoch();
      final String stampIso = DateTime.now().toUtc().toIso8601String();
      final double occupancy = accumulator.occupiedRooms.isEmpty
          ? 0
          : accumulator.occupiedRooms.length / context.totalRooms;
      ledgerRows.add(
        HotelDayLedgerCompanion(
          localUuid: Value(IdGen.uuid()),
          createdAt: Value(stamp),
          updatedAt: Value(stamp),
          lastModified: Value(stamp),
          createdAtIso: Value(stampIso),
          updatedAtIso: Value(stampIso),
          createdAtEpoch: Value(stamp),
          lastModifiedEpoch: Value(stamp),
          version: const Value(1),
          origin: const Value('auto_fix'),
          hotelDayKey: Value(key),
          totalIncome: Value(accumulator.totalIncome),
          totalExpenses: Value(accumulator.totalExpenses),
          pendingBalances: Value(accumulator.pendingBalance),
          occupancyRate: Value(
            double.parse(occupancy.clamp(0, 1).toStringAsFixed(4)),
          ),
          bookingsProcessed: Value(accumulator.bookingsProcessed),
          paymentsProcessed: Value(accumulator.paymentsProcessed),
          debtsProcessed: Value(accumulator.debtsProcessed),
          expensesProcessed: Value(accumulator.expensesProcessed),
          status: Value(
            (accumulator.totalIncome > 0 || accumulator.totalExpenses > 0)
                ? 'finalized'
                : 'draft',
          ),
        ),
      );
    });

    if (ledgerRows.isNotEmpty) {
      await db.batch((batch) {
        for (final row in ledgerRows) {
          batch.insert(
            db.hotelDayLedger,
            row,
          );
        }
      });
    }

    return _LedgerRebuildResult(ledgerEntryCount: ledgerRows.length);
  }

  Future<_RoomsUpdateResult> _updateRoomsLastOccupied(
    _RebuildContext context,
    _NightsRebuildResult nightsResult,
  ) async {
    if (nightsResult.roomLastOccupied.isEmpty) {
      return const _RoomsUpdateResult(roomsTouched: 0);
    }

    final int stamp = Time.nowEpoch();
    final String stampIso = DateTime.now().toUtc().toIso8601String();
    await db.batch((batch) {
      nightsResult.roomLastOccupied.forEach((roomId, hotelDayKey) {
        batch.update(
          db.rooms,
          RoomsCompanion(
            lastOccupiedHotelDay: Value(hotelDayKey),
            updatedAt: Value(stamp),
            // مشتق — بلا lastModified.
            updatedAtIso: Value(stampIso),
          ),
          where: (tbl) => tbl.id.equals(roomId),
        );
      });
    });

    return _RoomsUpdateResult(
      roomsTouched: nightsResult.roomLastOccupied.length,
    );
  }

  _BookingStructuresResult _combineResults(
    _NightsRebuildResult nightsResult,
    _LedgerRebuildResult ledgerResult,
    _RoomsUpdateResult roomsResult,
  ) {
    final List<String> changeLog = [...nightsResult.changes];
    if (nightsResult.bookingNightCount > 0) {
      changeLog.add(
        '🔁 إعادة بناء جدول الليالي: ${nightsResult.bookingNightCount} سجل',
      );
    }
    if (ledgerResult.ledgerEntryCount > 0) {
      changeLog.add(
        '📊 تحديث دفتر HotelDayLedger: ${ledgerResult.ledgerEntryCount} يوم',
      );
    }
    if (nightsResult.paymentsProcessed > 0) {
      changeLog.add(
        '💰 تحديث مؤشرات المدفوعات: معالجة ${nightsResult.paymentsProcessed} دفعة',
      );
    }

    return _BookingStructuresResult(
      changes: changeLog,
      paymentsProcessed: nightsResult.paymentsProcessed,
      roomsTouched: roomsResult.roomsTouched,
      bookingNightCount: nightsResult.bookingNightCount,
      ledgerEntryCount: ledgerResult.ledgerEntryCount,
    );
  }

  DateTime? _parseDate(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    try {
      return DateTime.parse(raw);
    } catch (_) {
      return null;
    }
  }

  // ignore: unused_element
  List<_NightSegment> _buildNightSegments(
    DateTime checkin,
    DateTime checkout, {
    int cutoffHour = 14,
  }) {
    final segments = <_NightSegment>[];

    final checkinDate = DateTime(checkin.year, checkin.month, checkin.day);
    final checkoutDate = DateTime(checkout.year, checkout.month, checkout.day);
    int days = checkoutDate.difference(checkinDate).inDays;

    if (days == 0) {
      days = 1;
    }

    if (checkout.hour > cutoffHour ||
        (checkout.hour == cutoffHour && checkout.minute > 0) ||
        (checkout.hour == cutoffHour &&
            checkout.minute == 0 &&
            checkout.second > 0)) {
      days += 1;
    }

    for (int i = 0; i < days; i++) {
      final dayDate = checkinDate.add(Duration(days: i));
      final dayKey = Time.dateToString(dayDate);
      final segStart = i == 0 ? checkin : dayDate;
      final nextDay = dayDate.add(const Duration(days: 1));
      final segEnd = i == days - 1
          ? (checkout.isAfter(segStart)
                ? checkout
                : segStart.add(const Duration(minutes: 1)))
          : nextDay;

      segments.add(
        _NightSegment(hotelDayKey: dayKey, start: segStart, end: segEnd),
      );
    }

    if (segments.isEmpty) {
      final fallbackEnd = checkin.add(const Duration(hours: 12));
      segments.add(
        _NightSegment(
          hotelDayKey: _hotelDayKey(checkin),
          start: checkin,
          end: fallbackEnd,
        ),
      );
    }

    return segments;
  }

  String _hotelDayKey(DateTime value) =>
      Time.dateToString(DateTime(value.year, value.month, value.day));

  /// تسجيل التغيير في جدول RestoreFixLog
  Future<void> _logChange({
    required String fixId,
    required String targetTable,
    required int targetRecordId,
    required String fieldName,
    required String oldValue,
    required String newValue,
    required String reason,
    required String fixType,
  }) async {
    final logId = IdGen.uuid();
    await db
        .into(db.restoreFixLog)
        .insert(
          RestoreFixLogCompanion(
            fixId: Value(logId),
            executedAt: Value(Time.nowEpoch()),
            targetTable: Value(targetTable),
            targetRecordId: Value(targetRecordId),
            fieldName: Value(fieldName),
            oldValue: Value(oldValue),
            newValue: Value(newValue),
            reason: Value(reason),
            fixType: Value(fixType),
          ),
        );
  }

  Future<void> _ensureConflictLogTable() async {
    if (_conflictTableReady) {
      return;
    }
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS restore_conflict_log (id INTEGER PRIMARY KEY AUTOINCREMENT, fix_id TEXT, fix_type TEXT, table_name TEXT, local_uuid TEXT, old_data TEXT, new_data TEXT, occurred_at INTEGER)',
    );
    _conflictTableReady = true;
  }

  Future<void> _logConflict({
    required String fixId,
    required String tableName,
    required String fixType,
    required Map<String, dynamic> oldData,
    required Map<String, dynamic> newData,
    String? localUuid,
  }) async {
    await _ensureConflictLogTable();
    // طوابع بالثواني كبقية كتابات RestoreFix (Time.nowEpoch) —
    // التحويل لميلي كان يجعل occurred_at بوحدة مخالفة لكل سجل آخر.
    await db.customStatement(
      'INSERT INTO restore_conflict_log (fix_id, fix_type, table_name, local_uuid, old_data, new_data, occurred_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        fixId,
        fixType,
        tableName,
        localUuid,
        jsonEncode(oldData),
        jsonEncode(newData),
        Time.nowEpoch(),
      ],
    );
  }

  /// استعادة البيانات من اللقطة الاحتياطية
  Future<void> _restoreFromSnapshot(String snapshotPath) async {
    try {
      final file = File(snapshotPath);
      if (!file.existsSync()) {
        throw RestoreValidationException(
          'ملف اللقطة الاحتياطية غير موجود: $snapshotPath',
        );
      }

      final jsonString = await file.readAsString();
      final snapshotData = jsonDecode(jsonString) as Map<String, dynamic>;

      _validateSnapshotData(snapshotData);

      await db.transaction(() async {
        // مسح الجداول المتأثرة (احذف children أولًا لتفادي كسر قيود FK)
        await db.delete(db.payments).go();
        await db.delete(db.debts).go();
        await db.delete(db.bookingNights).go();
        await db.delete(db.hotelDayLedger).go();
        await db.delete(db.bookings).go();
        await db.delete(db.rooms).go();

        // استعادة البيانات (أدخل parents أولًا ثم children)
        if (snapshotData.containsKey('rooms')) {
          await roomsDao.importFromJson(
            List<Map<String, dynamic>>.from(snapshotData['rooms'] as List),
          );
        }
        if (snapshotData.containsKey('bookings')) {
          await bookingsDao.importFromJson(
            List<Map<String, dynamic>>.from(snapshotData['bookings'] as List),
          );
        }
        if (snapshotData.containsKey('payments')) {
          await paymentsDao.importFromJson(
            List<Map<String, dynamic>>.from(snapshotData['payments'] as List),
          );
        }
        if (snapshotData.containsKey('debts')) {
          await debtsDao.importFromJson(
            List<Map<String, dynamic>>.from(snapshotData['debts'] as List),
          );
        }

        // إعادة بناء الجداول المشتقة لضمان الاتساق
        await _rebuildBookingStructures(DateTime.now());
      });
    } catch (e) {
      dlog(() => '❌ فشل في استعادة اللقطة الاحتياطية: $e');
      rethrow;
    }
  }

  /// التحقق من صحة بيانات النسخة الاحتياطية قبل الاستعادة
  void _validateSnapshotData(Map<String, dynamic> data) {
    final requiredTables = ['bookings', 'rooms', 'payments'];
    for (final table in requiredTables) {
      if (!data.containsKey(table)) {
        throw RestoreValidationException(
          'جدول $table مفقود من النسخة الاحتياطية',
        );
      }

      if (data[table] is! List) {
        throw RestoreValidationException(
          'بيانات جدول $table غير صحيحة (يجب أن تكون قائمة)',
        );
      }
    }

    if (data.containsKey('metadata')) {
      final metadata = data['metadata'];
      if (metadata is! Map) {
        throw RestoreValidationException('بيانات metadata غير صحيحة');
      }
      if (!metadata.containsKey('timestamp')) {
        throw RestoreValidationException('timestamp مفقود من metadata');
      }
    }
  }

  /// حذف ملف اللقطة الاحتياطية
  Future<void> _deleteSnapshot(String filePath) async {
    try {
      final file = File(filePath);
      if (file.existsSync()) {
        await file.delete();
        dlog(() => '🗑️ تم حذف اللقطة الاحتياطية: $filePath');
      }
    } catch (e) {
      dlog(() => '⚠️ تحذير: لا يمكن حذف اللقطة الاحتياطية: $e');
    }
  }

  /// الحصول على سجلات الإصلاح
  Future<List<RestoreFixLogData>> getFixLogs({
    String? fixId,
    int? limit,
  }) async {
    final query = db.select(db.restoreFixLog);

    if (fixId != null) {
      query.where((log) => log.fixId.equals(fixId));
    }

    query.orderBy([
      (log) =>
          OrderingTerm(expression: log.executedAt, mode: OrderingMode.desc),
    ]);

    if (limit != null) {
      query.limit(limit);
    }

    return query.get();
  }

  /// تصدير سجلات الإصلاح كـ JSON
  Future<Map<String, dynamic>> exportFixLogsAsJson({String? fixId}) async {
    final logs = await getFixLogs(fixId: fixId);

    return {
      'fix_id': fixId ?? 'all',
      'exported_at': DateTime.now().toIso8601String(),
      'total_logs': logs.length,
      'logs': logs
          .map(
            (log) => {
              'id': log.id,
              'fix_id': log.fixId,
              'executed_at': log.executedAt,
              'executed_at_iso': DateTime.fromMillisecondsSinceEpoch(
                log.executedAt * 1000,
              ).toIso8601String(),
              'target_table': log.targetTable,
              'target_record_id': log.targetRecordId,
              'field_name': log.fieldName,
              'old_value': log.oldValue,
              'new_value': log.newValue,
              'reason': log.reason,
              'fix_type': log.fixType,
            },
          )
          .toList(),
    };
  }
}

class _BookingStructuresResult {
  const _BookingStructuresResult({
    required this.changes,
    required this.paymentsProcessed,
    required this.roomsTouched,
    required this.bookingNightCount,
    required this.ledgerEntryCount,
  });

  final List<String> changes;
  final int paymentsProcessed;
  final int roomsTouched;
  final int bookingNightCount;
  final int ledgerEntryCount;
}

class _LedgerAccumulator {
  double totalIncome = 0;
  double totalExpenses = 0;
  double pendingBalance = 0;
  double paymentsTotal = 0;
  int bookingsProcessed = 0;
  int paymentsProcessed = 0;
  int debtsProcessed = 0;
  int expensesProcessed = 0;
  final Set<String> occupiedRooms = <String>{};
}

class _NightSegment {
  const _NightSegment({
    required this.hotelDayKey,
    required this.start,
    required this.end,
  });

  final String hotelDayKey;
  final DateTime start;
  final DateTime end;
}

class _RoomStatusUpdate {
  _RoomStatusUpdate({required this.room, required this.status});

  final Room room;
  final String status;
}

class _RebuildContext {
  const _RebuildContext({
    required this.bookings,
    required this.rooms,
    required this.roomsByNumber,
    required this.totalRooms,
    required this.restoreMoment,
    required this.paymentsByBookingUuid,
    required this.legacyPaymentsByBookingId,
    required this.nightUuidByBookingDay,
  });

  final List<Booking> bookings;
  final List<Room> rooms;
  final Map<String, Room> roomsByNumber;
  final int totalRooms;
  final DateTime restoreMoment;
  final Map<String, List<Payment>> paymentsByBookingUuid;
  final Map<int, List<Payment>> legacyPaymentsByBookingId;
  final Map<String, String> nightUuidByBookingDay;
}

class _NightsRebuildResult {
  const _NightsRebuildResult({
    required this.ledger,
    required this.nightRows,
    required this.roomLastOccupied,
    required this.changes,
    required this.bookingNightCount,
    required this.paymentsProcessed,
  });

  final Map<String, _LedgerAccumulator> ledger;
  final List<BookingNightsCompanion> nightRows;
  final Map<int, String> roomLastOccupied;
  final List<String> changes;
  final int bookingNightCount;
  final int paymentsProcessed;
}

class _LedgerRebuildResult {
  const _LedgerRebuildResult({required this.ledgerEntryCount});

  final int ledgerEntryCount;
}

class _RoomsUpdateResult {
  const _RoomsUpdateResult({required this.roomsTouched});

  final int roomsTouched;
}

class _BookingProcessingResult {
  const _BookingProcessingResult({
    required this.nightRows,
    required this.nightCount,
    required this.paymentsCount,
    required this.lastOccupiedDay,
  });

  final List<BookingNightsCompanion> nightRows;
  final int nightCount;
  final int paymentsCount;
  final String? lastOccupiedDay;
}
