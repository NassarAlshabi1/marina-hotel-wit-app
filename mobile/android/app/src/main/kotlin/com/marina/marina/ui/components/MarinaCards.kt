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
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.marina.marina.ui.theme.AppColors

/**
 * Unified card system (phase two). One card, four shapes by function:
 * section panels 16dp, list/stat cards 12dp, inner cells 8dp, hero 20dp.
 * Quiet 1dp border, no shadow by default; a caller may opt into a raised
 * elevation (owner directive 2026-12-16 for the payment screen cards).
 * Content padding stays with the caller: 16dp for sections, 12dp for lists.
 */
enum class MarinaCardVariant(val cornerRadiusDp: Int) {
    Section(16),
    List(12),
    Cell(8),
    Hero(20)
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
            .clip(RoundedCornerShape(8.dp))
            .background(tone.container)
            .padding(horizontal = 8.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp)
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
                .padding(horizontal = 12.dp, vertical = if (large) 16.dp else 12.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            if (icon != null) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = tone.strong,
                    modifier = Modifier.size(20.dp)
                )
                Spacer(Modifier.height(4.dp))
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
 * Room tile shared by dashboard and rooms: saturated status fill with a
 * white number (status colors guarantee >= 4.5:1 against white) and an
 * optional white status label so meaning never relies on color alone.
 */
@Composable
fun MarinaRoomTile(
    roomNumber: String,
    containerColor: Color,
    modifier: Modifier = Modifier,
    statusLabel: String? = null,
    onClick: (() -> Unit)? = null
) {
    val tileModifier = modifier
        .clip(RoundedCornerShape(12.dp))
        .background(containerColor)
    val content: @Composable () -> Unit = {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Text(
                text = roomNumber,
                color = Color.White,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold
            )
            if (statusLabel != null) {
                Text(
                    text = statusLabel,
                    color = Color.White,
                    style = MaterialTheme.typography.labelSmall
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
