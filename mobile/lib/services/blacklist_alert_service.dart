import '../repositories/blacklist_repository.dart';
import 'blacklist_ack_store.dart';
import 'blacklist_name_matcher.dart';
import 'sync_notification_manager.dart';

/// تنبيه أمني عند تسجيل اسم يشبه سجل Blacklist في الحجوزات.
///
/// المحرك [BlacklistNameMatcher] بعقده النهائي الموحّد حرفيًا مع
/// Kotlin: تصنيف بالعدد الفعّال (عبر المواضع نصفًا) ≥4 مرتفع جدًا،
/// ≥3 مرتفع، ≥2 مراجعة، ≥1 ضعيف لا يُنبّه؛ هوية = مرتفع جدًا
/// مستقل، هاتف = مرتفع على الأقل. التشابه ليس إثبات هوية ولا
/// يمنع الحجز أبدًا.
///
/// منع التكرار: إشعار واحد لكل (bookingUuid × blacklistUuid) ما لم
/// يرتفع المستوى، عبر [BlacklistAckStore] المحلي (Kotlin يسجّل في
/// audit_logs المزامَن — فرق تخزين لا فرق مستوى) — الربط بالUUID
/// حصرًا. لا أسماء
/// في نص الإشعار (شاشة قفل) ولا في أي log.
///
/// القاعدة الذهبية: التنبيه لا يكسر مسار الحجز أبدًا — أي خطأ
/// يُبتلع بصمت وتُعاد النتيجة المتاحة.
class BlacklistAlertService {
  BlacklistAlertService(this._repository, {BlacklistAckStore? ackStore})
    : _ackStore = ackStore ?? BlacklistAckStore();

  final BlacklistRepository _repository;
  final BlacklistAckStore _ackStore;

  /// يرسل إشعارًا واحدًا عن التطابقات الجديدة (غير المُشعَرة من
  /// قبل لهذا الحجز والسجل والمستوى) ويعيد التطابقات التي أُشعر
  /// عنها الآن. بلا [bookingUuid] لا يمكن منع التكرار فيُشعر دائمًا.
  Future<List<BlacklistMatch>> notifyMatches({
    required List<BlacklistMatch> matches,
    String? bookingUuid,
    String? roomNumber,
  }) async {
    try {
      final fresh = <BlacklistMatch>[];
      for (final match in matches) {
        if (bookingUuid != null &&
            await _ackStore.wasNotified(
              bookingUuid: bookingUuid,
              blacklistUuid: match.entry.uuidKey,
              level: match.result.level,
            )) {
          continue;
        }
        fresh.add(match);
      }
      if (fresh.isEmpty) return const [];

      final top = fresh.first.result;
      final roomSuffix = roomNumber != null && roomNumber.isNotEmpty
          ? ' لغرفة $roomNumber'
          : '';
      final bookingSuffix = bookingUuid != null ? ':$bookingUuid' : '';
      try {
        await SyncNotificationManager.instance.showSystemNotification(
          title: 'تحذير أمني — تنبيه Blacklist (${top.level.label})',
          body:
              '${fresh.length} تطابق محتمل$roomSuffix'
              ' يحتاج مراجعة. التشابه ليس إثباتًا للهوية — '
              'راجع تفاصيل الحجز قبل أي إجراء.',
          payload: 'blacklist:${fresh.first.entry.uuidKey}$bookingSuffix',
        );
      } catch (_) {
        // فشل الإشعار لا يلغي التنبيه: الحوار والمؤشر القائم باقيان،
        // ويُسجَّل الإشعار منعًا لتكرار المحاولة عند كل حفظ.
      }
      if (bookingUuid != null) {
        for (final match in fresh) {
          await _ackStore.markNotified(
            bookingUuid: bookingUuid,
            blacklistUuid: match.entry.uuidKey,
            level: match.result.level,
          );
        }
      }
      return fresh;
    } catch (_) {
      return const [];
    }
  }

  /// توافق مع المستدعين القدامى: يفحص وينبّه ويعيد أعلى سجل مطابق
  /// أو `null`. [bookingId] الرقمي لم يعد يُستخدم هويةً لأي شيء —
  /// منع التكرار بـ[bookingUuid] حصرًا.
  Future<BlacklistEntry?> notifyIfBlacklisted({
    required String guestName,
    int? bookingId,
    String? bookingUuid,
    String? roomNumber,
    String? nationalId,
    String? phone,
  }) async {
    try {
      final matches = await _repository.findBlacklistMatches(
        guestName,
        nationalId: nationalId,
        phone: phone,
      );
      if (matches.isEmpty) return null;
      await notifyMatches(
        matches: matches,
        bookingUuid: bookingUuid,
        roomNumber: roomNumber,
      );
      return matches.first.entry;
    } catch (_) {
      return null;
    }
  }
}
