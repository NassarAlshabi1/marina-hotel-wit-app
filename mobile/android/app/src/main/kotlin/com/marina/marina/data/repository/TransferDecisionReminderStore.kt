package com.marina.marina.data.repository

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.marina.marina.di.safePreferencesCorruptionHandler
import com.marina.marina.di.safePreferencesData
import com.marina.marina.domain.util.GuestSettlementEngine
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import javax.inject.Inject
import javax.inject.Singleton

/**
 * تذكير بآخر اختيار نقل غرفة فقط (خطة التسوية §11.2): يعرض
 * الحوار «آخر مرة اخترت الاستمرار/الإيقاف» دون أي افتراضي صامت —
 * القرار يُطلب صراحة في كل نقل، والتذكير لا يختار عن المستخدم
 * ولا يُمرَّر للمستودع إلا بضغطة صريحة. قيمة غير حساسة واحدة.
 */
private val Context.transferDecisionDataStore: DataStore<Preferences> by
    preferencesDataStore(
        name = "transfer_decision_reminder",
        corruptionHandler = safePreferencesCorruptionHandler(
            "transfer_decision_reminder"
        )
    )

@Singleton
class TransferDecisionReminderStore @Inject constructor(
    @ApplicationContext private val context: Context
) {
    val lastDecision: Flow<GuestSettlementEngine.TransferDecision?> =
        context.transferDecisionDataStore
            .safePreferencesData("transfer_decision_reminder")
            .map { prefs ->
                prefs[LAST_DECISION]?.let { raw ->
                    runCatching {
                        GuestSettlementEngine.TransferDecision.valueOf(raw)
                    }.getOrNull()
                }
            }

    suspend fun loadLastDecision():
        GuestSettlementEngine.TransferDecision? = lastDecision.first()

    suspend fun remember(
        decision: GuestSettlementEngine.TransferDecision
    ) {
        context.transferDecisionDataStore.edit { prefs ->
            prefs[LAST_DECISION] = decision.name
        }
    }

    private companion object {
        val LAST_DECISION = stringPreferencesKey("last_transfer_decision")
    }
}
