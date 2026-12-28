import 'dart:async';

import 'package:drift/drift.dart' as d;
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/booking_payment_matcher.dart';
import '../../utils/debug_log.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/safe_prefs.dart';
import '../../utils/time.dart';
import '../auth_local_store.dart';
import '../auto_backup_manager.dart';
import '../booking_derived_fields_service.dart';
import '../crashlytics_service.dart';
import '../daos/outbox_dao.dart';
import '../daos/payments_dao.dart';
import '../local_db.dart';
import '../payment_session_context.dart';
import '../payment_void_service.dart';
import '../telegram/telegram_notification_service.dart';
import '../telegram/whatsapp_notification_service.dart';

class LatestRoomReceipt {
  const LatestRoomReceipt({
    required this.roomNumber,
    required this.amount,
    required this.paymentDate,
    this.hotelDayKey,
  });

  factory LatestRoomReceipt.fromRow(Map<String, dynamic> row) {
    return LatestRoomReceipt(
      roomNumber: row['room_number']?.toString() ?? '',
      amount: (row['amount'] as num?)?.toDouble() ?? 0,
      paymentDate: row['payment_date']?.toString() ?? '',
      hotelDayKey: row['hotel_day_key']?.toString(),
    );
  }

  final String roomNumber;
  final double amount;
  final String paymentDate;

  /// المفتاح المخزّن — يغلب التاريخ عند عرض اليوم الفندقي.
  final String? hotelDayKey;
}

/// ملخّص استلامات هوية مستخدم واحدة بحسب اليوم الفندقي — سطر واحد
/// في بطاقة «استلامات المستخدمين الآخرين بحسب اليوم الفندقي».
class PaymentUserHotelDaySummary {
  const PaymentUserHotelDaySummary({
    required this.userId,
    required this.userName,
    required this.totalAmount,
    required this.paymentCount,
  });

  factory PaymentUserHotelDaySummary.fromRow(Map<String, dynamic> row) {
    return PaymentUserHotelDaySummary(
      userId: (row['user_id'] as num?)?.toInt() ?? 0,
      userName: row['user_name']?.toString() ?? 'مستخدم غير معروف',
      totalAmount: (row['total_amount'] as num?)?.toDouble() ?? 0,
      paymentCount: (row['payment_count'] as num?)?.toInt() ?? 0,
    );
  }

  final int userId;
  final String userName;
  final double totalAmount;
  final int paymentCount;
}

/// ✅ (من فرع الأداء) ملخّص استلامات هوية مستخدم واحدة بحسب اليوم
/// الفندقي — يستخدمه مسار إيصالات الورديات السحابي.
class PaymentShiftSummary {
  const PaymentShiftSummary({
    required this.userId,
    required this.userName,
    required this.totalAmount,
    required this.paymentCount,
  });

  factory PaymentShiftSummary.fromRow(Map<String, dynamic> row) {
    return PaymentShiftSummary(
      userId: (row['user_id'] as num?)?.toInt() ?? 0,
      userName: row['user_name']?.toString() ?? 'مستخدم غير معروف',
      totalAmount: (row['total_amount'] as num?)?.toDouble() ?? 0,
      paymentCount: (row['payment_count'] as num?)?.toInt() ?? 0,
    );
  }

  final int userId;
  final String userName;
  final double totalAmount;
  final int paymentCount;
}

class PaymentsRepository {
  PaymentsRepository(this.db) {
    outbox = OutboxDao(db);
    dao = PaymentsDao(db, outbox);
    derivedFields = BookingDerivedFieldsService(db);
  }
  final AppDatabase db;
  late final OutboxDao outbox;
  late final PaymentsDao dao;
  late final BookingDerivedFieldsService derivedFields;

  /// مدفوعات اليوم/العجز المحسوبة فقط: الملغاة وعلامات إلغائها خارجة،
  /// ورد مغادرة حجزه عاد نشطًا بلا مغادرة فعلية خارج حتى لو لم يصل
  /// تحديث `is_voided` بعد. رد المغادرة الصحيحة يبقى محسوبًا.
  String _countedTodayPaymentPredicate() =>
      'deleted_at IS NULL AND is_voided = 0 '
      'AND COALESCE(voided_at, 0) = 0 '
      "AND TRIM(COALESCE(void_reason, '')) = '' "
      'AND is_pending_balance = 0 '
      'AND NOT ( '
      "TRIM(COALESCE(reference_number, '')) LIKE 'CHECKOUT_REFUND%' "
      'AND EXISTS ( '
      'SELECT 1 FROM bookings b '
      'WHERE b.deleted_at IS NULL '
      "AND TRIM(COALESCE(b.actual_checkout, '')) = '' "
      'AND ( '
      "(TRIM(COALESCE(payments.booking_uuid_cache, '')) <> '' "
      // نظير Worker 85cbd466: مطابقة UUID مُطبَّعة (حالة/شرطات)
      // لا تامة، فلا يفلت ردّ مغادرة ملغاة بصيغة مختلفة.
      "AND LOWER(REPLACE(b.local_uuid, '-', '')) = "
      "LOWER(REPLACE(payments.booking_uuid_cache, '-', ''))) "
      "OR (TRIM(COALESCE(payments.booking_uuid_cache, '')) = '' "
      'AND b.id = payments.booking_local_id) '
      ')'
      ')'
      ') ';

  /// ✅ (من فرع الأداء) أحدث دفعة فعلية لكل مستخدم ضمن اليوم الفندقي
  /// المحدد — التجميع في SQLite حتى لا تُحمّل جميع صفوف المدفوعات
  /// إلى Dart. لا نشترط وجود جلسة: الدفعات القديمة/المستعادة من نسخ
  /// احتياطية التي فقدت received_session_uuid تُحسب ضمن مستلمها.
  Stream<List<PaymentShiftSummary>> watchPaymentShiftSummaries(
    String hotelDayKey, {
    int? excludedUserId,
    String? excludedUserName,
    String? excludedUserCloudId,
  }) {
    final excludedNameFilter = excludedUserName == null
        ? ''
        : "AND COALESCE(NULLIF(TRIM(received_by_name), ''), 'مستخدم غير معروف') != ? ";
    final excludedCloudIdFilter = excludedUserCloudId == null
        ? ''
        : 'AND (received_by_cloud_id IS NULL OR received_by_cloud_id != ?) ';
    return db
        .customSelect(
          'SELECT received_by_user_id AS user_id, '
          "COALESCE(NULLIF(TRIM(received_by_name), ''), 'مستخدم غير معروف') AS user_name, "
          'COALESCE(SUM(amount), 0.0) AS total_amount, '
          'COUNT(*) AS payment_count '
          'FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND (received_by_cloud_id IS NOT NULL OR received_by_name IS NOT NULL) '
          '${excludedUserId == null ? '' : 'AND received_by_user_id != ? '} '
          '$excludedNameFilter'
          '$excludedCloudIdFilter'
          'AND ${_hotelDayPaymentPredicate()} '
          'GROUP BY received_by_user_id, received_by_name '
          'ORDER BY total_amount DESC',
          variables: [
            if (excludedUserId != null) d.Variable.withInt(excludedUserId),
            if (excludedUserName != null)
              d.Variable.withString(excludedUserName),
            if (excludedUserCloudId != null)
              d.Variable.withString(excludedUserCloudId),
            ..._hotelDayPaymentVariables(hotelDayKey),
          ],
          readsFrom: {db.payments, db.bookings},
        )
        .watch()
        .map(
          (rows) => rows
              .map((row) => PaymentShiftSummary.fromRow(row.data))
              .toList(growable: false),
        );
  }

  // ✅ (مطابقة بيانات المزامنة 2026-11-29 — إصلاح SQL من فرع الأداء)
  // طابع UTC منتهٍ بـ Z يُحوّل إلى +3 ساعات (توقيت عدن) قبل
  // المقارنة بحدود 14:01 الجدارية — بدونه كان الـ SQL الساذج يقارن
  // توقيت UTC الخام فيصنّف السجل اليوم السابق — 10 سجلات إنتاج
  // مؤثرة. الطابع الجداري (بلا منطقة) يُقارن كما هو.
  /// تعبير وقت الدفعة بتوقيت جدار الفندق (Asia/Aden): طابع UTC/offset
  /// يُحوّل +3، والجداري كما هو — مصدر واحد لمسند اليوم وللترتيب.
  String _paymentHotelDateTimeExpr() =>
      '(CASE '
      "WHEN TRIM(payment_date) GLOB '*Z' "
      "OR TRIM(payment_date) GLOB '*[+-][0-9][0-9]:[0-9][0-9]' "
      "THEN datetime(replace(TRIM(payment_date), ' ', 'T'), '+3 hours') "
      "ELSE datetime(replace(TRIM(payment_date), ' ', 'T')) END)";

  String _hotelDayPaymentPredicate() =>
      "(hotel_day_key = ? OR ((hotel_day_key IS NULL OR TRIM(hotel_day_key) = '') "
      'AND ((LENGTH(TRIM(payment_date)) <= 10 '
      'AND SUBSTR(TRIM(payment_date), 1, 10) = ?) '
      'OR (LENGTH(TRIM(payment_date)) > 10 '
      'AND ${_paymentHotelDateTimeExpr()} >= datetime(?) '
      'AND ${_paymentHotelDateTimeExpr()} < datetime(?)))))';

  List<d.Variable<Object>> _hotelDayPaymentVariables(String hotelDayKey) => [
    d.Variable.withString(hotelDayKey),
    d.Variable.withString(hotelDayKey),
    d.Variable.withString(Time.hotelDayStartIso(hotelDayKey)),
    d.Variable.withString(Time.hotelDayEndIso(hotelDayKey)),
  ];

  /// أحدث دفعة فعلية لكل غرفة ضمن اليوم الفندقي المحدد، مرتبة بالأحدث أولاً.
  /// تُستثنى الدفعات المحذوفة والملغاة والمعلّقة، وتُراقَب تغييرات payments.
  /// يُرجع صفاً واحداً لكل غرفة بدلاً من تحميل سجل المدفوعات بالكامل إلى الذاكرة.
  Stream<List<LatestRoomReceipt>> watchLatestRoomReceiptsByRoom(
    String hotelDayKey,
  ) {
    return db
        .customSelect(
          'WITH ranked_room_receipts AS ('
          ' SELECT room_number, amount, payment_date, hotel_day_key,'
          ' ${_paymentHotelDateTimeExpr()} AS hotel_dt,'
          ' ROW_NUMBER() OVER ('
          ' PARTITION BY room_number ORDER BY '
          ' ${_paymentHotelDateTimeExpr()} DESC, id DESC'
          ' ) AS room_rank'
          ' FROM payments'
          ' WHERE ${_countedTodayPaymentPredicate()}'
          " AND room_number IS NOT NULL AND TRIM(room_number) <> ''"
          " AND revenue_type = 'room'"
          ' AND ${_hotelDayPaymentPredicate()}'
          ') '
          'SELECT room_number, amount, payment_date, hotel_day_key '
          'FROM ranked_room_receipts WHERE room_rank = 1 '
          'ORDER BY hotel_dt DESC, room_number ASC',
          variables: _hotelDayPaymentVariables(hotelDayKey),
          readsFrom: {db.payments, db.bookings},
        )
        .watch()
        .map(
          (rows) => rows
              .map((row) => LatestRoomReceipt.fromRow(row.data))
              .toList(growable: false),
        );
  }

  /// يحلّ هوية من نفّذ الحذف: مفتاح الجهاز المخزن عند تسجيل الجهاز
  /// (`appwrite_device_id` مع رجوع لـ `device_id`) واسم المستخدم الحالي
  /// (`full_name` ثم `username` من جلسة AuthLocalStore).
  Future<
    ({String? device, String? name, String? userType, List<String> permissions})
  >
  _resolveDeleter() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final device =
          prefs.safeString('appwrite_device_id') ??
          prefs.safeString('device_id');
      final user = await AuthLocalStore().loadCurrentUser();
      final name = (user?['full_name'] ?? user?['name'] ?? user?['username'])
          ?.toString();
      final rawPerms = user?['permissions'];
      final permissions = rawPerms is List
          ? [for (final e in rawPerms) e.toString()]
          : const <String>[];
      return (
        device: device,
        name: name,
        userType: user?['user_type']?.toString(),
        permissions: permissions,
      );
    } catch (_) {
      return (
        device: null,
        name: null,
        userType: null,
        permissions: const <String>[],
      );
    }
  }

  /// إلغاء الدفعة (void): `payments.void` الصريح أو الدور الإداري
  /// أو المدير/`all` — دفاع عميق حتى لو وصل الاستدعاء من مسار لم
  /// تخفِ فيه الواجهة الزر. المفتاح القديم و`payments.delete`
  /// لا يمنحانه.
  bool _canVoid({String? userType, List<String> permissions = const []}) =>
      AuthLocalStore.canVoidPayments(
        userType: userType,
        permissions: permissions,
      );

  Stream<List<Payment>> paymentsByBooking(int bookingLocalId) {
    final bookingStream = (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingLocalId))).watchSingleOrNull();

    return bookingStream.asyncExpand((booking) {
      final q = db.select(db.payments);
      q.where((p) => p.deletedAt.isNull());

      if (booking == null) {
        q.where((p) => p.bookingLocalId.equals(bookingLocalId));
      } else {
        final byLocalId = db.payments.bookingLocalId.equals(bookingLocalId);
        final byUuid = db.payments.bookingUuidCache.isIn(
          BookingPaymentMatcher.uuidCandidates(booking.localUuid),
        );
        q.where((p) => byLocalId | byUuid);
      }

      q.orderBy([(p) => d.OrderingTerm.desc(p.paymentDate)]);
      return q.watch().map(
        (payments) => booking == null
            ? payments
            : payments
                  .where(
                    (payment) =>
                        BookingPaymentMatcher.matches(payment, booking),
                  )
                  .toList(),
      );
    });
  }

  Stream<List<Payment>> watchAll({bool includeDeleted = false}) =>
      dao.watchList(includeDeleted: includeDeleted);
  Stream<Payment?> watchOne(int id) => dao.watchById(id);

  /// مراقبة إجمالي المدفوعات ليوم فندقي محدد عبر SQL SUM() — أداء أفضل
  /// من تحميل جميع صفوف المدفوعات (38 عمود لكل صف) ثم جمعها في Dart.
  /// يُحدَّث تلقائياً عند أي تغيير في جدول المدفوعات بفضل Stream من Drift.
  /// يطابق المنطق السابق: hotelDayKey مطابق OR (hotelDayKey فارغ AND paymentDate ضمن النطاق).
  /// السجلات التاريخية بلا مفتاح تُحسب ضمن النطاق الحصري 14:01→14:01.
  Stream<double> watchTotalByHotelDayKey(String hotelDayKey) {
    return db
        .customSelect(
          'SELECT COALESCE(SUM(amount), 0.0) AS total FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND ${_hotelDayPaymentPredicate()}',
          variables: _hotelDayPaymentVariables(hotelDayKey),
          readsFrom: {db.payments, db.bookings},
        )
        .watchSingle()
        .map((result) => (result.data['total'] as num).toDouble());
  }

  /// أحدث مدفوعات يوم فندقي واحد فقط (لا كل المدفوعات) — بنفس مسند
  /// [watchTotalByHotelDayKey] حرفياً (مفتاح مخزّن أو اشتقاق legacy
  /// بحدود 14:01 وتحويل Z) وباستبعاد المحذوفة/الملغاة/المعلّقة،
  /// مرتبة بالأحدث ومحدودة في SQL. بديل بثّ watchAll ثم فلترة Dart
  /// في شاشة إدارة المدفوعات.
  Stream<List<Payment>> watchRecentByHotelDayKey(
    String hotelDayKey, {
    int limit = 10,
  }) {
    return db
        .customSelect(
          'SELECT * FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND ${_hotelDayPaymentPredicate()} '
          'ORDER BY ${_paymentHotelDateTimeExpr()} IS NULL ASC, '
          '${_paymentHotelDateTimeExpr()} DESC, id DESC LIMIT ?',
          variables: [
            ..._hotelDayPaymentVariables(hotelDayKey),
            d.Variable.withInt(limit),
          ],
          readsFrom: {db.payments, db.bookings},
        )
        .watch()
        .map(
          (rows) => rows
              .map((row) => db.payments.map(row.data))
              .toList(growable: false),
        );
  }

  /// ✅ (2026-09-05) إجمالي ما استلمه المستخدم في نوبته الحالية —
  /// يعتمد على session UUID حصراً بلا فلتر يوم فندقي: النوبة (جلسة
  /// الدخول — الخيار A) قد تعبر حد 14:01 فتتوزع استلاماتها على مفتاحي
  /// يوم فندقي، والإجمالي الهندسي الصحيح «أثناء النوبة» = كل ما
  /// استُلم في هذه الجلسة منذ بدايتها. لا يخلط دفعات جلسة سابقة
  /// ولا دفعات موظف آخر على الجهاز نفسه؛ السجلات القديمة بلا session
  /// UUID لا تُنسب بأثر رجعي (NULL != القيمة دائماً).
  /// إجمالي المدفوعات التي سجلها المستخدم في جلسة دخوله الحالية.
  /// يعتمد على session UUID، لذلك لا يخلط دفعات المستخدم من جلسة سابقة
  /// أو دفعات موظف آخر على الجهاز نفسه.
  Stream<double> watchTotalByCurrentPaymentSession(String hotelDayKey) {
    final sessionUuid = PaymentSessionContext.sessionUuid;
    final userId = PaymentSessionContext.userId;
    if (sessionUuid == null || userId == null) {
      return Stream<double>.value(0);
    }

    return db
        .customSelect(
          'SELECT COALESCE(SUM(amount), 0.0) AS total FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND received_by_user_id = ? AND received_session_uuid = ? '
          'AND ${_hotelDayPaymentPredicate()}',
          variables: [
            d.Variable.withInt(userId),
            d.Variable.withString(sessionUuid),
            ..._hotelDayPaymentVariables(hotelDayKey),
          ],
          readsFrom: {db.payments, db.bookings},
        )
        .watchSingle()
        .map((result) => (result.data['total'] as num).toDouble());
  }

  /// ✅ (2026-09-15) استلامات المستخدمين الآخرين بحسب اليوم الفندقي
  /// فقط — طلب المستخدم الحرفي. العقد:
  /// • النافذة = اليوم الفندقي [hotelDayKey] حصراً (لا نافذة يومين):
  ///   سطر واحد لكل مستخدم = إجمالي كل ما استلمه في هذا اليوم الفندقي
  ///   مهما كان عدد جلساته. النوبة العابرة لحد 14:01 تُقتطع عمداً عند
  ///   حدود اليوم الفندقي: جزء الأمس الفندقي يظهر في يومه هو.
  /// • لا شرط session UUID: «بحسب اليوم الفندقي فقط» يعني أن الجلسة
  ///   ليست بُعد تجميع هنا — حتى الإرث بلا جلسة يُحسب لمستلمه في يومه
  ///   (بطاقة «نوبتي الحالية» أعلاه هي وحدها المعتمدة على الجلسة).
  /// • التجميع بهوية ثابتة (2026-09-14): COALESCE(cloud_id,
  ///   'legacy:'+user_id) — نفس الشخص بأسماء مختلفة (أحمد/أحمد محمد)
  ///   أو بمعرفات محلية مختلفة عبر أجهزة = سطر واحد؛ ومعرف محلي
  ///   مشترك عبر جهازين بـ cloud_id مختلف = سطران (لا خلط إجماليات).
  /// • الاستبعاد بهوية ثابتة (2026-09-14): الاسم لا يستبعد صفاً
  ///   سحابياً أبداً — صفوف الإرث بلا cloud_id تُستبعد بالمعرّف
  ///   المحلي أولاً ثم بالاسم احتياطاً (هي وُلدت على هذا الجهاز
  ///   فمعرّفها موثوق).
  /// الاسم المعروض = MAX(received_by_name) اسم تمثيلي، وصفوف الإرث
  /// بلا hotel_day_key تُشمل بـ LIKE على مفتاح اليوم. التجميع في
  /// SQLite حتى لا تُحمّل صفوف المدفوعات إلى Dart.
  Stream<List<PaymentUserHotelDaySummary>> watchPaymentUserHotelDaySummaries(
    String hotelDayKey, {
    int? excludedUserId,
    String? excludedUserName,
    String? excludedUserCloudId,
  }) {
    final excludedUserIdFilter = excludedUserId == null
        ? ''
        : 'AND (received_by_cloud_id IS NOT NULL OR received_by_user_id != ?) ';
    final excludedNameFilter = excludedUserName == null
        ? ''
        : 'AND (received_by_cloud_id IS NOT NULL OR '
              "COALESCE(NULLIF(TRIM(received_by_name), ''), 'مستخدم غير معروف') != ?) ";
    final excludedCloudIdFilter = excludedUserCloudId == null
        ? ''
        : 'AND (received_by_cloud_id IS NULL OR received_by_cloud_id != ?) ';
    return db
        .customSelect(
          'SELECT MIN(received_by_user_id) AS user_id, '
          "COALESCE(NULLIF(TRIM(MAX(received_by_name)), ''), 'مستخدم غير معروف') AS user_name, "
          'COALESCE(SUM(amount), 0.0) AS total_amount, '
          'COUNT(*) AS payment_count '
          'FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND (received_by_cloud_id IS NOT NULL OR received_by_user_id IS NOT NULL '
          'OR received_by_name IS NOT NULL) '
          '$excludedUserIdFilter'
          '$excludedNameFilter'
          '$excludedCloudIdFilter'
          'AND ${_hotelDayPaymentPredicate()} '
          "GROUP BY COALESCE(received_by_cloud_id, "
          "'legacy:' || received_by_user_id, "
          "'name:' || COALESCE(NULLIF(TRIM(received_by_name), ''), 'مستخدم غير معروف')) "
          'ORDER BY total_amount DESC',
          variables: [
            if (excludedUserId != null) d.Variable.withInt(excludedUserId),
            if (excludedUserName != null)
              d.Variable.withString(excludedUserName),
            if (excludedUserCloudId != null)
              d.Variable.withString(excludedUserCloudId),
            ..._hotelDayPaymentVariables(hotelDayKey),
          ],
          readsFrom: {db.payments, db.bookings},
        )
        .watch()
        .map(
          (rows) => rows
              .map((row) => PaymentUserHotelDaySummary.fromRow(row.data))
              .toList(growable: false),
        );
  }

  /// مراقبة إجمالي المدفوعات لحجز محدد عبر SQL SUM() — بديل خفيف الوزن
  /// لـ [paymentsByBooking] عندما يحتاج المستهلك فقط للمجموع (مثل قائمة الحجوزات).
  /// يتجنب تحميل جميع صفوف المدفوعات (38 عمود) وفك تشفيرها فقط لجمع `amount`.
  Stream<double> watchTotalPaidForBooking(
    int bookingLocalId, {
    String? bookingUuid,
  }) {
    final bookingStream = (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingLocalId))).watchSingleOrNull();

    return bookingStream.asyncExpand((booking) {
      // ✅ (فرع الأداء B7) هوية الحجز تُحل تلقائياً من صف الحجز —
      // الصيغتان معاً (كما خُزن وبلا شرطات) كي تُلتقط الدفعات أياً كان
      // تنسيق أي الطرفين، مع مرشّح uuid إضافي اختياري.
      final uuidCandidates = <String>{
        ...BookingPaymentMatcher.uuidCandidates(bookingUuid),
        if (booking != null && booking.localUuid.isNotEmpty) ...[
          booking.localUuid,
          booking.localUuid.replaceAll('-', ''),
        ],
      };
      final uuidClause = uuidCandidates.isEmpty
          ? '0'
          : 'booking_uuid_cache IN (${List.filled(uuidCandidates.length, '?').join(', ')})';
      final variables = <d.Variable<Object>>[
        ...uuidCandidates.map(d.Variable.withString),
        d.Variable.withInt(bookingLocalId),
      ];
      return db
          .customSelect(
            'SELECT COALESCE(SUM(amount), 0.0) AS total FROM payments '
            'WHERE deleted_at IS NULL AND is_voided = 0 '
            'AND is_pending_balance = 0 '
            'AND (($uuidClause) OR ((booking_uuid_cache IS NULL OR '
            "TRIM(booking_uuid_cache) = '') AND booking_local_id = ?))",
            variables: variables,
            readsFrom: {db.payments},
          )
          .watchSingle()
          .map((result) => (result.data['total'] as num).toDouble());
    });
  }

  /// ✅ (2026-09-16) هوية مستلم الدفعة السحابية الثابتة.
  ///
  /// المشكلة: cloud_user_id لا يُحفظ في جلسة الدخول الدائمة
  /// (AuthUser.toJson لا يضمّنه) — بعد إعادة تشغيل التطبيق تُستعاد
  /// الجلسة بلا هوية سحابية فتُسجّل الدفعة بـ received_by_cloud_id
  /// NULL، ويظهر صاحبها تحت هوية 'legacy:' زائفة في بطاقة الاستلامات
  /// (نفس الشخص بسطرين على جهازين، والاستبعاد بالمعرّف يفشل).
  ///
  /// ترتيب الحل (الأدق أولاً):
  /// 1. هوية الجلسة إن وُجدت — موثوقة دائماً وتُعاد كما هي.
  /// 2. مطابقة الاسم في مرآة app_users المحلية (landing zone للسحب
  ///    من D1): userName مصدره full_name ?? username — نفس مصدر
  ///    التجميع في البطاقة. القبول فقط عند تطابق صف حي واحد بالضبط
  ///    (DISTINCT local_uuid) — أي غموض (أكثر من هوية) أو لا مطابقة
  ///    يعيد NULL = السلوك السابق، لا إسناد خاطئ أبداً.
  ///
  /// ملاحظة أمان: لا مطابقة بـ app_users.id عمداً — معرّف الحساب
  /// المخصص المحلي تسلسل جهازي قد يصادف id صف مستخدم سحابي آخر
  /// فيُنسب الدفع للشخص الخطأ.
  Future<String?> _resolveReceiverCloudId() async {
    final sessionCloudId = PaymentSessionContext.cloudUserId?.trim();
    if (sessionCloudId != null && sessionCloudId.isNotEmpty) {
      return sessionCloudId;
    }
    final displayName = PaymentSessionContext.userName?.trim() ?? '';
    if (displayName.isEmpty) return null;
    try {
      final rows = await db
          .customSelect(
            'SELECT DISTINCT local_uuid FROM app_users '
            'WHERE deleted_at IS NULL '
            'AND (TRIM(full_name) = ? OR TRIM(username) = ?) '
            'LIMIT 2',
            variables: [
              d.Variable.withString(displayName),
              d.Variable.withString(displayName),
            ],
          )
          .get();
      if (rows.length != 1) return null;
      final cloudId = (rows.first.data['local_uuid'] ?? '').toString().trim();
      return cloudId.isEmpty ? null : cloudId;
    } catch (e) {
      dlog(() => '⚠️ تعذر تحديد هوية مستلم الدفعة السحابية: $e');
      return null;
    }
  }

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
    // ✅ رابط دفعة بدين مسدّد من شاشة الديون (Debts.localUuid) — يجعل
    // تسديد الدين دفعة حقيقية في جدول payments فتظهر في مدفوعات اليوم
    // الفندقي وفي الداشبورد تلقائياً (نفس الاستعلام الموحد SUM(amount)
    // WHERE hotel_day_key = ...)، بدل أن تبقى تحديثاً معزولاً داخل جدول
    // debts فقط. العمود موجود أصلاً في الجدول والمزامنة (migration قديم)
    // لكنه لم يكن يُملأ من أي مسار إنشاء دفعة قبل هذا الإصلاح
    // (منطق refactor/performance-fixes-v2).
    String? linkedDebtUuid,
    // هوية حتمية اختيارية (حركة ردّ المغادرة) — منع الردّ المزدوج.
    String? localUuid,
    // مرجع الحركة (CHECKOUT_REFUND لرد المغادرة) — يميّزها في
    // مسند المحسوب فلا يبقى رد مغادرة ملغاة محسوباً.
    String? referenceNumber,
  }) async {
    // مبالغ صحيحة بلا كسور: القطع نحو الصفر قبل أي كتابة.
    amount = amount.truncateToDouble();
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
      // ✅ (2026-09-16) الهوية السحابية تُحسم قبل المعاملة — انظر
      // [_resolveReceiverCloudId]: الجلسة أولاً، وإلا مطابقة الاسم
      // الفريدة في مرآة app_users (الجلسة المستعادة تفقد cloud_user_id).
      final receiverCloudId = await _resolveReceiverCloudId();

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
            localUuid: localUuid == null
                ? const d.Value.absent()
                : d.Value(localUuid),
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
            linkedDebtUuid: d.Value(linkedDebtUuid),
            referenceNumber: d.Value(referenceNumber),
            isPendingBalance: d.Value(isPendingBalance),
            receivedByUserId: d.Value(PaymentSessionContext.userId),
            receivedByName: d.Value(PaymentSessionContext.userName),
            receivedSessionUuid: d.Value(PaymentSessionContext.sessionUuid),
            receivedByCloudId: d.Value(receiverCloudId),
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

  Future<int> update(
    int id, {
    int? bookingLocalId,
    // نقل بالهوية العالمية وحدها (نظير Kotlin 85cbd466): غياب
    // الرقمي لا يعني فكّ الربط، وUUID مختلف يعني نقلة تُحلّ من
    // الحجز نفسه وتُحدَّث معها كل الرفقاء (cache/server/غرفة).
    String? bookingUuidCache,
    int? serverBookingId,
    String? roomNumber,
    double? amount,
    String? paymentDate,
    String? notes,
    String? paymentMethod,
    String? revenueType,
    bool? isPendingBalance,
    bool? isVoided,
  }) async {
    try {
      // ✅ تغليف العملية في معاملة لضمان اتساق البيانات — القراءة
      // والحسم والكتابة وتحديث المشتقات لحظة واحدة.
      final result = await db.transaction(() async {
        final before = await (db.select(
          db.payments,
        )..where((p) => p.id.equals(id))).getSingleOrNull();
        if (before == null) return 0;
        // دفعة ملغاة لا يُفكّ إبطالها بتعديل (نظير Kotlin).
        if (before.isVoided && isVoided == false) {
          throw StateError('لا يمكن فك إبطال دفعة ملغاة');
        }
        final oldBookingId = before.bookingLocalId;

        String? cleanUuid(String? v) {
          final t = v?.trim();
          return (t == null || t.isEmpty) ? null : t;
        }

        final incomingUuid = cleanUuid(bookingUuidCache);
        final oldUuid = cleanUuid(before.bookingUuidCache);
        final moved = bookingLocalId != null
            ? oldBookingId != bookingLocalId
            : incomingUuid != null
            ? oldUuid == null ||
                  BookingPaymentMatcher.normalizeUuid(oldUuid) !=
                      BookingPaymentMatcher.normalizeUuid(incomingUuid)
            : false;

        Future<Booking?> bookingByUuid(String uuid) async {
          final rows = await db
              .customSelect(
                'SELECT * FROM bookings WHERE '
                "LOWER(REPLACE(local_uuid, '-', '')) = ? LIMIT 2",
                variables: [
                  d.Variable.withString(
                    BookingPaymentMatcher.normalizeUuid(uuid),
                  ),
                ],
                readsFrom: {db.bookings},
              )
              .get();
          if (rows.length > 1) {
            throw StateError('الحجز غير موجود');
          }
          return rows.isEmpty ? null : db.bookings.map(rows.first.data);
        }

        final Booking? newBooking;
        if (moved) {
          newBooking = bookingLocalId != null
              ? await (db.select(
                  db.bookings,
                )..where((b) => b.id.equals(bookingLocalId))).getSingleOrNull()
              : await bookingByUuid(incomingUuid!);
          if (newBooking == null) {
            throw StateError('الحجز غير موجود');
          }
        } else {
          newBooking = null;
        }
        final linkedBooking = moved
            ? newBooking
            : (bookingLocalId != null
                      ? await (db.select(db.bookings)
                              ..where((b) => b.id.equals(bookingLocalId)))
                            .getSingleOrNull()
                      : null) ??
                  (oldBookingId != null
                      ? await (db.select(db.bookings)
                              ..where((b) => b.id.equals(oldBookingId)))
                            .getSingleOrNull()
                      : null) ??
                  ((incomingUuid ?? oldUuid) != null
                      ? await bookingByUuid((incomingUuid ?? oldUuid)!)
                      : null);
        final resolvedBookingLocalId = moved
            ? newBooking?.id
            : bookingLocalId ?? oldBookingId ?? linkedBooking?.id;
        final resolvedUuidCache = moved
            ? newBooking?.localUuid
            : oldUuid ?? linkedBooking?.localUuid;

        // إعادة حسم hotelDayKey (نظير Kotlin 7a886f6): تاريخ ثابت
        // والمخزّن صالح ← المخزّن يغلب؛ تاريخ متغيّر ← اشتقاق بحدّ
        // 14:01؛ اشتقاق فاسد ← القديم ثم اليوم الفندقي الحالي، فلا
        // يبقى "" فارغ ولا مفتاح قديم مع تاريخ جديد صالح.
        final oldKey = before.hotelDayKey?.trim();
        final dateUnchanged =
            paymentDate == null || paymentDate == before.paymentDate;
        final hotelDayKey =
            (dateUnchanged && oldKey != null && oldKey.isNotEmpty)
            ? oldKey
            : HotelTimeEngine.resolvePaymentHotelDayKey(
                    storedHotelDayKey: null,
                    paymentDate: paymentDate ?? before.paymentDate,
                  ) ??
                  (oldKey != null && oldKey.isNotEmpty ? oldKey : null) ??
                  HotelTimeEngine.getHotelDayKey();

        final updated = await dao.updateById(
          id,
          PaymentsCompanion(
            bookingLocalId: d.Value(resolvedBookingLocalId),
            bookingUuidCache: d.Value(resolvedUuidCache),
            serverBookingId: moved
                ? d.Value(newBooking?.serverBookingId)
                : serverBookingId != null
                ? d.Value(serverBookingId)
                : const d.Value.absent(),
            roomNumber: roomNumber != null
                ? d.Value(roomNumber)
                : moved
                ? d.Value(newBooking?.roomNumber)
                : const d.Value.absent(),
            amount: amount != null ? d.Value(amount) : const d.Value.absent(),
            paymentDate: paymentDate != null
                ? d.Value(paymentDate)
                : const d.Value.absent(),
            notes: notes != null ? d.Value(notes) : const d.Value.absent(),
            paymentMethod: paymentMethod != null
                ? d.Value(paymentMethod)
                : const d.Value.absent(),
            revenueType: revenueType != null
                ? d.Value(revenueType)
                : const d.Value.absent(),
            hotelDayKey: d.Value(hotelDayKey),
            isPendingBalance: isPendingBalance != null
                ? d.Value(isPendingBalance)
                : const d.Value.absent(),
            isVoided: isVoided != null
                ? d.Value(isVoided)
                : const d.Value.absent(),
          ),
        );
        if (updated > 0) {
          final bookingIds = <int>{
            ?oldBookingId,
            ?resolvedBookingLocalId,
            ?newBooking?.id,
            ?linkedBooking?.id,
          };
          for (final bId in bookingIds) {
            await derivedFields.refreshForBookingId(bId);
          }
        }
        return updated;
      });

      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'payments',
            'UPDATE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'PaymentsRepository',
        action: 'update',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  /// لا حذف للمدفوعات: «الحذف» في هذا التطبيق هو إلغاء (void).
  /// يُعلّم الدفعة isVoided=true مع voidedBy/voidReason بدل tombstone،
  /// فيبقى أثرها المالي قابلاً للتدقيق وتُستثنى من الأرصدة والقوائم.
  /// [voidReason] سبب الإلغاء — من cascade حذف الحجز مرّر سبباً أوضح.
  Future<int> delete(
    int id, {
    String? voidReason,
    bool forBookingDeletion = false,
  }) async {
    try {
      final payment = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(id))).getSingleOrNull();
      if (payment == null) return 0;
      final bookingId = payment.bookingLocalId;

      // هوية الملغي: المستخدم الحالي في جلسة التطبيق.
      final deleter = await _resolveDeleter();

      // إلغاء الدفعة ببوابة payments.void/الدور الإداري/المدير.
      if (!_canVoid(
        userType: deleter.userType,
        permissions: deleter.permissions,
      )) {
        throw StateError('ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام');
      }

      final voided = await PaymentVoidService(db).voidPayment(
        paymentUuid: payment.localUuid,
        voidReason: voidReason ?? 'إلغاء من واجهة التطبيق',
        voidedBy: deleter.name ?? 'مستخدم غير معروف',
        allowOutsideCurrentHotelDayForBookingDeletion: forBookingDeletion,
      );
      final result = voided ? 1 : 0;

      if (result > 0) {
        if (bookingId != null) {
          await derivedFields.refreshForBookingId(bookingId);
        }
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'payments',
            'VOID',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'PaymentsRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  // دوال النسخ الاحتياطي

  /// تصدير بيانات المدفوعات
  Future<Map<String, dynamic>> exportData() async {
    final paymentsData = await dao.exportToJson();
    final recordCount = await dao.getRecordCount();

    return {'data': paymentsData, 'count': recordCount, 'entity': 'payments'};
  }

  /// استيراد بيانات المدفوعات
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

  /// إجمالي مدفوعات يوم فندقي محدد ([date] مفتاح يوم فندقي):
  /// المفتاح المخزّن يغلب، والقديم يُشتق من وقت التسجيل بحدّ 14:01.
  Future<double> getTotalByDate(String date) => getTotalByHotelDayKey(date);

  /// قائمة المدفوعات حسب نطاق اليوم الفندقي، بما فيها السجلات التاريخية
  /// التي لا تحمل مفتاح يوم فندقي محفوظاً (تُشتق من وقت الدفعة وحدّ 14:01).
  Future<List<Payment>> listFilteredByHotelDay({
    String? fromHotelDay,
    String? toHotelDay,
    String? roomNumber,
    String? revenueType,
    bool excludeVoided = false,
    bool excludePendingBalance = false,
    bool includeDeleted = false,
  }) => dao.listFilteredByHotelDay(
    fromHotelDay: fromHotelDay,
    toHotelDay: toHotelDay,
    roomNumber: roomNumber,
    revenueType: revenueType,
    excludeVoided: excludeVoided,
    excludePendingBalance: excludePendingBalance,
    includeDeleted: includeDeleted,
  );

  Future<double> getTotalByHotelDayKey(
    String hotelDayKey, {
    String? revenueType,
  }) async {
    final variables = <d.Variable<Object>>[
      ..._hotelDayPaymentVariables(hotelDayKey),
    ];
    var revenueFilter = '';
    if (revenueType != null && revenueType.isNotEmpty) {
      revenueFilter = ' AND revenue_type = ?';
      variables.add(d.Variable.withString(revenueType));
    }
    final result = await db
        .customSelect(
          'SELECT COALESCE(SUM(amount), 0.0) AS total FROM payments '
          'WHERE ${_countedTodayPaymentPredicate()}'
          'AND ${_hotelDayPaymentPredicate()}'
          '$revenueFilter',
          variables: variables,
          readsFrom: {db.payments},
        )
        .getSingle();
    return (result.data['total'] as num).toDouble();
  }

  /// إرسال إشعارات (WhatsApp + Telegram) عند استلام دفعة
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
