package com.marina.marina.ui.components

import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import com.marina.marina.ui.theme.AppColors

/**
 * هدف لمس لا يقل عن 48dp دون تكبير الأيقونة/النص المرئي نفسه.
 * يُستخدم للأزرار الصغيرة المضغوطة (تعديل/حذف/مسح) حتى لا تُصغّر
 * كثافة الشاشة ولا يصعب لمسها.
 */
fun Modifier.marinaTouchTarget(): Modifier =
    // minimumInteractiveComponentSize يحجز 48dp للمس حول المكوّن
    // الأصغر دون تكبير رسمه المرئي (هدف غير مرئي).
    this.minimumInteractiveComponentSize()

private fun Modifier.fabSemantics(
    description: String,
    enabled: Boolean
): Modifier = this
    .marinaTouchTarget()
    .alpha(if (enabled) 1f else 0.38f)
    .semantics {
        contentDescription = if (enabled) {
            description
        } else {
            "$description — غير متاح بصلاحيتك الحالية"
        }
        if (!enabled) disabled()
    }

/**
 * FAB بوصف دلالي كامل وتعطيل صلاحية صريح: Material3 FAB لا يملك
 * `enabled`، فالتعطيل هنا حارس نقر + حالة disabled لقارئ الشاشة +
 * خفوت بصري، بدل إخفاء الزر أو تركه قابلاً للنقر بلا أثر.
 */
@Composable
fun MarinaFab(
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    containerColor: Color = AppColors.PrimaryActionColor,
    contentColor: Color = Color.White,
    content: @Composable () -> Unit
) {
    FloatingActionButton(
        onClick = { if (enabled) onClick() },
        modifier = modifier.fabSemantics(contentDescription, enabled),
        containerColor = if (enabled) containerColor else AppColors.TextSecondary,
        contentColor = contentColor
    ) {
        content()
    }
}

@Composable
fun MarinaExtendedFab(
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    containerColor: Color = AppColors.PrimaryActionColor,
    contentColor: Color = Color.White,
    icon: @Composable () -> Unit,
    text: String
) {
    ExtendedFloatingActionButton(
        onClick = { if (enabled) onClick() },
        modifier = modifier.fabSemantics(contentDescription, enabled),
        containerColor = if (enabled) containerColor else AppColors.TextSecondary,
        contentColor = contentColor,
        icon = icon,
        text = { Text(text) }
    )
}
