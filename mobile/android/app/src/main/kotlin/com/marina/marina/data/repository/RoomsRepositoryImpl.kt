package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.StatusUtils
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class RoomsRepositoryImpl @Inject constructor(
    private val roomsDao: RoomsDao,
    private val bookingsDao: BookingsDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : RoomsRepository {

    override fun getAll(): Flow<List<Room>> =
        roomsDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override suspend fun getAllOnce(): List<Room> =
        roomsDao.getAllOnce().map { it.toDomain() }

    override suspend fun insert(room: Room): Long {
        return databaseTransaction {
            // ✅ (2026-10-06) الطوابع بالثواني — نظير `Time.nowEpoch()` في
            // `rooms_dao.dart:insertOne` (createdAt/updatedAt/lastModified = now).
            // الميلي ثانية كان يُفسد «آخر كتابة تفوز» في الاتجاهين (انظر SyncEpochs).
            val now = SyncEpochs.nowSeconds()
            val prepared = room.copy(
                localUuid = room.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (room.createdAt == 0L) now else room.createdAt,
                updatedAt = now
            )
            val entity = prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now)
            val id = roomsDao.insert(entity)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject("rooms", "insert", entity.localUuid, entity.copy(id = id))
            return@databaseTransaction id

        }
    }

    override suspend fun update(room: Room) {
        databaseTransaction {
            // ✅ نظير `rooms_dao.dart:updateById`: updatedAt/lastModified = now(ثوانٍ)
            // و`version = existing.version + 1`. قبل الإصلاح: `last_modified` كان
            // يُكتب صفراً (لا يوجد في نموذج المجال أصلاً!) فيفوز صف الخادم الأقدم
            // على تعديلنا، و`updateStatus` كان يكتب ميلي ثانية فيُرفض الخادم للأبد.
            val now = SyncEpochs.nowSeconds()
            val existing = roomsDao.getById(room.id)
            val prepared = room.copy(updatedAt = now)
            val saved = prepared.toEntity().copy(
                // الهوية تبقى ثابتة حتى لو جاء النموذج بلا uuid (نفس عقد Dart).
                localUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { java.util.UUID.randomUUID().toString() },
                createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                lastModified = now,
                lastModifiedEpoch = now,
                version = (existing?.version ?: prepared.version) + 1
            )
            roomsDao.update(saved)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject("rooms", "update", saved.localUuid, saved, baseObject = existing)

        }
    }

    override suspend fun softDelete(id: Long) {
        databaseTransaction {
            // Dart rooms_repository.dart l.149-186 — a room with an active booking
            // cannot be deleted (the guest is still living in it).
            val room = roomsDao.getById(id) ?: return@databaseTransaction
            val activeBooking = bookingsDao.getActiveBookingForRoom(room.roomNumber)
            if (activeBooking != null) {
                val guest = activeBooking.guestName.ifBlank { "غير معروف" }
                error("لا يمكن حذف الغرفة ${room.roomNumber}: يوجد حجز نشط (الضيف: $guest)")
            }
            // ✅ (2026-10-06) عقد Dart `rooms_dao.softDelete`: الطوابع بالثواني
            // **وإدراج عملية outbox** تحمل أعمدة القبورة (deleted_at/updated_at)
            // — قبل الإصلاح لم يكن الحذف يُرفع إطلاقاً فيبقى الصف حياً على D1
            // وعلى بقية الأجهزة (وهو من «الحذف لا ينتشر» في المزامنة).
            val now = SyncEpochs.nowSeconds()
            val uuid = room.localUuid.ifBlank {
                java.util.UUID.randomUUID().toString()
            }
            roomsDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != room.localUuid) {
                roomsDao.update(
                    room.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            // الكيان كما حُفظ بالضبط (أعمدة SQL الثلاثة فوق الصف المقروء).
            val saved = room.copy(
                localUuid = uuid, deletedAt = now,
                updatedAt = now, lastModified = now
            )
            // فجوة #28: الحذف يُرسل op="delete" لا "update" (كان يعمل فقط لأن
            // الحمولة تحمل deleted_at — اختلاف عقدي هش).
            outboxRepository.enqueueObject("rooms", "delete", saved.localUuid, saved)

        }
    }

    override suspend fun getByNumber(roomNumber: String): Room? =
        roomsDao.getByNumber(roomNumber)?.toDomain()

    /**
     * إعادة ضبط إشغال **كل** الغرف من الحجوزات النشطة — منقول حرفياً من Dart
     * `RoomsRepository.refreshAllRoomOccupancy` (rooms_repository.dart l.221-258):
     *
     * 1. مجموعة أرقام الغرف التي لها حجز **غير محذوف ناعمياً** و**نشط**
     *    (`status IN activeBookingStatuses` الخام في SQL — نظير `selectOnly`).
     * 2. لكل غرفة غير محذوفة:
     *    - `shouldBeOccupied && !isRoomOccupied` ⇒ «محجوزة»
     *    - `!shouldBeOccupied && !isRoomAvailable` ⇒ «شاغرة»
     *    - غير ذلك: تُترك كما هي (لا كتابة بلا داعٍ).
     *
     * **انحراف مقصود عن Dart (قرار إصلاح 2026-12-22)**: الغرفة «صيانة»
     * تُحفظ كما هي ولا تُعاد إلى «شاغرة»/«محجوزة» بهذا المسح — الصيانة
     * حالة تشغيلية يضعها الموظف يدوياً، وإلغاؤها ضمنياً عند كل مغادرة/
     * حفظ حجز كان يُدخل غرفة معطّلة للبيع. لا تُرفع الصيانة إلا بتغيير
     * حالة صريح من شاشة الغرف.
     *
     * الفرق البنيوي الوحيد: Dart يُحدّث بـ`updateByRoomNumber` لكل غرفة على حدة
     * (معاملة مستقلة لكل غرفة)، ونحن نُعيد استخدام [update] نفسه — نفس الطوابع
     * (ثوانٍ) ونفس `version+1` ونفس إدراج الـoutbox.
     */
    override suspend fun refreshAllRoomOccupancy(originIsServer: Boolean) {
        val occupiedRoomNumbers = bookingsDao.listActivelyOccupiedRoomNumbers().toSet()
        val rooms = roomsDao.getAllOnce()
        for (room in rooms) {
            // الصيانة تُحفظ: لا كتابة ولا outbox لغرفة تحت الصيانة مهما
            // كانت حجوزاتها — رفعها قرار يدوي صريح لا أثر جانبي لمسح.
            if (StatusUtils.isRoomUnderMaintenance(room.status)) continue
            val shouldBeOccupied = occupiedRoomNumbers.contains(room.roomNumber)
            val isCurrentlyOccupied = StatusUtils.isRoomOccupied(room.status)
            val isCurrentlyAvailable = StatusUtils.isRoomAvailable(room.status)
            val target = StatusUtils.roomStatusForOccupancy(shouldBeOccupied)
            if (shouldBeOccupied && !isCurrentlyOccupied) {
                persistOccupancy(room, target, originIsServer)
            } else if (!shouldBeOccupied && !isCurrentlyAvailable) {
                persistOccupancy(room, target, originIsServer)
            }
        }
    }

    /**
     * كتابة حالة إشغال واحدة — نظير `rooms_dao.dart:updateByNumber`
     * (`updateByNumber` l.138-175): `updatedAt = now(ثوانٍ)`،
     * `lastModified = now`، `version = existing.version + 1`، وإدراج عملية
     * outbox **إلا** عند `originIsServer = true` (فما جاء من الخادم لا يُعاد
     * رفعه).
     *
     * ⚠️ دقّة نظير: في Dart يُحفظ الطابع الوارد **فقط** إذا مرّره المنادي صراحةً
     * (`originIsServer && data.lastModified.present`) — و`refreshAllRoomOccupancy`
     * **لا تمرّره** (l.246/253)، فالفرعان يختمان `last_modified = now` سواءً
     * `originIsServer` صحيحاً أو خاطئاً. كان فرعنا يترك طابع الصف كما هو (صفراً
     * في صف جديد) ⇒ تلويث `last_modified` بصفر. أُصلح ليطابق المرجع.
     */
    private suspend fun persistOccupancy(
        room: RoomEntity,
        status: String,
        originIsServer: Boolean
    ) {
        databaseTransaction {
                val now = SyncEpochs.nowSeconds()
                // إعادة قراءة داخل المعاملة: قائمة المسح قديمة، والكتابة
                // الكاملة فوقها كانت ستمحو تعديلاً متزامناً على أعمدة أخرى،
                // وصيانة وُضعت بعد قراءة القائمة لا يلغيها هذا المسح.
                val fresh = roomsDao.getById(room.id) ?: return@databaseTransaction
                if (StatusUtils.isRoomUnderMaintenance(fresh.status)) {
                    return@databaseTransaction
                }
                if (originIsServer) {
                    roomsDao.update(
                        fresh.copy(
                            status = status,
                            updatedAt = now,
                            lastModified = now,
                            lastModifiedEpoch = now,
                            version = fresh.version + 1
                        )
                    )
                    return@databaseTransaction
                }
                val saved = fresh.copy(
                    status = status,
                    updatedAt = now,
                    lastModified = now,
                    version = fresh.version + 1,
                    localUuid = fresh.localUuid.ifBlank { UUID.randomUUID().toString() }
                )
                roomsDao.update(saved)
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject("rooms", "update", saved.localUuid, saved, baseObject = fresh)
        }
    }

    override suspend fun updateStatus(id: Long, newStatus: String) {
        databaseTransaction {
            // ثوانٍ لا ميلي — كان هذا الموضع أخطر مصادر التسميم (أي نقرة على
            // شاشة الغرف تُقفل استقبال تحديثات الخادم لذلك الصف إلى الأبد).
            val now = SyncEpochs.nowSeconds()
            val room = roomsDao.getById(id) ?: return@databaseTransaction
            val saved = room.copy(
                status = newStatus,
                updatedAt = now,
                lastModified = now,
                version = room.version + 1,
                // Keep localUuid stable: the entity row is updated in place.
                localUuid = room.localUuid.ifBlank { java.util.UUID.randomUUID().toString() }
            )
            roomsDao.update(saved)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject("rooms", "update", saved.localUuid, saved, baseObject = room)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
