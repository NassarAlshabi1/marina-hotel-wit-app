package com.marina.marina.data.local.entity

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey
import com.google.gson.annotations.SerializedName

/**
 * ✅ (مراجعة UUID والمزامنة 2026-12-30 — S14) فهرس (entity, localUuid):
 * كل استعلام هوية على هذا الجدول ([AncestorCacheDao.getByIdentity] و
 * [AncestorCacheDao.deleteByIdentity]) كان يمسح الجدول كاملاً. الفهرس
 * يُنشأ في الترحيل 84→85 بـCREATE INDEX فقط — لا يُمسّ صف ولا عمود.
 */
@Entity(
    tableName = "ancestor_cache",
    indices = [Index(value = ["entity", "localUuid"])]
)
data class AncestorCacheEntity(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    @SerializedName("entity") val entity: String,
    @SerializedName("local_uuid") val localUuid: String,
    @SerializedName("data_json") val dataJson: String,
    @SerializedName("captured_at") val capturedAt: Long,
)
