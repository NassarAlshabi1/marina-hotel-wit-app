package com.marina.marina.domain.util

/**
 * تطبيع هوية/هاتف قبل مقارنة Blacklist (فحص #10) وإخفاء جزئي
 * للعرض على غير المدير/المشرف (فحص #7). دوال نقية قابلة للاختبار.
 *
 * عقد التطبيع (Dart يطابقه):
 * - أرقام عربية مشرقية ٠-٩ ومشرقية فارسية ۰-۹ ← أرقام لاتينية.
 * - الهاتف: أرقام فقط، حذف بادئة 00 الدولية، حذف صفر افتتاحي واحد،
 *   وإلحاق بادئة اليمن 967 لرقم محلي من 9 أرقام. لا يُعدّ مطابقًا
 *   إلا بطول مطبّع ≥9 (أقصر من ذلك ضجيج لا دليل).
 * - الهوية: أرقام وحروف لاتينية كبيرة فقط بلا مسافات/شرطات،
 *   ولا تُعدّ مطابقة إلا بطول مطبّع ≥4.
 */
object BlacklistContactNormalizer {

    fun normalizePhone(raw: String?): String {
        if (raw.isNullOrBlank()) return ""
        var digits = toAsciiDigits(raw).filter { it.isDigit() }
        if (digits.startsWith("00") && digits.length > 2) {
            digits = digits.substring(2)
        }
        if (digits.startsWith("967")) return digits
        if (digits.startsWith("0")) digits = digits.trimStart('0')
        if (digits.length == 9) return "967$digits"
        return digits
    }

    fun phonesMatch(a: String?, b: String?): Boolean {
        val na = normalizePhone(a)
        val nb = normalizePhone(b)
        return na.length >= 9 && na == nb
    }

    fun normalizeNationalId(raw: String?): String {
        if (raw.isNullOrBlank()) return ""
        return toAsciiDigits(raw)
            .filter { it.isDigit() || it in 'a'..'z' || it in 'A'..'Z' }
            .uppercase()
    }

    fun nationalIdsMatch(a: String?, b: String?): Boolean {
        val na = normalizeNationalId(a)
        val nb = normalizeNationalId(b)
        return na.length >= 4 && na == nb
    }

    private fun toAsciiDigits(raw: String): String = buildString(raw.length) {
        for (c in raw) {
            append(
                when (c) {
                    in '٠'..'٩' -> '0' + (c - '٠')
                    in '۰'..'۹' -> '0' + (c - '۰')
                    else -> c
                }
            )
        }
    }
}

/**
 * إخفاء جزئي لبيانات سجل Blacklist الحساسة عن غير المدير/المشرف
 * (فحص #7): يبقى ما يكفي للمراجعة (وجود القيمة وآخر رقمين/حرفين)
 * دون كشف الهوية/الهاتف/سبب الإدراج كاملًا لأي bookings.create.
 */
object BlacklistPrivacy {

    fun maskNationalId(raw: String?, canViewSensitive: Boolean): String? {
        if (raw.isNullOrBlank()) return null
        if (canViewSensitive) return raw
        val normalized = BlacklistContactNormalizer.normalizeNationalId(raw)
        if (normalized.length <= 2) return "••"
        return "•••" + normalized.takeLast(2)
    }

    fun maskPhone(raw: String?, canViewSensitive: Boolean): String? {
        if (raw.isNullOrBlank()) return null
        if (canViewSensitive) return raw
        val normalized = BlacklistContactNormalizer.normalizePhone(raw)
        if (normalized.length <= 2) return "••"
        return "•••" + normalized.takeLast(2)
    }

    fun maskReason(raw: String?, canViewSensitive: Boolean): String? {
        if (raw.isNullOrBlank()) return null
        return if (canViewSensitive) raw else "سبب محجوب — يظهر للمدير/المشرف"
    }

    /** الملاحظات حساسة كالسبب: لا تظهر خامًا لغير المدير/المشرف. */
    fun maskNotes(raw: String?, canViewSensitive: Boolean): String? {
        if (raw.isNullOrBlank()) return null
        return if (canViewSensitive) raw else "ملاحظات محجوبة — تظهر للمدير/المشرف"
    }
}
