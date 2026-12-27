import 'package:drift/drift.dart' as d;

import '../../utils/id.dart';
import '../../utils/time.dart';
import '../local_db.dart';
import 'entity_adapter.dart';
import 'id_resolver.dart';
import 'resolve_result.dart';
import 'source.dart';

class NightsAdapter
    extends EntityAdapter<BookingNight, BookingNightsCompanion> {
  NightsAdapter(this.resolver);
  final IdResolver resolver;

  @override
  String get collectionId => 'booking_nights';

  @override
  String get drivePath => 'booking_nights.json';

  @override
  String get tableName => 'booking_nights';

  @override
  Future<ResolveResult> resolveRefs(
    AppDatabase db,
    Map<String, dynamic> json, {
    required Source src,
  }) async {
    final bookingUuid =
        _asString(json, 'bookingUuidCache', src) ??
        _asString(json, 'booking_uuid_cache', src) ??
        _asString(json, 'booking_uuid', src);
    final serverBookingId =
        _asInt(json, 'serverBookingId', src) ?? _asInt(json, 'booking_id', src);
    final localId =
        _asInt(json, 'bookingLocalId', src) ??
        _asInt(json, 'booking_local_id', src);
    final isRemote = src != Source.local;
    final resolvedId = await resolver.resolveBooking(
      localId: localId,
      serverId: serverBookingId,
      uuid: bookingUuid,
      fromRemote: isRemote,
    );
    // ✅ أداء: UUID الحجز من فهرس الذاكرة عند بنائه (سحب الليالي
    // المجمّع) بدل SELECT لكل ليلة؛ وبلا فهرس يبقى مسار SQL الأصلي.
    // إخفاق الفهرس (حجز أُدخل بعد بنائه) يرجع لـ SQL حفاظاً على
    // فحص تطابق UUID كما هو.
    final indexedUuid = resolvedId == null
        ? null
        : resolver.bookingUuidForId(resolvedId);
    final resolvedBookingUuidFromDb =
        (resolvedId == null || indexedUuid != null)
        ? indexedUuid
        : (await (db.select(
                db.bookings,
              )..where((b) => b.id.equals(resolvedId))).getSingleOrNull())
              ?.localUuid;
    String normalize(String value) =>
        value.trim().toLowerCase().replaceAll('-', '');
    final uuidMismatch =
        bookingUuid?.trim().isNotEmpty == true &&
        resolvedBookingUuidFromDb != null &&
        normalize(bookingUuid!) != normalize(resolvedBookingUuidFromDb);
    final safeResolvedId = uuidMismatch ? null : resolvedId;
    final resolvedBookingUuid = safeResolvedId == null
        ? null
        : resolvedBookingUuidFromDb;
    final createdAt = _epoch(json, 'createdAt', src);
    final lastModified = _epoch(json, 'lastModified', src);

    // ✅ إصلاح حرج: إذا لم يتم العثور على الحجز المرتبط، نُعلم السجل للتخطي
    // بدلاً من وضع bookingLocalId = Value.absent() مما يسبب InvalidDataException
    // لأن bookingLocalId حقل مطلوب (NOT NULL FK) في جدول booking_nights
    // خدمة RestoreFixService ستعيد بناء الليالي من بيانات الحجز لاحقاً
    final shouldSkip = uuidMismatch || (safeResolvedId == null && isRemote);
    final skipReason = shouldSkip
        ? uuidMismatch
              ? 'booking_night: UUID الحجز لا يطابق الحجز المحلول '
                    '(uuid=$bookingUuid, serverId=$serverBookingId) — تم التخطي'
              : 'booking_night: لا يمكن العثور على الحجز المرتبط '
                    '(uuid=$bookingUuid, serverId=$serverBookingId) — تم التخطي'
        : null;

    return ResolveResult(
      bookingLocalId: safeResolvedId,
      bookingUuidCache: resolvedBookingUuid,
      createdAtEpoch: createdAt,
      lastModifiedEpoch: lastModified,
      shouldSkip: shouldSkip,
      skipReason: skipReason,
    );
  }

  @override
  BookingNightsCompanion fromJson(
    Map<String, dynamic> json, {
    required Source src,
    required ResolveResult refs,
  }) {
    final now = Time.nowEpoch();
    final createdAt =
        refs.createdAtEpoch ?? _epoch(json, 'createdAt', src) ?? now;
    final lastModified =
        refs.lastModifiedEpoch ??
        _epoch(json, 'lastModified', src) ??
        createdAt;
    final hotelDayKey =
        _asString(json, 'hotelDayKey', src) ??
        _asString(json, 'hotel_day_key', src) ??
        '';
    final localUuid =
        _asString(json, 'localUuid', src) ??
        _asString(json, 'local_uuid', src) ??
        (refs.bookingUuidCache != null &&
                refs.bookingUuidCache!.isNotEmpty &&
                hotelDayKey.isNotEmpty
            ? IdGen.bookingNightUuid(
                bookingUuid: refs.bookingUuidCache!,
                hotelDayKey: hotelDayKey,
              )
            : IdGen.uuid());
    return BookingNightsCompanion(
      id: _vInt(json, 'id', src),
      localUuid: d.Value(localUuid),
      serverId: _vInt(json, 'serverId', src),
      // ✅ إصلاح حرج: لا نستخدم bookingLocalId الخام من الجهاز البعيد
      // معرّف الزيادة التلقائية يختلف بين الأجهزة — bookingLocalId=5 على جهاز A ≠ جهاز B
      // إذا فشل resolveBooking، نترك الحقل فارغاً و bookingUuidCache يُحفظ لإعادة الربط لاحقاً
      bookingLocalId: refs.bookingLocalId != null
          ? d.Value(refs.bookingLocalId!)
          : (src == Source.appwrite || src == Source.drive)
          ? const d.Value.absent()
          : _vInt(json, 'bookingLocalId', src, altKey: 'booking_local_id'),
      // ✅ (من فرع الأداء) UUID الحجز يُحفظ دائماً — هوية الليلة العابرة
      // للأجهزة وإعادة الربط المؤجلة عند غياب الحجز المحلي.
      bookingUuidCache: d.Value(
        refs.bookingUuidCache ??
            _asString(json, 'bookingUuidCache', src) ??
            _asString(json, 'booking_uuid_cache', src),
      ),
      hotelDayKey: d.Value(hotelDayKey),
      nightStart: _vStr(
        json,
        'nightStart',
        src,
        altKey: 'night_start',
        fallback: '',
      ),
      nightEnd: _vStr(json, 'nightEnd', src, altKey: 'night_end', fallback: ''),
      nightlyRate: _vDouble(
        json,
        'nightlyRate',
        src,
        altKey: 'nightly_rate',
        fallback: 0,
      ),
      sequence: _vInt(json, 'sequence', src, fallback: 0),
      isProcessedByAutoFix: _vBool(
        json,
        'isProcessedByAutoFix',
        src,
        fallback: false,
      ),
      baseRate: _vDouble(
        json,
        'baseRate',
        src,
        altKey: 'base_rate',
        fallback: 0,
      ),
      adjustment: _vDouble(
        json,
        'adjustment',
        src,
        altKey: 'adjustment',
        fallback: 0,
      ),
      finalRate: _vDouble(
        json,
        'finalRate',
        src,
        altKey: 'final_rate',
        fallback: 0,
      ),
      appliedAdjustmentUuid: _vStr(
        json,
        'appliedAdjustmentUuid',
        src,
        altKey: 'applied_adjustment_uuid',
      ),
      // ✅ إصلاح (P0-3): قراءة appliedAdjustmentsJson عند pull.
      // PayloadMapper يُرسله لكن الـ adapter لم يكن يقرأه.
      appliedAdjustmentsJson: _vStr(
        json,
        'appliedAdjustmentsJson',
        src,
        altKey: 'applied_adjustments_json',
      ),
      createdAt: d.Value(createdAt),
      updatedAt: d.Value(_epoch(json, 'updatedAt', src) ?? createdAt),
      deletedAt: _vInt(json, 'deletedAt', src),
      lastModified: d.Value(lastModified),
      createdAtIso: _vStr(json, 'createdAtIso', src),
      updatedAtIso: _vStr(json, 'updatedAtIso', src),
      deletedAtIso: _vStr(json, 'deletedAtIso', src),
      createdAtEpoch: _vInt(json, 'createdAtEpoch', src, fallback: createdAt),
      lastModifiedEpoch: _vInt(
        json,
        'lastModifiedEpoch',
        src,
        fallback: lastModified,
      ),
      version: _vInt(json, 'version', src, fallback: 1),
      // ✅ إصلاح: عند src=Source.appwrite، نصر على origin='server' دائماً
      // لمنع مشكلة أن البيانات المسحوبة من السيرفر تحمل origin='mobile'
      // مما يمنع _cleanupOutboxAfterPull من تنظيف عناصر outbox بشكل صحيح
      origin: src == Source.appwrite || src == Source.drive
          ? const d.Value('server')
          : _vStr(json, 'origin', src, fallback: 'server'),
      vectorClock: _vStr(
        json,
        'vectorClock',
        src,
        altKey: 'vector_clock',
        fallback: '{}',
      ),
      idempotencyKey: _vStr(
        json,
        'idempotencyKey',
        src,
        altKey: 'idempotency_key',
      ),
      deviceId: _vStr(json, 'deviceId', src, altKey: 'device_id', fallback: ''),
    );
  }

  @override
  Map<String, dynamic> toJson(BookingNight model, {required Source src}) {
    return {
      _k(src, 'id', 'id'): model.id,
      _k(src, 'localUuid', 'local_uuid'): model.localUuid,
      _k(src, 'serverId', 'server_id'): model.serverId,
      _k(src, 'bookingLocalId', 'booking_local_id'): model.bookingLocalId,
      // ✅ (من فرع الأداء) UUID الحجز يُصدَّر في toJson — هوية الليلة عبر
      // الأجهزة حتى حين يختلف bookingLocalId.
      _k(src, 'bookingUuidCache', 'booking_uuid_cache'): model.bookingUuidCache,
      _k(src, 'hotelDayKey', 'hotel_day_key'): model.hotelDayKey,
      _k(src, 'nightStart', 'night_start'): model.nightStart,
      _k(src, 'nightEnd', 'night_end'): model.nightEnd,
      _k(src, 'nightlyRate', 'nightly_rate'): model.nightlyRate,
      _k(src, 'sequence', 'sequence'): model.sequence,
      _k(src, 'isProcessedByAutoFix', 'is_processed_by_auto_fix'):
          model.isProcessedByAutoFix,
      _k(src, 'baseRate', 'base_rate'): model.baseRate,
      _k(src, 'adjustment', 'adjustment'): model.adjustment,
      _k(src, 'finalRate', 'final_rate'): model.finalRate,
      _k(src, 'appliedAdjustmentUuid', 'applied_adjustment_uuid'):
          model.appliedAdjustmentUuid,
      // ✅ إصلاح (P0-3): إضافة appliedAdjustmentsJson الذي كان مفقوداً.
      // PayloadMapper يُرسله لكن الـ adapter لم يكن يُرسله — فقدان بيانات.
      // Appwrite schema: string size=5000 (مُتحقّق منه).
      _k(src, 'appliedAdjustmentsJson', 'applied_adjustments_json'):
          model.appliedAdjustmentsJson,
      _k(src, 'createdAt', 'created_at'): model.createdAt,
      _k(src, 'createdAtEpoch', 'created_at_epoch'): model.createdAtEpoch,
      _k(src, 'createdAtIso', 'created_at_iso'): model.createdAtIso,
      _k(src, 'updatedAt', 'updated_at'): model.updatedAt,
      _k(src, 'updatedAtIso', 'updated_at_iso'): model.updatedAtIso,
      _k(src, 'deletedAt', 'deleted_at'): model.deletedAt,
      _k(src, 'deletedAtIso', 'deleted_at_iso'): model.deletedAtIso,
      _k(src, 'lastModified', 'last_modified'): model.lastModified,
      _k(src, 'lastModifiedEpoch', 'last_modified_epoch'):
          model.lastModifiedEpoch,
      _k(src, 'version', 'version'): model.version,
      _k(src, 'origin', 'origin'): model.origin,
      _k(src, 'vectorClock', 'vector_clock'): model.vectorClock,
      'idempotencyKey': model.idempotencyKey,
      'deviceId': model.deviceId,
    };
  }
}

d.Value<int> _vInt(
  Map<String, dynamic> json,
  String key,
  Source src, {
  String? altKey,
  int? fallback,
}) {
  final v =
      _asInt(json, key, src) ??
      (altKey != null ? _asInt(json, altKey, src) : null) ??
      fallback;
  return v == null ? const d.Value.absent() : d.Value(v);
}

d.Value<String> _vStr(
  Map<String, dynamic> json,
  String key,
  Source src, {
  String? altKey,
  String? fallback,
}) {
  final v =
      _asString(json, key, src) ??
      (altKey != null ? _asString(json, altKey, src) : null) ??
      fallback;
  return v == null ? const d.Value.absent() : d.Value(v);
}

d.Value<double> _vDouble(
  Map<String, dynamic> json,
  String key,
  Source src, {
  String? altKey,
  double? fallback,
}) {
  final v =
      _asDouble(json, key, src) ??
      (altKey != null ? _asDouble(json, altKey, src) : null) ??
      fallback;
  return v == null ? const d.Value.absent() : d.Value(v);
}

d.Value<bool> _vBool(
  Map<String, dynamic> json,
  String key,
  Source src, {
  String? altKey,
  bool? fallback,
}) {
  final v =
      _asBool(json, key, src) ??
      (altKey != null ? _asBool(json, altKey, src) : null) ??
      fallback;
  return v == null ? const d.Value.absent() : d.Value(v);
}

int? _epoch(Map<String, dynamic> json, String key, Source src) {
  final v = _asInt(json, key, src);
  if (v != null) {
    return v;
  }
  final s = _asString(json, key, src);
  if (s == null) {
    return null;
  }
  return int.tryParse(s);
}

int? _asInt(Map<String, dynamic> json, String key, Source src) {
  final v = _raw(json, key, src);
  if (v is bool) {
    return v ? 1 : 0;
  }
  if (v is int) {
    return v;
  }
  if (v is num) {
    // NaN/Infinity واردة (نصاً أو رقماً) ليست مبلغاً/عدداً:
    // toInt عليها يرمي — null فيأخذ المستدعي افتراضيه.
    return v.isFinite ? v.toInt() : null;
  }
  if (v is String) {
    if (v.contains('-') || v.length > 20) {
      return null;
    }
    return int.tryParse(v);
  }
  return null;
}

double? _asDouble(Map<String, dynamic> json, String key, Source src) {
  final v = _raw(json, key, src);
  if (v is double) {
    return v.isFinite ? v : null;
  }
  if (v is int) {
    return v.toDouble();
  }
  if (v is num) {
    return v.isFinite ? v.toDouble() : null;
  }
  if (v is String) {
    final parsed = double.tryParse(v);
    return parsed != null && parsed.isFinite ? parsed : null;
  }
  return null;
}

String? _asString(Map<String, dynamic> json, String key, Source src) {
  final v = _raw(json, key, src);
  if (v == null) {
    return null;
  }
  return v.toString();
}

bool? _asBool(Map<String, dynamic> json, String key, Source src) {
  final v = _raw(json, key, src);
  if (v is bool) {
    return v;
  }
  if (v is num) {
    return v != 0;
  }
  if (v is String) {
    final t = v.toLowerCase();
    if (t == 'true' || t == '1') {
      return true;
    }
    if (t == 'false' || t == '0') {
      return false;
    }
  }
  return null;
}

Object? _raw(Map<String, dynamic> json, String key, Source src) {
  if (json.containsKey(key)) {
    return json[key];
  }
  final alt = _altKey(key, src);
  if (alt != null && json.containsKey(alt)) {
    return json[alt];
  }
  return null;
}

String _k(Source src, String camel, String snake) =>
    src == Source.drive ? snake : camel;

String? _altKey(String camel, Source src) {
  // ✅ إصلاح: تحويل camelCase → snake_case لجميع المصادر بما فيها Drive
  final buf = StringBuffer();
  for (var i = 0; i < camel.length; i++) {
    final c = camel[i];
    if (c.toUpperCase() == c && c.toLowerCase() != c) {
      buf.write('_');
      buf.write(c.toLowerCase());
    } else {
      buf.write(c);
    }
  }
  return buf.toString();
}
