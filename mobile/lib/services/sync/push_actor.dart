// ══════════════════════════════════════════════════════════════════
//  push_actor.dart — منفّذ عملية الرفع من جلسة app_users الحالية
//
//  الجلسة محفوظة وتعمل أوفلاين بالصلاحيات الأخيرة (قرار المالك)،
//  وحارس الجلسة (app_user_session_guard + مراقبة auth_provider)
//  يقطعها فور وصول سحب/تعطيل بالمزامنة. هذه القراءة هي مصدر
//  نسبة عمليات الرفع: تُقرأ عند إدراج العملية في outbox
//  (OutboxDao.merge/mergeBatch) فتُنسب لمنشئها وحده — صف إرثي
//  بلا ختم يُرسل بلا actor ولا يُنسب لجلسة الإرسال (تكافؤ
//  Kotlin: لا غسل لنسبة عملية قد تكون لمن سُحبت صلاحيته).
//
//  الهوية من الجلسة البشرية النشطة فعلياً (PaymentSessionContext،
//  تُمسح عند الخروج/قطع الجلسة) مطابقةً للجلسة المحفوظة
//  (current_user) التي تحمل credentials_version الحالي — جلسة
//  محفوظة بلا دخول نشط (قبل الاستعادة/بعد خروج) لا تُنسب
//  إليها عملية. غياب جلسة بشرية متزامنة — admin ثابت بلا
//  cloud_user_id، أو بلا دخول، أو تخزين تالف/غير مهيأ — يعيد
//  null: العملية تسافر بلا actor ولا تُخترع هوية.
// ══════════════════════════════════════════════════════════════════

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/safe_prefs.dart';
import '../payment_session_context.dart';
import 'sync_closure_policy.dart' show PushActor;

/// مفتاح جلسة المستخدم المحفوظة — نفس `AuthLocalStore._kCurrentUser`
/// (خاص هناك؛ القيمة عقد تخزين ثابت لا تتغير).
const String currentUserSessionKey = 'current_user';

/// actor جلسة `app_users` الحالية، أو null بلا هوية متزامنة.
/// فشل قراءة التخزين لا يُفشل الحفظ المحلي ولا الرفع أبداً.
Future<PushActor?> currentPushActor() async {
  if (!PaymentSessionContext.isActive) return null;
  final activeUuid = PaymentSessionContext.cloudUserId?.trim() ?? '';
  if (activeUuid.isEmpty) return null;
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(currentUserSessionKey);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final actor = PushActor.fromSessionJson(
      decoded.map((key, value) => MapEntry(key.toString(), value)),
    );
    // الجلسة المحفوظة يجب أن تكون جلسة النشط نفسه — اختلافهما
    // يعني لقطة قديمة/مبدّلة، فلا نسبة مخترعة.
    if (actor == null || actor.appUserUuid != activeUuid) return null;
    return actor;
  } catch (_) {
    // بلا جلسة قابلة للقراءة = بلا actor (لا تخمين).
    return null;
  }
}
