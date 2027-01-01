package com.marina.marina.presentation.common

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import com.marina.marina.ui.components.MarinaSnackbarVisuals
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.components.MarinaToolbarActionButton
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import javax.inject.Inject

/**
 * عناصر UI مشتركة بين شاشات المجموعة الصغيرة (المخزون/المعلومية/الملاحظات/
 * القائمة السوداء) — منفصلة هنا لأن components/ خارج نطاق التعديل.
 */

/** حدث سناك-بار يحمل لون الخلفية الصريح متى حدّده Dart صراحةً. */
data class AppSnackbar(val text: String, val containerColor: Color? = null)

suspend fun SnackbarHostState.showAppSnackbar(event: AppSnackbar) {
    showSnackbar(
        MarinaSnackbarVisuals(
            message = event.text,
            type = null,
            containerColor = event.containerColor
        )
    )
}

/**
 * نظير `SyncActionButton` في Dart AppScaffold (app_scaffold.dart) — زر
 * المزامنة الذي يظهر في شريط عنوان كل شاشات AdminLayout: دوران أثناء
 * المزامنة، أحمر عند آخر خطأ، ورسائل المزامنة نفسها.
 */
@HiltViewModel
class AppBarSyncViewModel @Inject constructor(
    val syncRepository: SyncRepository
) : ViewModel()

@Composable
fun AppBarSyncIconButton(
    syncViewModel: AppBarSyncViewModel,
    snackbarHostState: SnackbarHostState
) {
    var isSyncing by remember { mutableStateOf(false) }
    var lastError by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()

    MarinaToolbarActionButton(
        onClick = {
            if (isSyncing) return@MarinaToolbarActionButton
            scope.launch {
                isSyncing = true
                lastError = null
                try {
                    val result = syncViewModel.syncRepository.syncNow()
                    if (result.isError) {
                        lastError = result.lastMessage
                        snackbarHostState.showAppSnackbar(
                            AppSnackbar("فشل في المزامنة: ${result.lastMessage}")
                        )
                    } else {
                        snackbarHostState.showAppSnackbar(
                            AppSnackbar(
                                if (result.pushedCount == 0 && result.pulledCount == 0) {
                                    "لا توجد تغييرات جديدة"
                                } else {
                                    "تمت المزامنة: رفع ${result.pushedCount} / سحب ${result.pulledCount}"
                                }
                            )
                        )
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    lastError = e.toString()
                    snackbarHostState.showAppSnackbar(AppSnackbar("فشل في المزامنة: $e"))
                }
                isSyncing = false
            }
        },
        enabled = !isSyncing,
        containerColor = if (lastError != null) AppColors.DangerActionColor else AppColors.PrimaryActionColor,
        contentColor = Color.White
    ) {
        if (isSyncing) {
            Box(modifier = Modifier.size(20.dp)) {
                CircularProgressIndicator(
                    modifier = Modifier.fillMaxSize(),
                    strokeWidth = 2.dp
                )
            }
        } else {
            Icon(
                imageVector = Icons.Filled.Sync,
                contentDescription = when {
                    lastError != null -> "حدث خطأ في آخر مزامنة، اضغط لإعادة المحاولة"
                    else -> "مزامنة مع Cloudflare"
                },
                tint = Color.White
            )
        }
    }
}

/** تنسيق الكميات كما يعرضها Dart (أعداد صحيحة بلا فاصلة عشرية). */
fun formatQuantity(value: Double): String =
    if (value == value.toLong().toDouble()) value.toLong().toString() else value.toString()
