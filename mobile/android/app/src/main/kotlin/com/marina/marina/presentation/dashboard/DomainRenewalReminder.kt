package com.marina.marina.presentation.dashboard

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.marina.marina.ui.theme.MarinaPalette
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import java.time.LocalDate
import java.time.ZoneId
import java.time.temporal.ChronoUnit

/** تذكير تجديد نطاق المزامنة — يتصاعد كلما اقترب الانتهاء. */
object DomainRenewalReminder {
    const val DOMAIN = "adenmarina.dpdns.org"
    val EXPIRY: LocalDate = LocalDate.of(2027, 9, 28)
    private val ADEN: ZoneId = ZoneId.of("Asia/Aden")

    enum class Level { NONE, INFO, WARNING, URGENT, CRITICAL, EXPIRED }

    data class State(val level: Level, val daysLeft: Long) {
        val visible: Boolean get() = level != Level.NONE
        val message: String
            get() = when (level) {
                Level.NONE -> ""
                Level.EXPIRED ->
                    "انتهى نطاق $DOMAIN في 2027-09-28 — جدّده فورًا عند DigitalPlat حتى لا تتوقف المزامنة"
                Level.CRITICAL ->
                    "تجديد نطاق $DOMAIN عاجل: يتبقى $daysLeft يومًا (ينتهي 2027-09-28) — جدّده الآن عند DigitalPlat"
                Level.URGENT ->
                    "اقترب انتهاء نطاق $DOMAIN: يتبقى $daysLeft يومًا (ينتهي 2027-09-28) — جدّده عند DigitalPlat"
                Level.WARNING ->
                    "تذكير: نطاق $DOMAIN ينتهي بعد $daysLeft يومًا (2027-09-28) — جدّده عند DigitalPlat، وإن تعذّر أنشئ بديلًا واربطه قبل الانتهاء"
                Level.INFO ->
                    "فُتح التجديد المجاني لنطاق $DOMAIN (ينتهي بعد $daysLeft يومًا، 2027-09-28) — جدّده عند DigitalPlat، وإن تعذّر أنشئ نطاقًا بديلًا واربطه قبل الانتهاء"
            }
    }

    fun stateOn(today: LocalDate): State {
        val days = ChronoUnit.DAYS.between(today, EXPIRY)
        val level = when {
            days < 0 -> Level.EXPIRED
            days <= 7 -> Level.CRITICAL
            days <= 30 -> Level.URGENT
            days <= 90 -> Level.WARNING
            days <= 120 -> Level.INFO
            else -> Level.NONE
        }
        return State(level, days)
    }

    fun stateNow(): State = stateOn(LocalDate.now(ADEN))
}

@Composable
fun DomainRenewalReminderCard() {
    val state = remember { DomainRenewalReminder.stateNow() }
    if (!state.visible) return
    val color = domainRenewalColor(
        state.level,
        dark = MaterialTheme.colorScheme.background.luminance() <= 0.5f
    )
    MarinaCard(
        variant = MarinaCardVariant.List,
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(
                imageVector = Icons.Filled.WarningAmber,
                contentDescription = null,
                tint = color,
                modifier = Modifier.size(22.dp)
            )
            Spacer(modifier = Modifier.width(8.dp))
            Text(
                text = state.message,
                color = color,
                fontSize = 13.sp,
                fontWeight = FontWeight.Bold
            )
        }
    }
}

/**
 * Semantic reminder colors readable on the card surface in both themes.
 * The previous fixed hexes (warning #F9A825 on white, dark red/blue on the
 * night surface) fell below 4.5:1; these mirror the color-scheme roles.
 */
internal fun domainRenewalColor(level: DomainRenewalReminder.Level, dark: Boolean): Color =
    when (level) {
        DomainRenewalReminder.Level.EXPIRED,
        DomainRenewalReminder.Level.CRITICAL ->
            if (dark) MarinaPalette.DangerOnDark else MarinaPalette.Danger
        DomainRenewalReminder.Level.URGENT,
        DomainRenewalReminder.Level.WARNING ->
            if (dark) MarinaPalette.Brass else MarinaPalette.Warning
        else -> if (dark) MarinaPalette.InfoOnDark else MarinaPalette.Ocean
    }
