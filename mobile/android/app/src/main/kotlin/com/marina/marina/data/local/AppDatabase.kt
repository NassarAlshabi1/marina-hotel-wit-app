package com.marina.marina.data.local

import androidx.room.Database
import androidx.room.RoomDatabase
import com.marina.marina.data.local.dao.AncestorCacheDao
import com.marina.marina.data.local.dao.AppSessionsDao
import com.marina.marina.data.local.dao.AppUsersDao
import com.marina.marina.data.local.dao.AutoFixRunsDao
import com.marina.marina.data.local.dao.DevicesDao
import com.marina.marina.data.local.dao.IntegrityViolationsDao
import com.marina.marina.data.local.dao.RestoreFixLogDao
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.dao.SyncLogDao
import com.marina.marina.data.local.dao.SyncQueueDao
import com.marina.marina.data.local.dao.SyncRemoteMetaDao
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.dao.BlacklistEntriesDao
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.CashTransactionsDao
import com.marina.marina.data.local.dao.GuestInfosDao
import com.marina.marina.data.local.dao.HotelDayLedgerDao
import com.marina.marina.data.local.dao.PaymentVoidsDao
import com.marina.marina.data.local.dao.PriceAdjustmentsDao
import com.marina.marina.data.local.dao.SalaryCarryOverLogsDao
import com.marina.marina.data.local.dao.SalaryCyclesDao
import com.marina.marina.data.local.dao.SalaryPaymentsDao
import com.marina.marina.data.local.dao.BookingNotesDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.local.dao.EmployeesDao
import com.marina.marina.data.local.dao.ExpensesDao
import com.marina.marina.data.local.dao.InventoryDao
import com.marina.marina.data.local.dao.OutboxDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.dao.SalaryWithdrawalsDao
import com.marina.marina.data.local.dao.ShiftNotesDao
import com.marina.marina.data.local.entity.AncestorCacheEntity
import com.marina.marina.data.local.entity.AppSessionEntity
import com.marina.marina.data.local.entity.AppUserEntity
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.local.entity.AutoFixRunEntity
import com.marina.marina.data.local.entity.DeviceInfoEntity
import com.marina.marina.data.local.entity.IntegrityViolationEntity
import com.marina.marina.data.local.entity.RestoreFixLogEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.local.entity.SyncLogEntity
import com.marina.marina.data.local.entity.SyncQueueEntity
import com.marina.marina.data.local.entity.SyncRemoteMetaEntity
import com.marina.marina.data.local.entity.BlacklistEntryEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.GuestInfoEntity
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.local.entity.PaymentVoidEntity
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import com.marina.marina.data.local.entity.SalaryCarryOverLogEntity
import com.marina.marina.data.local.entity.SalaryCycleEntity
import com.marina.marina.data.local.entity.SalaryPaymentEntity
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNoteEntity
import com.marina.marina.data.local.entity.CashTransactionEntity
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.InventoryItemEntity
import com.marina.marina.data.local.entity.InventoryTransactionEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import com.marina.marina.data.local.entity.ShiftNoteEntity
import com.marina.marina.data.local.entity.SyncStateEntity

@Database(
    entities = [
        com.marina.marina.data.local.entity.PendingSyncLinkEntity::class,
        RoomEntity::class,
        BookingEntity::class,
        BookingNoteEntity::class,
        EmployeeEntity::class,
        ExpenseEntity::class,
        CashTransactionEntity::class,
        PaymentEntity::class,
        DebtEntity::class,
        ShiftNoteEntity::class,
        OutboxEntity::class,
        SyncStateEntity::class,
        InventoryItemEntity::class,
        InventoryTransactionEntity::class,
        SalaryWithdrawalEntity::class,
        BookingNightEntity::class,
        HotelDayLedgerEntity::class,
        PriceAdjustmentEntity::class,
        BookingPriceAdjustmentEntity::class,
        PaymentVoidEntity::class,
        GuestInfoEntity::class,
        SalaryCycleEntity::class,
        SalaryPaymentEntity::class,
        SalaryCarryOverLogEntity::class,
        com.marina.marina.data.local.entity.SyncQuarantineEntity::class,
        BlacklistEntryEntity::class,
        AuditLogEntity::class,
        AutoFixRunEntity::class,
        IntegrityViolationEntity::class,
        AppSessionEntity::class,
        RestoreFixLogEntity::class,
        SyncQueueEntity::class,
        SyncLogEntity::class,
        SyncConflictEntity::class,
        AncestorCacheEntity::class,
        SyncRemoteMetaEntity::class,
        AppUserEntity::class,
        DeviceInfoEntity::class,
        com.marina.marina.data.local.entity.FinanceSnapshotEntity::class,
        com.marina.marina.data.local.entity.CustomListItemEntity::class
    ],
    version = AppDatabase.SCHEMA_VERSION,
    exportSchema = true
)
abstract class AppDatabase : RoomDatabase() {
    abstract fun maintenanceDao(): com.marina.marina.data.local.dao.MaintenanceDao
    abstract fun syncQuarantineDao(): com.marina.marina.data.local.dao.SyncQuarantineDao
    abstract fun pendingSyncLinksDao(): com.marina.marina.data.local.dao.PendingSyncLinksDao

    abstract fun roomsDao(): RoomsDao
    abstract fun bookingsDao(): BookingsDao
    abstract fun paymentsDao(): PaymentsDao
    abstract fun employeesDao(): EmployeesDao
    abstract fun expensesDao(): ExpensesDao
    abstract fun debtsDao(): DebtsDao
    abstract fun bookingNotesDao(): BookingNotesDao
    abstract fun shiftNotesDao(): ShiftNotesDao
    abstract fun outboxDao(): OutboxDao
    abstract fun inventoryDao(): InventoryDao
    abstract fun salaryWithdrawalsDao(): SalaryWithdrawalsDao
    abstract fun bookingNightsDao(): BookingNightsDao
    abstract fun hotelDayLedgerDao(): HotelDayLedgerDao
    abstract fun priceAdjustmentsDao(): PriceAdjustmentsDao
    abstract fun bookingPriceAdjustmentsDao(): BookingPriceAdjustmentsDao
    abstract fun paymentVoidsDao(): PaymentVoidsDao
    abstract fun guestInfosDao(): GuestInfosDao
    abstract fun salaryCyclesDao(): SalaryCyclesDao
    abstract fun salaryPaymentsDao(): SalaryPaymentsDao
    abstract fun salaryCarryOverLogsDao(): SalaryCarryOverLogsDao
    abstract fun blacklistEntriesDao(): BlacklistEntriesDao
    abstract fun auditLogsDao(): AuditLogsDao
    abstract fun cashTransactionsDao(): CashTransactionsDao
    abstract fun autoFixRunsDao(): AutoFixRunsDao
    abstract fun integrityViolationsDao(): IntegrityViolationsDao
    abstract fun appSessionsDao(): AppSessionsDao
    abstract fun restoreFixLogDao(): RestoreFixLogDao
    abstract fun syncQueueDao(): SyncQueueDao
    abstract fun syncLogDao(): SyncLogDao
    abstract fun syncConflictsDao(): SyncConflictsDao
    abstract fun ancestorCacheDao(): AncestorCacheDao
    abstract fun syncRemoteMetaDao(): SyncRemoteMetaDao
    abstract fun appUsersDao(): AppUsersDao
    abstract fun devicesDao(): DevicesDao
    abstract fun financeSnapshotsDao(): com.marina.marina.data.local.dao.FinanceSnapshotsDao
    abstract fun customListsDao(): com.marina.marina.data.local.dao.CustomListsDao

    companion object {
        const val DATABASE_NAME = "marina_hotel.db"
        /** 80: sync_origin على 20 جدولاً + حقول D1 الحي الناقصة (تدقيق 2026-12-10). */
        /** 81: فهرس فريد local_uuid (22 جدولاً + custom_list_items) مع إصلاح
         *  الفارغ/المكرر، رفقاء *_uuid لروابط بند 14 مع backfill، وتوافق
         *  NOT NULL مع D1 في price_adjustments/booking_price_adjustments
         *  (توجيه المالك 2026-12-13: ربط الجداول uuid، لا اعتماد على id). */
        /** 82: قيد فريد جزئي (booking_uuid_cache, hotel_day_key) على
         *  الليالي الحية ذات المفاتيح غير الفارغة — نظير فهرس D1 في
         *  0019، مع backfill للذاكرة الفارغة وdedupe حتمي للمكرر الحي. */
        /** 83: sync_origin للجداول الستة المتبقية. */
        /** 84: sync_conflicts.hidden_at — إخفاء تاريخي بلا حذف لضجيج
         *  dropped_fields:__upload_booking_totals بالضبط، ولاحقاً
         *  adoption_failed:merged بعد تحقق فقط. */
        /** 85: فهرس ancestor_cache(entity, localUuid) لاستعلامات الهوية —
         *  CREATE INDEX فقط (مراجعة UUID 2026-12-30، S14). */
        const val SCHEMA_VERSION = 85
    }
}
