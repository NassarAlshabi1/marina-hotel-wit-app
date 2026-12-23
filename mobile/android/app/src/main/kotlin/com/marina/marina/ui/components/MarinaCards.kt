package com.marina.marina.ui.components

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedCard
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaRadius
import com.marina.marina.ui.theme.MarinaSpacing

/**
 * Unified card system (phase two). One card, four shapes by function:
 * section panels 16dp, list/stat cards 12dp, inner cells 8dp, hero 16dp
 * (radius capped at the panel token — no over-rounding).
 * Quiet 1dp border, no shadow by default; a caller may opt into a raised
 * elevation (owner directive 2026-12-16 for the payment screen cards).
 * Content padding stays with the caller: 16dp for sections, 12dp for lists.
 */
enum class MarinaCardVariant(val cornerRadiusDp: Int) {
    Section(16),
    List(12),
    Cell(8),
    Hero(16)
}

/** Semantic tones shared by chips, stat cards and status surfaces. */
enum class MarinaTone {
    Primary, Success, Warning, Danger, Neutral;

    /** Strong tone for text/icons on a plain surface (readable in both themes). */
    val strong: Color
        @Composable get() = when (this) {
            Primary -> MaterialTheme.colorScheme.primary
            Success -> MaterialTheme.colorScheme.tertiary
            // Brass `secondary` is decorative only; warning text uses the
            // readable warning tone in both themes.
            Warning -> AppColors.WarningColor
            Danger -> MaterialTheme.colorScheme.error
            Neutral -> MaterialTheme.colorScheme.onSurfaceVariant
        }

    /** Pastel container behind tone content. */
    val container: Color
        @Composable get() = when (this) {
            Primary -> MaterialTheme.colorScheme.primaryContainer
            Success -> MaterialTheme.colorScheme.tertiaryContainer
            Warning -> MaterialTheme.colorScheme.secondaryContainer
            Danger -> MaterialTheme.colorScheme.errorContainer
            Neutral -> MaterialTheme.colorScheme.surfaceVariant
        }

    /** Text/icon color on [container] — bright white in the dark theme. */
    val onContainer: Color
        @Composable get() = when (this) {
            Primary -> MaterialTheme.colorScheme.onPrimaryContainer
            Success -> MaterialTheme.colorScheme.onTertiaryContainer
            Warning -> MaterialTheme.colorScheme.onSecondaryContainer
            Danger -> MaterialTheme.colorScheme.onErrorContainer
            Neutral -> MaterialTheme.colorScheme.onSurface
        }
}

@Composable
fun MarinaCard(
    modifier: Modifier = Modifier,
    variant: MarinaCardVariant = MarinaCardVariant.List,
    containerColor: Color = MaterialTheme.colorScheme.surface,
    borderColor: Color = MaterialTheme.colorScheme.outlineVariant,
    elevationDp: Int = 0,
    onClick: (() -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit
) {
    val shape = RoundedCornerShape(variant.cornerRadiusDp.dp)
    val colors = CardDefaults.outlinedCardColors(containerColor = containerColor)
    val border = BorderStroke(1.dp, borderColor)
    val elevation = CardDefaults.cardElevation(defaultElevation = elevationDp.dp)
    if (onClick != null) {
        OutlinedCard(
            onClick = onClick,
            modifier = modifier,
            shape = shape,
            colors = colors,
            border = border,
            elevation = elevation,
            content = content
        )
    } else {
        OutlinedCard(
            modifier = modifier,
            shape = shape,
            colors = colors,
            border = border,
            elevation = elevation,
            content = content
        )
    }
}

/** Status chip: 8dp corners, tone container, readable label in both themes. */
@Composable
fun MarinaStatusChip(
    text: String,
    tone: MarinaTone,
    modifier: Modifier = Modifier,
    icon: ImageVector? = null
) {
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(MarinaRadius.control))
            .background(tone.container)
            .padding(horizontal = MarinaSpacing.sm, vertical = MarinaSpacing.xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(MarinaSpacing.xs)
    ) {
        if (icon != null) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = tone.onContainer,
                modifier = Modifier.size(14.dp)
            )
        }
        Text(
            text = text,
            color = tone.onContainer,
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.Bold
        )
    }
}

/** Statistic card: surface, quiet border, tone value, secondary label. */
@Composable
fun MarinaStatCard(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
    tone: MarinaTone = MarinaTone.Primary,
    icon: ImageVector? = null,
    large: Boolean = false
) {
    MarinaCard(modifier = modifier) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = MarinaSpacing.card, vertical = if (large) MarinaSpacing.lg else MarinaSpacing.card),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            if (icon != null) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = tone.strong,
                    modifier = Modifier.size(20.dp)
                )
                Spacer(Modifier.height(MarinaSpacing.xs))
            }
            Text(
                text = value,
                color = tone.strong,
                style = if (large) MaterialTheme.typography.titleLarge
                else MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold
            )
            Text(
                text = label,
                color = AppColors.TextSecondary,
                style = MaterialTheme.typography.labelSmall
            )
        }
    }
}

/** Section heading above a card or list: titleMedium, optional subtitle/action. */
@Composable
fun MarinaSectionHeader(
    title: String,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    action: @Composable (() -> Unit)? = null
) {
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            if (subtitle != null) {
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextSecondary
                )
            }
        }
        if (action != null) action()
    }
}

/**
 * لون نص بلاطة الغرفة فوق تعبئة حالة: الأبيض أو الأسود أيهما أعلى
 * تبايناً. ألوان الحالة الستة الأصلية لا تُمس، لكن الأبيض فوق
 * الفاتح منها غير مقروء (شاغرة 3.30، صيانة 2.37، تنبيه 2.16،
 * غير مسجلة 1.88، محجوزة 4.23) فيأخذ نصاً داكناً، ومتأخرة
 * #C62828 وحدها تبقى بيضاء (5.62). كل الستة ≥4.5 بالاختيار هذا
 * (مختبَر في RoomTileContrastTest).
 */
fun roomTileContentColor(fill: Color): Color {
    fun contrast(a: Color, b: Color): Double {
        val light = maxOf(a.luminance(), b.luminance()).toDouble()
        val dark = minOf(a.luminance(), b.luminance()).toDouble()
        return (light + 0.05) / (dark + 0.05)
    }
    return if (contrast(Color.Black, fill) >= contrast(Color.White, fill)) {
        Color.Black
    } else {
        Color.White
    }
}

/**
 * Room tile shared by dashboard and rooms: saturated status fill (the
 * owner's six original colors, unchanged) with a number/label in
 * [contentColor] — dark text on the light fills, white only where the
 * fill is dark enough (see [roomTileContentColor]).
 */
@Composable
fun MarinaRoomTile(
    roomNumber: String,
    containerColor: Color,
    modifier: Modifier = Modifier,
    statusLabel: String? = null,
    // Optional price under the status, in flow — never an overlay, so
    // Cairo's line box cannot collide with the status text.
    priceLabel: String? = null,
    contentColor: Color = roomTileContentColor(containerColor),
    // Optional smaller room-number size (Dashboard board); null keeps
    // the titleMedium default so other callers are unchanged.
    roomNumberFontSize: TextUnit? = null,
    onClick: (() -> Unit)? = null
) {
    val tileModifier = modifier
        .clip(RoundedCornerShape(MarinaRadius.card))
        .background(containerColor)
    val content: @Composable () -> Unit = {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = MarinaSpacing.sm, vertical = MarinaSpacing.sm),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(2.dp)
        ) {
            Text(
                text = roomNumber,
                color = contentColor,
                style = MaterialTheme.typography.titleMedium,
                fontSize = roomNumberFontSize ?: TextUnit.Unspecified,
                lineHeight = roomNumberFontSize?.let { it * 1.3f }
                    ?: TextUnit.Unspecified,
                fontWeight = FontWeight.Bold
            )
            if (statusLabel != null) {
                Text(
                    text = statusLabel,
                    color = contentColor,
                    style = MaterialTheme.typography.labelSmall,
                    maxLines = 1
                )
            }
            if (priceLabel != null) {
                Text(
                    text = priceLabel,
                    color = contentColor.copy(alpha = 0.85f),
                    style = MaterialTheme.typography.labelSmall,
                    maxLines = 1
                )
            }
        }
    }
    val clickableModifier = if (onClick != null) {
        tileModifier.clickable(onClick = onClick)
    } else {
        tileModifier
    }
    Box(modifier = clickableModifier) { content() }
}
