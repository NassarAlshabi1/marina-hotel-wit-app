package com.marina.marina.presentation.common

import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.TextFieldColors
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.VisualTransformation
import com.marina.marina.domain.util.CurrencyFormatter

/**
 * سياسة أرقام حقل الإدخال.
 *
 * [EnglishDigits] (الافتراضية): كل رقم يُكتب أو يُلصق يُحوَّل إلى إنجليزي
 * (٠-٩ و۰-۹ → 0-9) **قبل** أن يصل إلى حالة الواجهة، فلا مسار في التطبيق
 * يُدخل به رقم غير إنجليزي — قرار المالك 2027-01-02 (إجبار جميع الحقول).
 * التحويل في `onValueChange` لا في VisualTransformation، لأن التحول البصري
 * يغيّر العرض فقط وتبقى الحالة والحفظ بأرقام عربية.
 *
 * [Raw]: النص كما هو بلا أي تحويل — لحقول الاعتمادات (كلمة المرور، اسم
 * المستخدم، توكن API) التي تُقارن بايتاً بايت مع مخزّنها؛ تحويلها قد
 * يقفل المستخدم خارج حسابه إن كُتبت برقم عربي يوم إنشائه.
 */
enum class InputDigitPolicy {
    EnglishDigits {
        override fun normalize(raw: String): String = CurrencyFormatter.normalizeDigits(raw)
    },
    Raw {
        override fun normalize(raw: String): String = raw
    };

    abstract fun normalize(raw: String): String
}

/**
 * حقل الإدخال الوحيد المسموح في التطبيق — نظير Material3 `OutlinedTextField`
 * بنفس المعاملات، يزيدها بـ[digitPolicy] فقط. كل حقل (مبلغ، هاتف، رقم
 * غرفة، تاريخ، بحث، ونص حر كالاسم والملاحظات) يمرّ من هنا، فيُفرض
 * الأرقام الإنجليزية بالبناء لا بمراجعة يدية لكل شاشة؛ ويمنع
 * `EnglishDigitsFieldGuardTest` أي استدعاء مباشر لـ`OutlinedTextField`
 * خارجه. المرشّحات النوعية (مبلغ صحيح، هاتف، هوية) تُطبَّق في
 * `onValueChange` بعد هذا التحويل كما كانت.
 */
@Composable
fun MarinaOutlinedTextField(
    value: String,
    onValueChange: (String) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    readOnly: Boolean = false,
    textStyle: TextStyle = LocalTextStyle.current,
    label: (@Composable () -> Unit)? = null,
    placeholder: (@Composable () -> Unit)? = null,
    leadingIcon: (@Composable () -> Unit)? = null,
    trailingIcon: (@Composable () -> Unit)? = null,
    prefix: (@Composable () -> Unit)? = null,
    suffix: (@Composable () -> Unit)? = null,
    supportingText: (@Composable () -> Unit)? = null,
    isError: Boolean = false,
    visualTransformation: VisualTransformation = VisualTransformation.None,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    keyboardActions: KeyboardActions = KeyboardActions.Default,
    singleLine: Boolean = false,
    maxLines: Int = if (singleLine) 1 else Int.MAX_VALUE,
    minLines: Int = 1,
    shape: Shape = OutlinedTextFieldDefaults.shape,
    colors: TextFieldColors = OutlinedTextFieldDefaults.colors(),
    digitPolicy: InputDigitPolicy = InputDigitPolicy.EnglishDigits
) {
    androidx.compose.material3.OutlinedTextField(
        value = value,
        onValueChange = { raw -> onValueChange(digitPolicy.normalize(raw)) },
        modifier = modifier,
        enabled = enabled,
        readOnly = readOnly,
        textStyle = textStyle,
        label = label,
        placeholder = placeholder,
        leadingIcon = leadingIcon,
        trailingIcon = trailingIcon,
        prefix = prefix,
        suffix = suffix,
        supportingText = supportingText,
        isError = isError,
        visualTransformation = visualTransformation,
        keyboardOptions = keyboardOptions,
        keyboardActions = keyboardActions,
        singleLine = singleLine,
        maxLines = maxLines,
        minLines = minLines,
        shape = shape,
        colors = colors
    )
}
