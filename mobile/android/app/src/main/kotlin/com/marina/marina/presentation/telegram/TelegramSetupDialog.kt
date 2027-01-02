package com.marina.marina.presentation.telegram

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import com.marina.marina.data.telegram.TelegramCredentialValidator
import com.marina.marina.ui.theme.AppColors

/**
 * إعداد Telegram الاختياري عند أول تشغيل أو من الإعدادات.
 *
 * الحقول تبدأ فارغة دائمًا ولا تُعرض القيم المحفوظة. التوكن مخفي،
 * والتخطي صريح ولا يمنع الدخول أو العمل أوفلاين. [onSave] يعيد نص
 * خطأ للعرض أو null عند نجاح الحفظ المشفر.
 */
@Composable
fun TelegramSetupDialog(
    title: String,
    description: String,
    saveLabel: String = "حفظ Telegram",
    skipLabel: String = "تخطي الآن",
    onSave: (botToken: String, chatId: String) -> String?,
    onSkip: () -> Unit
) {
    var botToken by remember { mutableStateOf("") }
    var chatId by remember { mutableStateOf("") }
    var showToken by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onSkip,
        title = { Text(title, color = AppColors.TextPrimary) },
        text = {
            Column(modifier = Modifier.fillMaxWidth()) {
                Text(description, color = AppColors.TextPrimary)
                Spacer(Modifier.height(12.dp))
                MarinaOutlinedTextField(
                    value = botToken,
                    onValueChange = {
                        botToken = TelegramCredentialValidator.normalizeToken(it)
                        error = null
                    },
                    label = { Text("Telegram Bot Token") },
                    placeholder = { Text("أدخل التوكن") },
                    singleLine = true,
                    visualTransformation = if (showToken) {
                        VisualTransformation.None
                    } else {
                        PasswordVisualTransformation()
                    },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    modifier = Modifier.fillMaxWidth()
                )
                TextButton(onClick = { showToken = !showToken }) {
                    Text(if (showToken) "إخفاء التوكن" else "إظهار التوكن")
                }
                MarinaOutlinedTextField(
                    value = chatId,
                    onValueChange = {
                        chatId = TelegramCredentialValidator.normalizeChatId(it)
                        error = null
                    },
                    label = { Text("Telegram Chat ID") },
                    placeholder = { Text("أدخل Chat ID") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Text),
                    modifier = Modifier.fillMaxWidth()
                )
                Spacer(Modifier.height(8.dp))
                Text(
                    "يُحفظان مشفرين على هذا الجهاز ويُرفعان للخادم المحمي " +
                        "ليصلا بقية الأجهزة، ولا يُرسل التقرير إلا عند طلبك.",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextSecondary
                )
                error?.let { message ->
                    Spacer(Modifier.height(8.dp))
                    Text(
                        message,
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.DangerColor
                    )
                }
            }
        },
        confirmButton = {
            Button(onClick = {
                error = when {
                    !TelegramCredentialValidator.isValidToken(botToken) ->
                        "أدخل Bot Token صحيحًا"
                    !TelegramCredentialValidator.isValidChatId(chatId) ->
                        "أدخل Chat ID صحيحًا"
                    else -> onSave(botToken, chatId)
                }
            }) {
                Text(saveLabel)
            }
        },
        dismissButton = {
            TextButton(onClick = onSkip) { Text(skipLabel) }
        },
        containerColor = AppColors.SurfaceColor,
        titleContentColor = AppColors.TextPrimary,
        textContentColor = AppColors.TextPrimary
    )
}
