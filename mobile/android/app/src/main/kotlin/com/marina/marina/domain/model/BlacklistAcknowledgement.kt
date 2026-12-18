package com.marina.marina.domain.model

import com.marina.marina.domain.util.BlacklistNameMatcher

/**
 * إقرار موثّق بمراجعة تنبيه Blacklist عند حفظ حجز (فحص #1):
 * زر «متابعة الحجز» في حوار التأكيد = إقرار يُحفظ في تدقيق
 * audit_logs (مزامَن) بمفتاح bookingUuid × blacklistUuid حصرًا
 * (مبدأ المالك: ربط بالUUID لا id الرقمي)، مع المستخدم والوقت
 * والمستوى والملخص واسم النزيل المطبّع لحظة الإقرار.
 *
 * منع التكرار: تعديل الحجز نفسه لا يعيد التنبيه لنفس السجل إن بقي
 * الاسم المطبّع كما هو ولم يرتفع المستوى ولم تظهر مطابقة هوية/هاتف
 * جديدة؛ أي تغيّر من ذلك يعيد التنبيه (انظر BlacklistAckPolicy).
 */
data class BlacklistAcknowledgement(
    val bookingUuid: String,
    val blacklistUuid: String,
    val level: BlacklistNameMatcher.Level,
    val summary: String,
    val guestNameNormalized: String,
    val identityMatch: Boolean = false,
    val phoneMatch: Boolean = false,
    val performedBy: String = "",
    val timestampMillis: Long = 0L
)
