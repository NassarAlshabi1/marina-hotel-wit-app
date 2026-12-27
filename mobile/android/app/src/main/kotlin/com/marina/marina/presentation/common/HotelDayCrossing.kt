package com.marina.marina.presentation.common

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.ui.theme.AppColors
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.StateFlow

/**
 * جسر Compose إلى [HotelDayClock] — المصدر التفاعلي الواحد لليوم
 * الفندقي: الشاشات والحوارات ذات اليوم الافتراضي تقرأ منه بدل
 * لقطة `remember { currentHotelDayKey() }` التي تتقادم عند عبور
 * 14:01 والتطبيق مفتوح أو عائد من الخلفية.
 */
@HiltViewModel
class HotelDayViewModel @Inject constructor(
    private val hotelDayClock: HotelDayClock
) : ViewModel() {
    val hotelDayKey: StateFlow<String> = hotelDayClock.hotelDayKey
    val clockDriftMillis: StateFlow<Long?> = hotelDayClock.clockDriftMillis

    /** إعادة قراءة اليوم عند عودة الشاشة إلى RESUMED. */
    fun refreshHotelDay() {
        hotelDayClock.refresh()
    }
}

/**
 * مفتاح اليوم الفندقي الحالي تفاعلياً، مع إعادة قراءة عند كل
 * عودة إلى `RESUMED` (الخلفية عبر الحدّ لا نبضة حيّة لها).
 */
@Composable
fun rememberHotelDayKey(
    viewModel: HotelDayViewModel = hiltViewModel()
): String {
    val hotelDayKey by viewModel.hotelDayKey.collectAsStateWithLifecycle()
    val lifecycleOwner = LocalLifecycleOwner.current
    LaunchedEffect(lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            viewModel.refreshHotelDay()
        }
    }
    return hotelDayKey
}

/** انحراف ساعة الجهاز عن الخادم إن تجاوز حدّ التنبيه، وإلا null. */
@Composable
fun rememberClockDriftWarningMillis(
    viewModel: HotelDayViewModel = hiltViewModel()
): Long? {
    val drift by viewModel.clockDriftMillis.collectAsStateWithLifecycle()
    return drift?.takeIf {
        kotlin.math.abs(it) >= HotelDayClock.DRIFT_WARNING_MS
    }
}

/**
 * حالة عبور الحدّ داخل حوار مفتوح: اليوم الذي فُتح/عُوين الحوار
 * فيه مقابل اليوم الحالي. عند التغيّر يلزم إقرار صريح بعد إعادة
 * المعاينة قبل التأكيد — الإدخال نفسه لا يُمسّ ولا يضيع، والتأكيد
 * وحده يُعطّل حتى الإقرار. عبور ثانٍ يعيد طلب الإقرار.
 */
class HotelDayCrossingState internal constructor(
    val openedHotelDayKey: String
) {
    var acknowledgedHotelDayKey: String? by mutableStateOf(null)
        private set

    fun crossed(currentHotelDayKey: String): Boolean =
        currentHotelDayKey != openedHotelDayKey

    /** تأكيد معطّل حتى إقرار معاينة اليوم الحالي بعد العبور. */
    fun needsAcknowledgement(currentHotelDayKey: String): Boolean =
        crossed(currentHotelDayKey) &&
            acknowledgedHotelDayKey != currentHotelDayKey

    fun acknowledge(currentHotelDayKey: String) {
        acknowledgedHotelDayKey = currentHotelDayKey
    }
}

/** إنشاء حالة عبور ملتقطة بيوم فتح الحوار الحالي. */
@Composable
fun rememberHotelDayCrossing(
    openedHotelDayKey: String,
    resetKey: Any? = Unit
): HotelDayCrossingState = remember(resetKey) {
    HotelDayCrossingState(openedHotelDayKey)
}

/**
 * تنبيه عبور 14:01 داخل حوار مالي مفتوح + إقرار إعادة المعاينة.
 * [retroactiveWarning] يظهر حين صار التاريخ المختار يدوياً أثراً
 * رجعياً في اليوم الجديد: للمدير إقرار صريح، ولغيره لا تأكيد
 * حتى يختار تاريخاً من اليوم الجديد فصاعداً (يفرضه الحوار).
 */
@Composable
fun HotelDayCrossingNotice(
    crossing: HotelDayCrossingState,
    currentHotelDayKey: String,
    retroactiveWarning: Boolean = false,
    canAcknowledgeRetroactive: Boolean = true,
    modifier: Modifier = Modifier
) {
    if (!crossing.crossed(currentHotelDayKey)) return
    Column(modifier = modifier.fillMaxWidth()) {
        Spacer(Modifier.height(8.dp))
        Text(
            "تغيّر اليوم الفندقي أثناء فتح الحوار " +
                "(${crossing.openedHotelDayKey} ← $currentHotelDayKey، " +
                "الحدّ 14:01 عدن). أُعيدت المعاينة باليوم الجديد " +
                "وإدخالك محفوظ كما هو.",
            style = MaterialTheme.typography.bodySmall,
            fontWeight = FontWeight.Bold,
            color = AppColors.WarningColor
        )
        if (retroactiveWarning) {
            Spacer(Modifier.height(4.dp))
            Text(
                if (canAcknowledgeRetroactive) {
                    "تحذير أثر رجعي: التاريخ المختار صار قبل اليوم " +
                        "الفندقي الحالي — التنفيذ به أثر رجعي صريح " +
                        "للمدير فقط وبإقرارك أدناه."
                } else {
                    "التاريخ المختار صار قبل اليوم الفندقي الحالي، " +
                        "والأثر الرجعي للمدير فقط — اختر تاريخاً من " +
                        "اليوم الحالي فصاعداً للمتابعة."
                },
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.Bold,
                color = AppColors.DangerActionColor
            )
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Checkbox(
                checked = !crossing.needsAcknowledgement(currentHotelDayKey),
                onCheckedChange = { checked ->
                    if (checked) crossing.acknowledge(currentHotelDayKey)
                }
            )
            Text(
                "راجعت المعاينة باليوم الفندقي الجديد وأقرّها",
                style = MaterialTheme.typography.bodySmall
            )
        }
    }
}
