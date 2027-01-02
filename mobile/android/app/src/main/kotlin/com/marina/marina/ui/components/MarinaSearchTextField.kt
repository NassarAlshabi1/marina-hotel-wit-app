package com.marina.marina.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography

/**
 * حقل بحث عربي موحد بارتفاع أدنى آمن لخط Cairo.
 *
 * لا تستخدم ارتفاعًا ثابتًا مثل 48.dp هنا: حشوة Material3 العمودية
 * (16+16) مع ارتفاع سطر bodyMedium ‏(22sp) تتجاوز 48dp، فيُقصّ أسفل
 * النص التوضيحي والنص المدخل. الحد الأدنى 56dp يترك المساحة كاملة
 * ويسمح للحقل بالنمو مع تكبير خط النظام بدل قصّ الحروف.
 *
 * أيقونة بحث دلالية في البداية، وزر مسح («مسح البحث» لقارئ الشاشة،
 * هدف لمس 48dp) يظهر فقط عند وجود نص. [onClear] يسمح للشاشة بمسح
 * حالتها المرتبطة (نتائج/فلتر) لا النص وحده، و[autoFocus] للبحث
 * الشامل حتى تظهر لوحة المفاتيح فور الفتح.
 */
@Composable
fun MarinaSearchTextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    isLoading: Boolean = false,
    autoFocus: Boolean = false,
    focusRequester: FocusRequester? = null,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    keyboardActions: KeyboardActions = KeyboardActions.Default,
    onClear: (() -> Unit)? = null
) {
    val internalFocusRequester = remember { FocusRequester() }
    val effectiveFocusRequester = focusRequester ?: internalFocusRequester
    LaunchedEffect(autoFocus) {
        if (autoFocus) {
            runCatching { effectiveFocusRequester.requestFocus() }
        }
    }
    MarinaOutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        enabled = enabled,
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .focusRequester(effectiveFocusRequester),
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
        leadingIcon = {
            Icon(
                imageVector = Icons.Filled.Search,
                contentDescription = "بحث",
                tint = AppColors.TextSecondary,
                modifier = Modifier.size(20.dp)
            )
        },
        trailingIcon = when {
            isLoading -> {
                {
                    Box(
                        modifier = Modifier.sizeIn(minWidth = 48.dp, minHeight = 48.dp),
                        contentAlignment = Alignment.Center
                    ) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(18.dp),
                            strokeWidth = 2.dp
                        )
                    }
                }
            }
            value.isNotEmpty() -> {
                {
                    IconButton(
                        onClick = { if (onClear != null) onClear() else onValueChange("") },
                        enabled = enabled,
                        modifier = Modifier.sizeIn(minWidth = 48.dp, minHeight = 48.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Filled.Close,
                            contentDescription = "مسح البحث",
                            tint = AppColors.TextSecondary,
                            modifier = Modifier.size(20.dp)
                        )
                    }
                }
            }
            else -> null
        },
        singleLine = true,
        keyboardOptions = keyboardOptions,
        keyboardActions = keyboardActions,
        shape = RoundedCornerShape(12.dp)
    )
}
