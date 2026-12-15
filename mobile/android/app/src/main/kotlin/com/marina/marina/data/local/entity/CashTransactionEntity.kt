package com.marina.marina.data.local.entity

import androidx.room.Entity
import androidx.room.Index
import androidx.room.ColumnInfo
import androidx.room.PrimaryKey
import com.google.gson.annotations.SerializedName

@Entity(
    tableName = "cash_transactions",
    indices = [
        Index(value = ["transaction_type", "transaction_time"], name = "idx_cash_trans_type_time"),
        Index(value = ["reference_type", "reference_id"], name = "idx_cash_trans_ref"),
        Index(value = ["reference_uuid"], name = "idx_cash_trans_reference_uuid"),
        Index(value = ["register_uuid"], name = "idx_cash_trans_register_uuid"),
        Index(value = ["created_by_uuid"], name = "idx_cash_trans_created_by_uuid"),
        Index(value = ["local_uuid"], unique = true)
    ]
)
data class CashTransactionEntity(
    @PrimaryKey(autoGenerate = true)
    @SerializedName("id")
    override val id: Long = 0,

    @SerializedName("register_id")
    @ColumnInfo(name = "register_id")
    val registerId: Long? = null,

    // ✅ (2026-12-13) ربط الجداول uuid (توجيه المالك): رفيق UUID للرابط
    // الرقمي — الهوية العابرة للأجهزة بالـUUID حصراً، والرقمي ظل محلي فقط.
    // لا جدول سجلات نقدية متزامناً بعد — يُملأ من المستودع عند توفر هوية
    // السجل، وbackfill الترحيل غير ممكن بلا جدول هدف (الرقمي احتياطي محلي).
    @SerializedName("register_uuid")
    @ColumnInfo(name = "register_uuid")
    val registerUuid: String? = null,

    @SerializedName("transaction_type")
    @ColumnInfo(name = "transaction_type")
    val transactionType: String,

    @SerializedName("amount")
    val amount: Double,

    @SerializedName("reference_type")
    @ColumnInfo(name = "reference_type")
    val referenceType: String? = null,

    @SerializedName("reference_id")
    @ColumnInfo(name = "reference_id")
    val referenceId: Long? = null,

    // ✅ (2026-12-13) ربط الجداول uuid (توجيه المالك): رفيق UUID للرابط
    // الرقمي — الهوية العابرة للأجهزة بالـUUID حصراً، والرقمي ظل محلي فقط.
    // يُحلّ مع reference_type: (النوع، reference_uuid) هو الرابط العابر
    // للأجهزة؛ (النوع، reference_id) احتياطي محلي للصفوف القديمة فقط.
    @SerializedName("reference_uuid")
    @ColumnInfo(name = "reference_uuid")
    val referenceUuid: String? = null,

    @SerializedName("description")
    val description: String? = null,

    @SerializedName("transaction_time")
    @ColumnInfo(name = "transaction_time")
    val transactionTime: String,

    @SerializedName("created_by")
    @ColumnInfo(name = "created_by")
    val createdBy: Long? = null,

    // ✅ (2026-12-13) ربط الجداول uuid (توجيه المالك): رفيق UUID للرابط
    // الرقمي — الهوية العابرة للأجهزة بالـUUID حصراً، والرقمي ظل محلي فقط.
    @SerializedName("created_by_uuid")
    @ColumnInfo(name = "created_by_uuid")
    val createdByUuid: String? = null,

    @SerializedName("local_uuid")
    @ColumnInfo(name = "local_uuid")
    override val localUuid: String = "",

    @SerializedName("server_id")
    @ColumnInfo(name = "server_id")
    override val serverId: Int? = null,

    @SerializedName("created_at")
    @ColumnInfo(name = "created_at")
    override val createdAt: Long = 0,

    @SerializedName("updated_at")
    @ColumnInfo(name = "updated_at")
    override val updatedAt: Long = 0,

    @SerializedName("deleted_at")
    @ColumnInfo(name = "deleted_at")
    override val deletedAt: Long? = null,

    @SerializedName("last_modified")
    @ColumnInfo(name = "last_modified")
    override val lastModified: Long = 0,

    @SerializedName("created_at_iso")
    @ColumnInfo(name = "created_at_iso")
    override val createdAtIso: String? = null,

    @SerializedName("updated_at_iso")
    @ColumnInfo(name = "updated_at_iso")
    override val updatedAtIso: String? = null,

    @SerializedName("deleted_at_iso")
    @ColumnInfo(name = "deleted_at_iso")
    override val deletedAtIso: String? = null,

    @SerializedName("created_at_epoch")
    @ColumnInfo(name = "created_at_epoch")
    override val createdAtEpoch: Long = 0,

    @SerializedName("last_modified_epoch")
    @ColumnInfo(name = "last_modified_epoch")
    override val lastModifiedEpoch: Long = 0,

    @SerializedName("version")
    override val version: Int = 1,

    @SerializedName("origin")
    override val origin: String = "local",

    @SerializedName("vector_clock")
    @ColumnInfo(name = "vector_clock")
    override val vectorClock: String = "{}",

    @SerializedName("device_id")
    @ColumnInfo(name = "device_id")
    override val deviceId: String = "",

    @SerializedName("sync_timestamp")
    @ColumnInfo(name = "sync_timestamp")
    override val syncTimestamp: Long = 0,

    @SerializedName("sync_origin")
    @ColumnInfo(name = "sync_origin")
    val syncOrigin: String? = null,
    @SerializedName("idempotency_key")
    @ColumnInfo(name = "idempotency_key")
    override val idempotencyKey: String? = null
) : BaseSyncEntity(
    id = id,
    localUuid = localUuid,
    serverId = serverId,
    createdAt = createdAt,
    updatedAt = updatedAt,
    deletedAt = deletedAt,
    lastModified = lastModified,
    createdAtIso = createdAtIso,
    updatedAtIso = updatedAtIso,
    deletedAtIso = deletedAtIso,
    createdAtEpoch = createdAtEpoch,
    lastModifiedEpoch = lastModifiedEpoch,
    version = version,
    origin = origin,
    vectorClock = vectorClock,
    deviceId = deviceId,
    syncTimestamp = syncTimestamp,
    idempotencyKey = idempotencyKey
)
