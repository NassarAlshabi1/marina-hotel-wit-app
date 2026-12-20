package com.marina.marina.presentation.guests

import com.marina.marina.domain.model.Booking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * تجميع/بحث ضيوف الحجوزات النشطة — نظير `_groupGuestsFromBookings`
 * و`_filterGuests` في settings_guests.dart.
 */
class GuestGroupingTest {

    private fun booking(
        id: Long,
        name: String = "أحمد محمد",
        phone: String = "777123456",
        room: String = "103",
        status: String = "محجوزة",
        checkin: String = "2026-12-01T10:00:00",
        email: String? = null,
        nationality: String = "يمني",
        idType: String = "بطاقة شخصية",
        idNumber: String = "",
        idIssueDate: String? = null,
        idIssuePlace: String? = null,
        address: String? = null
    ) = Booking(
        id = id,
        roomNumber = room,
        guestName = name,
        guestPhone = phone,
        guestEmail = email,
        guestNationality = nationality,
        guestIdType = idType,
        guestIdNumber = idNumber,
        guestIdIssueDate = idIssueDate,
        guestIdIssuePlace = idIssuePlace,
        guestAddress = address,
        checkinDate = checkin,
        status = status,
        localUuid = "uuid-$id"
    )

    @Test
    fun groupsByTrimmedNameAndPhone() {
        val guests = GuestGrouping.group(
            listOf(
                booking(1, name = " أحمد محمد ", phone = " 777123456 "),
                booking(2, room = "104"),
                booking(3, phone = "777999888")
            )
        )
        assertEquals(2, guests.size)
        val ahmed = guests.first { it.phone.trim() == "777123456" }
        assertEquals(2, ahmed.bookings.size)
        assertEquals(listOf("103", "104"), ahmed.activeRoomNumbers)
    }

    @Test
    fun inactiveBookingsAreExcluded() {
        val guests = GuestGrouping.group(
            listOf(
                booking(1, status = "مكتمل"),
                booking(2, name = "سارة علي", status = "active"),
                booking(3, name = "خالد عمر", status = "ملغي")
            )
        )
        assertEquals(listOf("سارة علي"), guests.map { it.name })
    }

    @Test
    fun emptyFieldsAreFilledFromLaterBookings() {
        val guests = GuestGrouping.group(
            listOf(
                booking(1, email = "", nationality = "", idNumber = ""),
                booking(
                    2,
                    room = "105",
                    email = "ahmed@example.com",
                    nationality = "يمني",
                    idNumber = "123456",
                    idIssueDate = "2020-01-01",
                    idIssuePlace = "صنعاء",
                    address = "شارع الزبيري"
                )
            )
        )
        val guest = guests.single()
        assertEquals("ahmed@example.com", guest.email)
        assertEquals("يمني", guest.nationality)
        assertEquals("123456", guest.idNumber)
        assertEquals("2020-01-01", guest.idIssueDate)
        assertEquals("صنعاء", guest.idIssuePlace)
        assertEquals("شارع الزبيري", guest.address)
    }

    @Test
    fun bookingsAndGuestsSortedByLatestCheckinDesc() {
        val guests = GuestGrouping.group(
            listOf(
                booking(1, checkin = "2026-12-01T10:00:00"),
                booking(2, room = "104", checkin = "2026-12-10T10:00:00"),
                booking(
                    3,
                    name = "سارة علي",
                    phone = "777000111",
                    checkin = "2026-12-05T10:00:00"
                )
            )
        )
        assertEquals("أحمد محمد", guests.first().name)
        assertEquals(listOf(2L, 1L), guests.first().bookings.map { it.id })
        assertEquals("سارة علي", guests.last().name)
    }

    @Test
    fun searchMatchesNamePhoneEmailNationalityAndRoom() {
        val guests = GuestGrouping.group(
            listOf(
                booking(1, email = "Ahmed@Example.com"),
                booking(
                    2,
                    name = "John Smith",
                    phone = "777000222",
                    room = "210",
                    nationality = "أمريكي"
                )
            )
        )
        fun names(query: String) =
            GuestGrouping.filter(guests, query).map { it.name }

        assertEquals(2, GuestGrouping.filter(guests, "").size)
        assertEquals(listOf("أحمد محمد"), names("أحمد"))
        assertEquals(listOf("أحمد محمد"), names("777123"))
        assertEquals(listOf("أحمد محمد"), names("ahmed@example"))
        assertEquals(listOf("John Smith"), names("أمريكي"))
        assertEquals(listOf("John Smith"), names("john"))
        assertEquals(listOf("John Smith"), names("210"))
        assertTrue(names("غير موجود").isEmpty())
    }

    @Test
    fun formatDateMatchesDart() {
        assertEquals("1/12/2026", GuestGrouping.formatDate("2026-12-01T10:00:00"))
        assertEquals("غير معروف", GuestGrouping.formatDate("غير معروف"))
    }
}
