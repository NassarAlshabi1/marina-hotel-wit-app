// lib/services/sync/blacklist_timestamp_compat.dart
//
// ✅ (2026-11-25) طبقة توافق طوابع blacklist — إصلاح تحذير Kilo على PR #694.
//
// السحابة تعرّف createdAt/updatedAt/deletedAt في مجموعة blacklist كـ
// integer (epoch seconds) — مثبت بتحقق حي (تدقيق 2026-11-24، راجع
// collectionSchema['blacklist'] في cloudflare_sync_utils.dart). مسار السحب
// في AppwriteSyncManager._syncBlacklist كان مكتوباً على العقد القديم
// (ISO strings): `data['createdAt'] as String?` ترمي TypeError على قيمة
// int، ويُبتلع الاستثناء بدرع الفقدان الصامت فتفشل دفعة blacklist كاملة
// عند كل سحب. التطبيع هنا يحافظ على نوع المستند (Cloudflare أو Appwrite
// Legacy) حتى يبقى مستهلكو الخدمتين متوافقين.

import 'package:appwrite/models.dart' as models;

import '../cloudflare_sdk_compat.dart';

/// طوابع blacklist التي تعرّفها السحابة integer ويقرأها مسار السحب
/// كـ ISO strings.
const _kTimestampKeys = <String>{'createdAt', 'updatedAt', 'deletedAt'};

class BlacklistTimestampCompat {
  BlacklistTimestampCompat._();

  /// يُطبِّع مستندات blacklist: أي طابع رقمي (epoch seconds) في
  /// `doc.data` يُحوَّل إلى ISO string. القيم النصية الأصلية
  /// (وثائق قديمة كُتبت ISO قبل محاية المخطط) تبقى كما هي.
  static List<T> normalizeDocs<T extends Object>(List<T> docs) {
    if (docs.isEmpty) return docs;
    return [for (final doc in docs) _normalizeDoc(doc) as T];
  }

  static Object _normalizeDoc(Object doc) {
    final dynamic source = doc;
    final data = source.data as Map<String, dynamic>;
    var changed = false;
    final normalized = <String, dynamic>{};
    for (final entry in data.entries) {
      final value = entry.value;
      if (_kTimestampKeys.contains(entry.key) && value is int) {
        normalized[entry.key] = DateTime.fromMillisecondsSinceEpoch(
          value * 1000,
          isUtc: true,
        ).toIso8601String();
        changed = true;
      } else {
        normalized[entry.key] = value;
      }
    }
    if (!changed) return doc;

    if (doc is CloudflareDocument) {
      return CloudflareDocument(
        $id: doc.$id,
        $sequence: doc.$sequence,
        $collectionId: doc.$collectionId,
        $databaseId: doc.$databaseId,
        $createdAt: doc.$createdAt,
        $updatedAt: doc.$updatedAt,
        $permissions: doc.$permissions,
        data: normalized,
      );
    }
    if (doc is models.Document) {
      return models.Document(
        $id: doc.$id,
        $sequence: doc.$sequence,
        $collectionId: doc.$collectionId,
        $databaseId: doc.$databaseId,
        $createdAt: doc.$createdAt,
        $updatedAt: doc.$updatedAt,
        $permissions: doc.$permissions,
        data: normalized,
      );
    }
    throw ArgumentError.value(doc, 'doc', 'Unsupported document type');
  }
}
