package com.marina.marina.ui.components

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.marina.marina.domain.model.RoomWithPaymentStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * تباين بلاطات الغرف: ألوان الحالة الستة الأصلية ثابتة لا تُمس،
 * ولون النص المختار فوق كل تعبئة يحقق ≥4.5:1 (الأبيض وحده كان
 * يسقط في خمس منها: 1.88–4.23).
 */
class RoomTileContrastTest {
    private fun contrast(a: Color, b: Color): Double {
        val light = maxOf(a.luminance(), b.luminance()).toDouble()
        val dark = minOf(a.luminance(), b.luminance()).toDouble()
        return (light + 0.05) / (dark + 0.05)
    }

    @Test
    fun `owner status colors are unchanged`() {
        assertEquals(Color(0xFF43A047), RoomWithPaymentStatus.VacantColor)
        assertEquals(Color(0xFFE53935), RoomWithPaymentStatus.OccupiedColor)
        assertEquals(Color(0xFFFB8C00), RoomWithPaymentStatus.MaintenanceColor)
        assertEquals(Color(0xFFFF9800), RoomWithPaymentStatus.LatePaymentColor)
        assertEquals(Color(0xFFC62828), RoomWithPaymentStatus.OverdueColor)
        assertEquals(Color(0xFFBDBDBD), RoomWithPaymentStatus.UnregisteredColor)
    }

    @Test
    fun `tile text reaches 4_5 on every status fill`() {
        val fills = listOf(
            "vacant" to RoomWithPaymentStatus.VacantColor,
            "occupied" to RoomWithPaymentStatus.OccupiedColor,
            "maintenance" to RoomWithPaymentStatus.MaintenanceColor,
            "late" to RoomWithPaymentStatus.LatePaymentColor,
            "overdue" to RoomWithPaymentStatus.OverdueColor,
            "unregistered" to RoomWithPaymentStatus.UnregisteredColor
        )
        fills.forEach { (name, fill) ->
            val ratio = contrast(roomTileContentColor(fill), fill)
            assertTrue("$name tile text contrast is $ratio, expected at least 4.5:1", ratio >= 4.5)
        }
    }

    @Test
    fun `dark text on light fills, white only on overdue`() {
        assertEquals(Color.Black, roomTileContentColor(RoomWithPaymentStatus.VacantColor))
        assertEquals(Color.Black, roomTileContentColor(RoomWithPaymentStatus.OccupiedColor))
        assertEquals(Color.Black, roomTileContentColor(RoomWithPaymentStatus.MaintenanceColor))
        assertEquals(Color.Black, roomTileContentColor(RoomWithPaymentStatus.LatePaymentColor))
        assertEquals(Color.Black, roomTileContentColor(RoomWithPaymentStatus.UnregisteredColor))
        assertEquals(Color.White, roomTileContentColor(RoomWithPaymentStatus.OverdueColor))
    }
}
