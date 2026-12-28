package com.marina.marina.data.local.entity

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey
import com.google.gson.annotations.SerializedName

@Entity(tableName = "sync_conflicts",
)
data class SyncConflictEntity(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    @SerializedName("log_id") val logId: Long,
    @SerializedName("table_name") val targetTable: String,
    @SerializedName("uuid") val uuid: String,
    @SerializedName("resolution") val resolution: String,
    @SerializedName("local_payload") val localPayload: String,
    @SerializedName("remote_payload") val remotePayload: String,
    @SerializedName("created_at") val createdAt: String,
    /**
     * إخفاء تاريخي بلا حذف (ترحيل 83→84): غير فارغ = الصف محفوظ
     * وقابل للتصدير بعلامة إخفاء، لكنه لا يُعرض ولا يُعدّ في
     * شاشتي التعارضات والتشخيص. يُضبط لصفوف
     * `dropped_fields:__upload_booking_totals` بالضبط (ضجيج علامة
     * داخلية سافرت قبل إصلاح التجريد)، ولصفوف
     * `adoption_failed:merged` فقط بعد تحقق لاحق (اعتماد نسخة
     * الخادم أو رفع نظيف مطبَّق لنفس الكيان/UUID) — لا بمجرد مرور
     * الزمن. القيمة ميلي ثانية لحظة الإخفاء.
     */
    @SerializedName("hidden_at")
    @ColumnInfo(name = "hidden_at")
    val hiddenAt: Long? = null,
)
