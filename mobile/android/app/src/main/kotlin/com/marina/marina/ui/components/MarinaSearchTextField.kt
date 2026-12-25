package com.marina.marina.ui.components

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography

/**
 * حقل بحث عربي بارتفاع أدنى آمن لخط Cairo.
 *
 * لا تستخدم ارتفاعًا ثابتًا مثل 48.dp هنا: حشوة Material3 العمودية
 * (16+16) مع ارتفاع سطر bodyMedium ‏(22sp) تتجاوز 48dp، فيُقصّ أسفل
 * النص التوضيحي والنص المدخل. الحد الأدنى 56dp يترك المساحة كاملة
 * ويسمح للحقل بالنمو مع تكبير خط النظام بدل قصّ الحروف.
 */
@Composable
fun MarinaSearchTextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        modifier = modifier.fillMaxWidth().heightIn(min = 56.dp),
        textStyle = AppTypography.bodyMedium.copy(color = AppColors.TextPrimary),
        placeholder = {
            Text(
                placeholder,
                style = AppTypography.bodyMedium,
                color = AppColors.TextSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        },
        singleLine = true,
        shape = RoundedCornerShape(12.dp)
    )
}
