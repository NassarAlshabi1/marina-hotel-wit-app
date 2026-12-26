package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import com.marina.marina.data.local.entity.PendingSyncLinkEntity

@Dao
interface PendingSyncLinksDao {
    // REPLACE مقصود ومحصور: put بالمفتاح المركّب (entity, localUuid) وحده — أحدث حمولة مؤجلة تغلب، بلا قيد فريد آخر ولا أبناء.
    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun put(row: PendingSyncLinkEntity)

    @Query("SELECT * FROM pending_sync_links")
    suspend fun getAll(): List<PendingSyncLinkEntity>

    @Query("DELETE FROM pending_sync_links WHERE entity = :entity AND localUuid = :localUuid")
    suspend fun remove(entity: String, localUuid: String)

    /** حذف مشروط ببقاء الحمولة كما لُقطت — نسخة أحدث لا تُمس. */
    @Query(
        "DELETE FROM pending_sync_links WHERE entity = :entity " +
            "AND localUuid = :localUuid AND payload = :payload"
    )
    suspend fun removeIfPayload(entity: String, localUuid: String, payload: String): Int

    @Query("DELETE FROM pending_sync_links")
    suspend fun clear()
}
