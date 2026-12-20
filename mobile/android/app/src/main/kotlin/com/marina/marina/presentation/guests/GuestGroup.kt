package com.marina.marina.presentation.guests

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.StatusUtils

/**
 * ضيف مجمّع من حجوزاته النشطة — نظير `GuestInfo` في
 * `guest_info.dart` + `_groupGuestsFromBookings` في
 * `settings_guests.dart` حرفياً: لا جدول ضيوف مستقل، الهوية هي
 * (الاسم + الهاتف) بعد قصّ المسافات الطرفية، وحقول الاتصال/الهوية
 * تُستكمل من أي حجز لاحق متى كانت فارغة في الأول.
 */
data class GuestGroup(
    val name: String,
    val phone: String,
    val email: String,
    val nationality: String,
    val idType: String,
    val idNumber: String,
    val idIssueDate: String?,
    val idIssuePlace: String?,
    val address: String?,
    val bookings: List<Booking>
) {
    /** مفتاح التجميع نفسه — هوية مستقرة لبطاقة الضيف في القائمة. */
    val key: String get() = "${name.trim()}_${phone.trim()}"

    val activeBookingsCount: Int
        get() = bookings.count { StatusUtils.isBookingActive(it.status) }

    /** أرقام غرف الحجوزات النشطة: مميزة، غير فارغة، مرتبة (Dart l.282-290). */
    val activeRoomNumbers: List<String>
        get() = bookings
            .filter { StatusUtils.isBookingActive(it.status) }
            .map { it.roomNumber.trim() }
            .filter { it.isNotEmpty() }
            .toSet()
            .sorted()

    /** أحدث حجز (القائمة مرتبة تنازلياً بتاريخ الدخول) — Dart `bookings.first`. */
    val latestBooking: Booking? get() = bookings.firstOrNull()
}

/** تجميع/بحث الضيوف — دوال نقية قابلة للاختبار، نظير Dart حرفياً. */
object GuestGrouping {

    /**
     * نظير `_groupGuestsFromBookings` (settings_guests.dart l.141-203):
     * الحجوزات النشطة فقط، تجميع بمفتاح `الاسم_الهاتف` المقصوص،
     * استكمال الحقول الفارغة من الحجوزات اللاحقة، ترتيب حجوزات كل
     * ضيف تنازلياً بتاريخ الدخول، وترتيب الضيوف تنازلياً بأحدث دخول.
     */
    fun group(bookings: List<Booking>): List<GuestGroup> {
        val byKey = LinkedHashMap<String, MutableGuest>()
        for (booking in bookings) {
            if (!StatusUtils.isBookingActive(booking.status)) continue
            val key = "${booking.guestName.trim()}_${booking.guestPhone.trim()}"
            val existing = byKey[key]
            if (existing == null) {
                byKey[key] = MutableGuest(
                    name = booking.guestName,
                    phone = booking.guestPhone,
                    email = booking.guestEmail.orEmpty(),
                    nationality = booking.guestNationality,
                    idType = booking.guestIdType,
                    idNumber = booking.guestIdNumber,
                    idIssueDate = booking.guestIdIssueDate,
                    idIssuePlace = booking.guestIdIssuePlace,
                    address = booking.guestAddress,
                    bookings = mutableListOf(booking)
                )
            } else {
                existing.bookings.add(booking)
                val email = booking.guestEmail.orEmpty()
                if (existing.email.isEmpty() && email.isNotEmpty()) existing.email = email
                if (existing.nationality.isEmpty() && booking.guestNationality.isNotEmpty()) {
                    existing.nationality = booking.guestNationality
                }
                if (existing.idType.isEmpty() && booking.guestIdType.isNotEmpty()) {
                    existing.idType = booking.guestIdType
                }
                if (existing.idNumber.isEmpty() && booking.guestIdNumber.isNotEmpty()) {
                    existing.idNumber = booking.guestIdNumber
                }
                if (existing.idIssueDate == null && booking.guestIdIssueDate != null) {
                    existing.idIssueDate = booking.guestIdIssueDate
                }
                if (existing.idIssuePlace == null && booking.guestIdIssuePlace != null) {
                    existing.idIssuePlace = booking.guestIdIssuePlace
                }
                if (existing.address == null &&
                    !booking.guestAddress.isNullOrEmpty()
                ) {
                    existing.address = booking.guestAddress
                }
            }
        }
        return byKey.values
            .map { guest ->
                guest.toGroup(
                    guest.bookings.sortedByDescending { it.checkinDate }
                )
            }
            .filter { it.bookings.isNotEmpty() }
            .sortedByDescending { it.bookings.firstOrNull()?.checkinDate.orEmpty() }
    }

    /**
     * نظير `_filterGuests` (settings_guests.dart l.205-221): بحث جزئي
     * في الاسم/البريد/الجنسية بلا حساسية حالة، وفي الهاتف ورقم
     * الغرفة كما هو. استعلام فارغ يعيد القائمة كاملة.
     */
    fun filter(guests: List<GuestGroup>, query: String): List<GuestGroup> {
        if (query.isEmpty()) return guests
        val needle = query.lowercase()
        return guests.filter { guest ->
            guest.name.lowercase().contains(needle) ||
                guest.phone.contains(query) ||
                guest.email.lowercase().contains(needle) ||
                guest.nationality.lowercase().contains(needle) ||
                guest.bookings.any { it.roomNumber.contains(query) }
        }
    }

    /** نظير `_formatDate` (settings_guests.dart l.575-582): `d/m/yyyy`. */
    fun formatDate(dateStr: String): String {
        val datePart = dateStr.substringBefore('T').substringBefore(' ')
        val parts = datePart.split('-')
        if (parts.size != 3) return dateStr
        val year = parts[0].toIntOrNull() ?: return dateStr
        val month = parts[1].toIntOrNull() ?: return dateStr
        val day = parts[2].toIntOrNull() ?: return dateStr
        return "$day/$month/$year"
    }

    private class MutableGuest(
        val name: String,
        val phone: String,
        var email: String,
        var nationality: String,
        var idType: String,
        var idNumber: String,
        var idIssueDate: String?,
        var idIssuePlace: String?,
        var address: String?,
        val bookings: MutableList<Booking>
    ) {
        fun toGroup(sortedBookings: List<Booking>): GuestGroup = GuestGroup(
            name = name,
            phone = phone,
            email = email,
            nationality = nationality,
            idType = idType,
            idNumber = idNumber,
            idIssueDate = idIssueDate,
            idIssuePlace = idIssuePlace,
            address = address,
            bookings = sortedBookings
        )
    }
}
