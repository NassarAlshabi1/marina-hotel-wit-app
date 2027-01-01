package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.Alignment
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.util.PdfExporter
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import com.marina.marina.ui.components.MarinaCard

/**
 * زر تصدير PDF للتقارير: التوليد على IO (كان على الخيط الرئيسي
 * بمرورين فيجمّد الشاشة)، الزر معطّل مع مؤشر أثناء التوليد فلا
 * نقر مزدوج، والخطأ يظهر للمستخدم بدل ابتلاعه صامتاً.
 *
 * [build] يبني الملف فقط (بلا مشاركة) ويعمل على IO؛ المشاركة
 * تتم على الخيط الرئيسي بعد اكتماله.
 */
@Composable
internal fun PdfExportButton(
    enabled: Boolean,
    shareTitle: String,
    modifier: Modifier = Modifier,
    build: (android.content.Context) -> File
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var exporting by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    TextButton(
        onClick = {
            if (exporting) return@TextButton
            exporting = true
            scope.launch {
                try {
                    val file = withContext(Dispatchers.IO) { build(context) }
                    PdfExporter.sharePdf(context, file, shareTitle)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    error = e.message ?: "تعذر توليد ملف PDF"
                } finally {
                    exporting = false
                }
            }
        },
        enabled = enabled && !exporting,
        modifier = modifier
    ) {
        if (exporting) {
            CircularProgressIndicator(
                modifier = Modifier.size(16.dp),
                strokeWidth = 2.dp
            )
        } else {
            Text(
                "PDF",
                color = if (enabled) AppColors.DangerColor else AppColors.TextSecondary
            )
        }
    }

    error?.let { message ->
        AlertDialog(
            onDismissRequest = { error = null },
            title = { Text("فشل تصدير PDF") },
            text = { Text(message) },
            confirmButton = {
                TextButton(onClick = { error = null }) { Text("حسناً") }
            }
        )
    }
}

/** رسالة فشل تحميل تقرير موحدة — الخطأ لا يُبتلع والقديم لا يُصدَّر. */
internal const val REPORT_LOAD_ERROR =
    "تعذر تحميل بيانات التقرير. تحقق من البيانات ثم أعد المحاولة."

/**
 * شريط خطأ تقرير: يظهر عند فشل الجلب، ويوسم أي صفوف سابقة بأنها قديمة
 * (لا تطابق النطاق/الفلتر الحالي فلا تُصدَّر)، مع إعادة محاولة صريحة.
 */
@Composable
internal fun ReportErrorBanner(
    error: String?,
    isStale: Boolean,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier
) {
    if (error == null) return
    MarinaCard(
        modifier = modifier.fillMaxWidth(),
        containerColor = AppColors.DangerContainerColor,
        borderColor = AppColors.DangerColor
    ) {
        Row(
            modifier = Modifier.padding(12.dp).fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    error,
                    color = AppColors.DangerColor,
                    fontWeight = FontWeight.Bold,
                    style = MaterialTheme.typography.bodySmall
                )
                if (isStale) {
                    Text(
                        "البيانات المعروضة قديمة من نطاق سابق — التصدير معطّل حتى تنجح إعادة التحميل.",
                        color = AppColors.TextPrimary,
                        style = MaterialTheme.typography.bodySmall
                    )
                }
            }
            Button(onClick = onRetry) { Text("إعادة المحاولة", style = MaterialTheme.typography.bodySmall) }
        }
    }
}
