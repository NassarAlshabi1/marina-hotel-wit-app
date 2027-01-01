package com.marina.marina.domain.util

/**
 * Business-rule source of truth for the free-text status strings stored on
 * rooms/bookings/employees (Arabic + English, mixed casing/whitespace in the
 * data). Ported 1:1 from the Flutter app's `lib/utils/status_utils.dart` so
 * both clients agree on what "occupied"/"active"/"terminated" mean.
 */
object StatusUtils {

    private fun normalize(status: String): String = status.trim().lowercase()

    private val availableRoomStatuses = setOf(
        "شاغرة", "شاغره", "متاحة", "متاح", "available", "vacant", "empty"
    ).map(::normalize).toSet()

    private val occupiedRoomStatuses = setOf(
        "محجوزة", "محجوز", "مشغولة", "occupied", "محجوز temporarily", "نشط", "active", "مؤقت", "provisional"
    ).map(::normalize).toSet()

    /** ولا تُعدّ مشغولة أبداً — Dart status_utils.dart l.105-110 (استبعاد صريح). */
    private val completedRoomStatuses = setOf(
        "مكتمل", "مكتملة", "completed", "checked_out", "checked out"
    ).map(::normalize).toSet()

    private val maintenanceRoomStatuses = setOf(
        "صيانة", "maintenance", "under_maintenance", "under maintenance"
    ).map(::normalize).toSet()

    private val activeBookingStatuses = setOf(
        "محجوزة", "محجوز", "نشط", "active", "confirmed", "قيد الحجز", "in_progress", "مؤقت", "provisional"
    ).map(::normalize).toSet()

    private val activeEmployeeStatuses = setOf("نشط", "active").map(::normalize).toSet()

    private val terminatedEmployeeStatuses = setOf(
        // «فصل» هو نوع الإنهاء في حوار شاشة الموظفين نفسه؛ غيابه كان
        // يجعل canonicalEmployeeStatus يحوّله إلى inactive فلا يظهر
        // الموظف المفصول في فلتر «منتهية خدمتهم».
        "فصل", "مفصول", "terminated", "استقالة", "resigned", "استغناء", "laid_off"
    ).map(::normalize).toSet()

    fun isRoomAvailable(status: String): Boolean = availableRoomStatuses.contains(normalize(status))

    /**
     * ✅ نظير Dart `StatusUtils.isRoomOccupied` (status_utils.dart l.103-113) حرفياً:
     * **استبعاد صريح أولاً** لـ«مكتمل/مكتملة/completed/checked_out/checked out»
     * ثم فحص مجموعة المشغولة.
     *
     * ملاحظة صدق (قِيست في 2026-10-07): المجموعة [occupiedRoomStatuses] عندنا
     * مطابقة حرفياً لمجموعة Dart، وهذه الحالات الأربع ليست فيها اليوم — فالسلوك
     * **متطابق فعلاً**. الاستبعاد هنا حماية بنيوية (لو أُضيفت حالة مكتملة إلى
     * المجموعة يوماً لا ينقلب المعنى) + إغلاق الفجوة الموثّقة في
     * `docs/android-epoch-unit-parity.md` §5 بعقد اختباري يقارن المجموعتين
     * بالمرجع الدارتي.
     */
    fun isRoomOccupied(status: String): Boolean {
        val normalized = normalize(status)
        if (normalized in completedRoomStatuses) return false
        return occupiedRoomStatuses.contains(normalized)
    }

    /** Dart `StatusUtils.roomStatusForOccupancy` (status_utils.dart l.202-208). */
    fun roomStatusForOccupancy(occupied: Boolean): String = if (occupied) "محجوزة" else "شاغرة"

    fun isRoomUnderMaintenance(status: String): Boolean = maintenanceRoomStatuses.contains(normalize(status))
    fun isBookingActive(status: String): Boolean = activeBookingStatuses.contains(normalize(status))

    /** حالة مكتملة صريحة — تجميد التسوية ولو غاب `actual_checkout`. */
    fun isBookingCompleted(status: String): Boolean =
        normalize(status) in completedRoomStatuses

    private val cancelledBookingStatuses = setOf(
        "ملغي", "ملغى", "cancelled", "canceled"
    ).map(::normalize).toSet()

    /** حالة إلغاء بأي صيغها المخزنة (شاشة التعديل «ملغي» والسحب «ملغى»). */
    fun isBookingCancelled(status: String): Boolean =
        normalize(status) in cancelledBookingStatuses
    fun isEmployeeActive(status: String): Boolean = activeEmployeeStatuses.contains(normalize(status))
    fun isEmployeeTerminated(status: String): Boolean = terminatedEmployeeStatuses.contains(normalize(status))

    /** Dart canonicalEmployeeStatus (status_utils.dart l.147-166). */
    fun canonicalEmployeeStatus(status: String): String = when {
        isEmployeeActive(status) -> "active"
        normalize(status) == normalize("فصل") || normalize(status) == normalize("مفصول") ||
            normalize(status) == "terminated" -> "terminated"
        normalize(status) == normalize("استقالة") || normalize(status) == "resigned" -> "resigned"
        normalize(status) == normalize("استغناء") || normalize(status) == "laid_off" -> "laid_off"
        normalize(status) == normalize("مجمد") || normalize(status) == "frozen" -> "frozen"
        else -> "inactive"
    }

    /** Dart employeeStatusLabel (status_utils.dart l.126-144) — Arabic display. */
    fun employeeStatusLabel(status: String): String = when {
        isEmployeeActive(status) -> "نشط"
        normalize(status) == normalize("فصل") || normalize(status) == normalize("مفصول") ||
            normalize(status) == "terminated" -> "مفصول"
        normalize(status) == normalize("استقالة") || normalize(status) == "resigned" -> "استقالة"
        normalize(status) == normalize("استغناء") || normalize(status) == "laid_off" -> "استغناء"
        normalize(status) == normalize("مجمد") || normalize(status) == "frozen" -> "مجمد"
        else -> "غير نشط"
    }

    /** Dart canonicalToArabic (status_utils.dart l.168+). */
    fun canonicalToArabic(canonical: String): String = when (canonical) {
        "active" -> "نشط"
        "terminated" -> "مفصول"
        "resigned" -> "استقالة"
        "laid_off" -> "استغناء"
        "frozen" -> "مجمد"
        else -> "غير نشط"
    }
}
