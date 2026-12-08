package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.OutboxEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface OutboxDao {
    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0 ORDER BY client_ts ASC, id ASC")
    fun getPendingPrimary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_secondary = 0 ORDER BY client_ts ASC, id ASC")
    fun getPendingSecondary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE id = :id")
    suspend fun getById(id: Long): OutboxEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insert(outbox: OutboxEntity): Long

    @Update
    suspend fun update(outbox: OutboxEntity)

    @Query("UPDATE outbox SET processing_status = :status, processing_started_at = :startedAt, processing_worker = :worker, attempts = attempts + 1 WHERE id = :id")
    suspend fun markProcessing(id: Long, status: String, startedAt: Long, worker: String): Int

    @Query("UPDATE outbox SET delivered_to_primary = 1, primary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredPrimary(id: Long): Int

    @Query("UPDATE outbox SET delivered_to_secondary = 1, secondary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredSecondary(id: Long): Int

    @Query("UPDATE outbox SET primary_processing_status = 'failed', primary_attempts = primary_attempts + 1, primary_last_error = :error WHERE id = :id")
    suspend fun markFailedPrimary(id: Long, error: String): Int

    @Query("DELETE FROM outbox WHERE delivered_to_primary = 1 AND delivered_to_secondary = 1")
    suspend fun cleanupDelivered(): Int

    @Query("SELECT COUNT(*) FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0")
    fun pendingCount(): Flow<Int>

    /** Include pending, processing and failed rows until primary acknowledgement. */
    @Query("SELECT COUNT(*) FROM outbox WHERE source = 'local' AND delivered_to_primary = 0")
    fun undeliveredCount(): Flow<Int>

    /**
     * ✅ (2026-09-25) استرداد الانهيار — عقد P0-H في Flutter: صفوف حُجزت
     * processing قبل الدفع وانهار التطبيق قبل إتمامه تبقى معلقة للأبد لأن
     * getPendingPrimary لا يعيد إلا pending. تُستدعى عند إقلاع التطبيق
     * (AutoSyncEngine) لتُعاد كل المحجوزات إلى pending.
     */
    @Query("UPDATE outbox SET processing_status = 'pending' WHERE processing_status = 'processing'")
    suspend fun recoverStaleProcessing(): Int

    /**
     * Dead-letter rows: locally-originated rows that exhausted retries or got
     * permanent rejections (validation_error/conflict). Marked as
     * delivered_to_primary=1 (so they don't block the queue) but kept with
     * primary_processing_status='failed' and primary_last_error set.
     * Used for manual review/retry from the sync diagnostics screen.
     */
    @Query("SELECT * FROM outbox WHERE delivered_to_primary = 1 AND primary_processing_status = 'failed' AND source = 'local' ORDER BY client_ts DESC")
    fun getDeadLetterPrimary(): Flow<List<OutboxEntity>>

    /**
     * Retry a dead-letter row by resetting its primary status to pending.
     * The row will be re-pushed on the next sync cycle.
     */
    @Query("UPDATE outbox SET delivered_to_primary = 0, primary_processing_status = 'pending', primary_attempts = 0, primary_last_error = NULL WHERE id = :id AND primary_processing_status = 'failed'")
    suspend fun retryDeadLetter(id: Long): Int
}
