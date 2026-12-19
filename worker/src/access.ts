// ═══════════════════════════════════════════════════════════════
//  access.ts — مصفوفة عزل الأدوار خادمياً (مراجعة 2026-12-18، بند 4)
//
//  قبل هذا الملف كان أي دور مصادَق (staff) يسحب كل الكيانات بما فيها
//  app_users بكلمات مرورها، ويدفع أي كيان (يزرع مديراً)، ويستدعي
//  الترحيل الخام INSERT OR REPLACE، ويقرأ توكنات FCM كلها.
//
//  المصفوفة (دور × كيان × عملية):
//    admin / manager : كل الكيانات سحباً ودفعاً + migrate + tokens.
//                      حساب خدمة المزامنة على الأجهزة مدير، فتقييد
//                      الباقي لا يكسر مزامنة أجهزة مشروعة.
//    staff (وكل دور غير معروف — الأقل امتيازاً):
//                      الكيانات التشغيلية اليومية سحباً ودفعاً فقط.
//                      الكيانات الحساسة أدناه محجوبة سحباً ودفعاً،
//                      وmigrate/tokens ممنوعة (403).
//
//  الكيانات الحساسة: حسابات الدخول (app_users)، الرواتب
//  (salary_*)، سجل التدقيق (audit_logs — حمولاته قد تحمل قيماً
//  حساسة)، وdevices دفعاً (هوية جهاز/FCM لا يعبث بها موظف؛
//  التسجيل الشرعي يمر بـPOST /api/devices/register، والسحب
//  مستبعد أصلاً بقرار المالك).
//
//  الاعتمادات: password_hash لا يغادر الخادم أبداً (ليس عموداً
//  متزامناً أصلاً — حجب دفاعي). app_users.password هو هاش كلمة
//  المرور المتزامن الذي تحتاجه الأجهزة للدخول المحلي، فيبقى
//  لمدير/مشرف (خدمة المزامنة) وحده ويُحجب عن كل سحب/نتيجة لغيرهما
//  — حجبه عن المدير نفسه يكسر انتشار الحسابات بين الأجهزة.
//  حمولات التدقيق (sync_log/sync_conflicts) تُنقّى دائماً.
// ═══════════════════════════════════════════════════════════════

/** أدوار الامتياز: مدير/مشرف. كل ما عداها يُعامل كموظف (الأقل امتيازاً). */
export function isPrivilegedRole(role: string | undefined | null): boolean {
  return role === 'admin' || role === 'manager';
}

/** كيانات لا يسحبها ولا يدفعها إلا مدير/مشرف. */
export const PRIVILEGED_ONLY_ENTITIES: ReadonlySet<string> = new Set([
  'app_users',
  'salary_cycles',
  'salary_payments',
  'salary_withdrawals',
  'salary_carry_over_logs',
  'audit_logs',
  'devices',
  // ✅ (2026-12-19) هويات النزلاء والنقد والقائمة السوداء: كانت
  // متاحة لأي staff مصادَق سحباً ودفعاً. أجهزة الفندق تزامن بحساب
  // خدمة مدير فلا تنكسر، وحساب staff البشري لا يحتاج نسخة كاملة.
  'guest_infos',
  'cash_transactions',
  'blacklist',
]);

/**
 * ✅ (2026-12-19) علامات أجهزة اختبار/CI لا تُسجَّل في الإنتاج:
 * Robolectric والمحاكيات كانت تكتب صفوف devices إنتاجية. علامات
 * قوية فقط (اسم محاكي صريح) حتى لا تُرفض أجهزة حقيقية بموديل غريب.
 */
const TEST_DEVICE_MARKERS = [
  'robolectric',
  'sdk_gphone',
  'emulator',
  'goldfish',
  'ranchu',
  'generic_x86',
  'vbox86p',
];

export function isTestDeviceIdentity(
  ...parts: Array<string | undefined | null>
): boolean {
  const haystack = parts
    .filter((x): x is string => typeof x === 'string')
    .join(' ')
    .toLowerCase();
  return TEST_DEVICE_MARKERS.some((m) => haystack.includes(m));
}

export function canPullEntity(role: string | undefined | null, entity: string): boolean {
  return isPrivilegedRole(role) || !PRIVILEGED_ONLY_ENTITIES.has(entity);
}

export function canPushEntity(role: string | undefined | null, entity: string): boolean {
  return isPrivilegedRole(role) || !PRIVILEGED_ONLY_ENTITIES.has(entity);
}

/** الترحيل الخام وتوكنات FCM: مدير/مشرف فقط. */
export function canUsePrivilegedEndpoint(role: string | undefined | null): boolean {
  return isPrivilegedRole(role);
}

/**
 * نسخة من الصف صالحة للمغادرة إلى عميل بهذا الدور:
 * password_hash محذوف دائماً، وpassword محذوف لغير المدير/المشرف.
 * لا يعدّل الصف الأصلي.
 */
export function sanitizeRecordForRole<T extends Record<string, unknown>>(
  record: T,
  role: string | undefined | null
): T {
  if (!('password_hash' in record) && (isPrivilegedRole(role) || !('password' in record))) {
    return record;
  }
  const copy: Record<string, unknown> = { ...record };
  delete copy.password_hash;
  if (!isPrivilegedRole(role)) delete copy.password;
  return copy as T;
}

/**
 * تنقية حمولة تدقيق (sync_log/sync_conflicts): الاعتمادات لا تُخزَّن
 * في سجلات يقرأها مشرفون لاحقاً — بلا استثناء دور.
 */
export function sanitizeAuditPayload(payload: unknown): unknown {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return payload;
  }
  const record = payload as Record<string, unknown>;
  if (!('password' in record) && !('password_hash' in record)) return payload;
  const copy: Record<string, unknown> = { ...record };
  delete copy.password;
  delete copy.password_hash;
  return copy;
}
