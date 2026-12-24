package com.marina.marina.data.blacklist

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.di.safePreferencesCorruptionHandler
import com.marina.marina.di.safePreferencesData
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import javax.inject.Inject
import javax.inject.Singleton

/**
 * حفظ تنبيهات Blacklist القائمة عبر إعادة التشغيل — أدنى حد
 * (فحص #11): bookingUuid × blacklistUuid والمستوى ووقت الرصد فقط.
 * لا اسم ولا هوية ولا هاتف ولا سبب خام في DataStore؛ العرض يُستعاد
 * من قاعدة البيانات بالUUID عند التحميل، وما لم يعد حجزًا حيًّا أو
 * سجلًا نشطًا يسقط (انتهاء التنبيه).
 */
private val Context.blacklistAlertDataStore: DataStore<Preferences> by preferencesDataStore(
    name = "blacklist_alerts",
    corruptionHandler = safePreferencesCorruptionHandler("blacklist_alerts")
)

@Singleton
class BlacklistAlertStore @Inject constructor(
    @ApplicationContext private val context: Context
) {
    /** سجل محفوظ أدنى: مفاتيح UUID ومستوى ووقت، لا بيانات حساسة. */
    data class PersistedAlert(
        val bookingUuid: String = "",
        val blacklistUuid: String = "",
        val level: String = "",
        val detectedAt: Long = 0L
    )

    companion object {
        val ALERTS_JSON = stringPreferencesKey("alerts_json_v2")
        /** المفتاح القديم كان يحمل السجل كاملًا (هوية/هاتف/سبب) — يُمسح. */
        val LEGACY_ALERTS_JSON = stringPreferencesKey("alerts_json")
    }

    val alertsJsonFlow: Flow<String?> =
        context.blacklistAlertDataStore.safePreferencesData("blacklist_alerts")
            .map { it[ALERTS_JSON] }

    suspend fun saveAlerts(alerts: List<PersistedAlert>) {
        val jsonStr = Gson().toJson(alerts)
        context.blacklistAlertDataStore.edit {
            it[ALERTS_JSON] = jsonStr
            it.remove(LEGACY_ALERTS_JSON)
        }
    }

    suspend fun loadAlerts(): List<PersistedAlert> {
        val jsonStr = alertsJsonFlow.first() ?: return emptyList()
        if (jsonStr.isBlank()) return emptyList()
        return try {
            val type = object : TypeToken<List<PersistedAlert>>() {}.type
            Gson().fromJson<List<PersistedAlert>>(jsonStr, type) ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
    }

    suspend fun clearAlerts() {
        context.blacklistAlertDataStore.edit {
            it[ALERTS_JSON] = ""
            it.remove(LEGACY_ALERTS_JSON)
        }
    }
}
