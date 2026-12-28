import 'package:drift/drift.dart' as d;

import '../../utils/hotel_time_engine.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../local_db.dart';
import 'entity_adapter.dart';
import 'id_resolver.dart';
import 'resolve_result.dart';
import 'source.dart';

class PriceAdjustmentsAdapter
    extends EntityAdapter<PriceAdjustment, PriceAdjustmentsCompanion> {
  PriceAdjustmentsAdapter(this.resolver);
  final IdResolver resolver;

  @override
  String get collectionId => 'price_adjustments';

  @override
  String get drivePath => 'price_adjustments.json';

  @override
  String get tableName => 'price_adjustments';

  @override
  Future<ResolveResult> resolveRefs(
    AppDatabase db,
    Map<String, dynamic> json, {
    required Source src,
  }) async {
    final createdAt = _epoch(json, 'createdAt', src);
    final lastModified = _epoch(json, 'lastModified', src);
    return ResolveResult(
      createdAtEpoch: createdAt,
      lastModifiedEpoch: lastModified,
    );
  }

  @override
  PriceAdjustmentsCompanion fromJson(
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
    final appliedAt =
        _epoch(json, 'appliedAt', src) ?? _epoch(json, 'applied_at', src);
    final effectiveDate =
        _asString(json, 'effectiveDate', src) ??
        _asString(json, 'effective_date', src) ??
        '';
    // لا hotel_day_key فارغ من السحب: اشتقاق من effective/applied.
    final resolvedHotelDayKey =
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          storedHotelDayKey:
              _asString(json, 'hotelDayKey', src) ??
              _asString(json, 'hotel_day_key', src),
          effectiveDate: effectiveDate,
          appliedAtEpoch: appliedAt,
        ) ??
        '';

    return PriceAdjustmentsCompanion(
      id: _vInt(json, 'id', src),
      localUuid: d.Value(
        _asString(json, 'localUuid', src) ??
            _asString(json, 'local_uuid', src) ??
            IdGen.uuid(),
      ),
      serverId: _vInt(json, 'serverId', src),
      targetType: _vStr(
        json,
        'targetType',
        src,
        altKey: 'target_type',
        fallback: '',
      ),
      targetUuid: _vStr(
        json,
        'targetUuid',
        src,
        altKey: 'target_uuid',
        fallback: '',
      ),
      adjustmentType: _vStr(
        json,
        'adjustmentType',
        src,
        altKey: 'adjustment_type',
        fallback: '',
      ),
      // ✅ Wave 6b (2026-08-12): adjustmentMode موجود في Drift table و filterPayload
      // لكنه لم يُقرأ من adapter أبداً — فجوة في السحب.
      // انظر local_db.dart: PriceAdjustments table (adjustmentMode column).
      adjustmentMode: _vStr(
        json,
        'adjustmentMode',
        src,
        altKey: 'adjustment_mode',
        fallback: 'per_night',
      ),
      // ✅ Wave 6b (2026-08-12): previousValue و newValue على Cloud هما double
      // (انظر schema_verifier.dart: previousValue: double, newValue: double).
      // سابقاً، كان المحول يقرأهما كـ _vInt (integer) — مما يسبب truncation
      // للقيم الكسرية مثل 1500.75 → 1500.
      // الآن: نقرأ كـ _vDouble لتفادي اقتطاع الكسور.
      // ملاحظة: Drift table يعرّفهما كـ IntColumn — هذا خطر معماري معروف
      // يحتاج Migration لتغيير النوع لاحقاً. مؤقتاً، نقرأ كـ double
      // والقيمة ستُحول لـ int عند التخزين (مع تحذير في الـ logs).
      // TODO: Migration لتغيير previousValue/newValue من IntColumn → RealColumn.
      previousValue: _vDouble(
        json,
        'previousValue',
        src,
        altKey: 'previous_value',
      ),
      newValue: _vDouble(json, 'newValue', src, altKey: 'new_value'),
      reason: _vStr(json, 'reason', src),
      effectiveDate: d.Value(effectiveDate),
      appliedBy: _vStr(
        json,
        'appliedBy',
        src,
        altKey: 'applied_by',
        fallback: '',
      ),
      hotelDayKey: d.Value(resolvedHotelDayKey),
      bookingUuid: _vStr(json, 'bookingUuid', src, altKey: 'booking_uuid'),
      appliedAt: appliedAt == null
          ? const d.Value.absent()
          : d.Value(appliedAt),
      isReversed: _vBool(
        json,
        'isReversed',
        src,
        altKey: 'is_reversed',
        fallback: false,
      ),
      reversedAt: _vStr(json, 'reversedAt', src, altKey: 'reversed_at'),
      reversedBy: _vStr(json, 'reversedBy', src, altKey: 'reversed_by'),
      createdAt: d.Value(createdAt),
      updatedAt: d.Value(_epoch(json, 'updatedAt', src) ?? createdAt),
      deletedAt: _vInt(json, 'deletedAt', src),
      lastModified: d.Value(lastModified),
      createdAtEpoch: d.Value(_asInt(json, 'createdAtEpoch', src) ?? createdAt),
      lastModifiedEpoch: d.Value(
        _asInt(json, 'lastModifiedEpoch', src) ?? lastModified,
      ),
      createdAtIso: _vStr(json, 'createdAtIso', src),
      updatedAtIso: _vStr(json, 'updatedAtIso', src),
      deletedAtIso: _vStr(json, 'deletedAtIso', src),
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
  Map<String, dynamic> toJson(PriceAdjustment model, {required Source src}) {
    // ✅ إصلاح (P2-6): توحيد سلوك updatedAt/lastModified fallback مع PayloadMapper.
    // PayloadMapper يستخدم `> 0 ? value : now` لمنع 0 من كسر delta sync.
    // الـ adapter كان يُرسل القيمة الخام (قد تكون 0). نُوحّد السلوك هنا.
    final now = Time.nowEpoch();
    final safeUpdatedAt = model.updatedAt > 0 ? model.updatedAt : now;
    final safeLastModified = model.lastModified > 0 ? model.lastModified : now;
    return {
      _k(src, 'id', 'id'): model.id,
      _k(src, 'localUuid', 'local_uuid'): model.localUuid,
      _k(src, 'serverId', 'server_id'): model.serverId,
      _k(src, 'targetType', 'target_type'): model.targetType,
      _k(src, 'targetUuid', 'target_uuid'): model.targetUuid,
      _k(src, 'adjustmentType', 'adjustment_type'): model.adjustmentType,
      _k(src, 'previousValue', 'previous_value'): model.previousValue,
      _k(src, 'newValue', 'new_value'): model.newValue,
      _k(src, 'reason', 'reason'): model.reason,
      _k(src, 'effectiveDate', 'effective_date'): model.effectiveDate,
      _k(src, 'appliedBy', 'applied_by'): model.appliedBy,
      _k(src, 'hotelDayKey', 'hotel_day_key'):
          HotelTimeEngine.deriveAdjustmentHotelDayKey(
            storedHotelDayKey: model.hotelDayKey,
            effectiveDate: model.effectiveDate,
            appliedAtEpoch: model.appliedAt,
          ) ??
          model.hotelDayKey,
      _k(src, 'adjustmentMode', 'adjustment_mode'): model.adjustmentMode,
      _k(src, 'bookingUuid', 'booking_uuid'): model.bookingUuid,
      _k(src, 'appliedAt', 'applied_at'): model.appliedAt,
      _k(src, 'isReversed', 'is_reversed'): model.isReversed,
      _k(src, 'reversedAt', 'reversed_at'): model.reversedAt,
      _k(src, 'reversedBy', 'reversed_by'): model.reversedBy,
      _k(src, 'createdAt', 'created_at'): model.createdAt,
      _k(src, 'createdAtEpoch', 'created_at_epoch'): model.createdAtEpoch,
      _k(src, 'createdAtIso', 'created_at_iso'): model.createdAtIso,
      _k(src, 'updatedAt', 'updated_at'): safeUpdatedAt,
      _k(src, 'updatedAtIso', 'updated_at_iso'): model.updatedAtIso,
      _k(src, 'deletedAt', 'deleted_at'): model.deletedAt,
      _k(src, 'deletedAtIso', 'deleted_at_iso'): model.deletedAtIso,
      _k(src, 'lastModified', 'last_modified'): safeLastModified,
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

// ✅ Wave 6b (2026-08-12): _vDouble و _asDouble لقراءة الحقول الرقمية
// الكسرية من Appwrite Cloud بدون اقتطاع.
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

double? _asDouble(
  Map<String, dynamic> json,
  String key,
  Source src, {
  String? altKey,
}) {
  var v = _raw(json, key, src);
  if (v == null && altKey != null) {
    v = _raw(json, altKey, src);
  }
  if (v is double) return v.isFinite ? v : null;
  if (v is int) return v.toDouble();
  if (v is num) return v.toDouble();
  if (v is String) {
    final parsed = double.tryParse(v);
    return parsed != null && parsed.isFinite ? parsed : null;
  }
  return null;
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
