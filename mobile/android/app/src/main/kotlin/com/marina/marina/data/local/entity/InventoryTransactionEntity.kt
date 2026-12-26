package com.marina.marina.data.local.entity

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey
import com.google.gson.annotations.SerializedName

/** Mirrors the Flutter `inventory_transactions` Drift table. */
@Entity(
    tableName = "inventory_transactions",
    indices = [
        Index(value = ["item_id"], name = "idx_inv_tx_item"),
        Index(value = ["transaction_time"], name = "idx_inv_tx_time"),
        Index(value = ["transaction_type"], name = "idx_inv_tx_type"),
        Index(value = ["user_uuid"], name = "idx_inv_tx_user_uuid"),
        Index(value = ["local_uuid"], unique = true)
    ]
)
data class InventoryTransactionEntity(
    @PrimaryKey(autoGenerate = true)
    @SerializedName("id")
    override val id: Long = 0,

    @SerializedName("item_id")
    @ColumnInfo(name = "item_id")
    val itemId: Long,

    @SerializedName("transaction_type")
    @ColumnInfo(name = "transaction_type")
    val transactionType: String, // "in" | "out" | "adjustment"

    @SerializedName("quantity")
    val quantity: Double,

    @SerializedName("balance_after")
    @ColumnInfo(name = "balance_after")
    val balanceAfter: Double = 0.0,

    @SerializedName("note")
    val note: String? = null,

    /**
     * ✅ (2026-10-06) حقول الخادم الثلاثة التي كانت تُسقَط عند السحب، بينما
     * Flutter (Drift) يحفظها كلها:
     *  • `item_local_uuid` — مرجع الأب المستقر عبر الأجهزة (يُستعمل في
     *    حلّ FK أثناء السحب ويُحفظ الآن ليبقى الوصل قابلاً للتصحيح).
     *  • `user_id` / `user_name` — من نفّذ الحركة (عرض تاريخي في الشاشات).
     */
    @SerializedName("item_local_uuid")
    @ColumnInfo(name = "item_local_uuid")
    val itemLocalUuid: String? = null,

    @SerializedName("user_id")
    @ColumnInfo(name = "user_id")
    val userId: Long? = null,

    // ✅ (2026-12-13) ربط الجداول uuid (توجيه المالك): رفيق UUID للرابط
    // الرقمي — الهوية العابرة للأجهزة بالـUUID حصراً، والرقمي ظل محلي فقط.
    @SerializedName("user_uuid")
    @ColumnInfo(name = "user_uuid")
    val userUuid: String? = null,

    @SerializedName("user_name")
    @ColumnInfo(name = "user_name")
    val userName: String? = null,

    @SerializedName("transaction_time")
    @ColumnInfo(name = "transaction_time")
    val transactionTime: Long,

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
    syncOrigin = syncOrigin,
    idempotencyKey = idempotencyKey
)
