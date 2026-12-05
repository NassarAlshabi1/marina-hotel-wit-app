# مراجعة قابلية فصل `AppwriteSyncManager`

## النطاق

تمت مراجعة `lib/services/appwrite_sync_manager.dart` بعد فصل الـ Facade غير المستخدم وإنشاء `SyncManagerPort`. الملف ما زال يحتوي على أكثر من 12 ألف سطر، ويجمع دورة حياة التطبيق، جدولة المزامنة، السحب، الدفع، حل التعارضات، تحويل النماذج، وإصلاحات مالية خاصة.

الهدف من الخطة التالية هو فصل المسؤوليات مع الحفاظ على السلوك الحالي، خصوصًا العمل دون اتصال، وDelta Sync، وعدم إحياء السجلات المحذوفة.

## الوحدات المرشحة للفصل

### 1. `SyncScheduler` — أولوية عالية

**النطاق الحالي:**

- `startAutoSync`
- `stopAutoSync`
- `_startFailedRetryTimer`
- `_enableDebouncedPush`
- `_foregroundPullInFlight`
- `pullOnForegroundIfDue`
- ثوابت وقراءة/حفظ checkpoint الخاص بالسحب

**المسؤولية المقترحة:** إدارة timers، debounce، منع التشغيل المتوازي، وتحديد موعد Delta Sync بعد مرور ساعة. يجب أن تعتمد على واجهة صغيرة مثل `SyncCoordinatorPort` بدل استيراد God class.

**مكسب الاختبار:** اختبارات زمنية مع `fake_async` دون Appwrite أو قاعدة بيانات.

### 2. `SyncPreferences` أو `SyncCheckpointStore` — أولوية عالية

**النطاق الحالي:**

- `readLastSuccessfulPullEpoch`
- `saveLastSuccessfulPullTime`
- `isForegroundPullDue`
- `canAttemptForegroundPull`
- `_loadSettings`
- `_saveSettings`

**المسؤولية المقترحة:** تخزين إعدادات المزامنة وcheckpoint في `SharedPreferences` مع سياسة واضحة: لا يُحفظ checkpoint إلا بعد دورة سحب مكتملة، ولا يُعتبر الفشل أو السحب الجزئي نجاحًا.

### 3. `RemoteDocumentDeduplicator` — أولوية عالية

**النطاق الحالي:**

- `_canonicalDedupKey`
- `_docRecency`
- `_collapseDuplicateRemoteDocuments`
- `_extractUpdatedAtSec`

**المسؤولية المقترحة:** تطبيع UUID، اختيار النسخة الأحدث، وإزالة التكرار قبل تمرير المستندات إلى adapters. هذه وحدة pure تقريبًا ويمكن اختبارها بالكامل دون خدمات خارجية.

### 4. `ConflictResolutionCoordinator` — أولوية عالية

**النطاق الحالي:**

- `_isRemoteDataNewer`
- `_isRemoteDataNewerLegacy`
- `enqueueMergedForCloudPush`
- `supersedeConflictingOutboxOps`
- `_occCheckAndMerge`
- `_logConcurrentConflict`

**المسؤولية المقترحة:** تطبيق سياسة Cloud Wins، 3-way merge، vector clock، وتعليم عمليات outbox المتعارضة بحالة `superseded_by_cloud`.

**قيد مهم:** يجب ألا تعيد الوحدة السجلات المحذوفة. يجب اعتبار tombstone المحلي أو البعيد قرارًا دائمًا ما لم توجد سياسة صريحة لعكس الحذف.

### 5. `OutboxProcessor` — أولوية عالية

**النطاق الحالي:**

- `_processOutboxEntry`
- `_process*Entry` لجميع الكيانات
- `_handleDeleteOp`
- `_addIdempotencyKey` بعد نقله إلى utility
- `_filterPayload`
- `_isPermanentValidationError`

**المسؤولية المقترحة:** أخذ batch، retry/backoff، idempotency، تصنيف الأخطاء الدائم/القابل لإعادة المحاولة، ومعالجة delete/tombstone.

**التصميم المقترح:**

```text
OutboxProcessor
  ├── OutboxRetryPolicy
  ├── IdempotencyKeyBuilder
  ├── EntityPushHandlerRegistry
  └── SyncManagerPort
```

### 6. `EntityPushHandlerRegistry` — أولوية متوسطة

**النطاق الحالي:**

- `_processRoomEntry`
- `_processBookingEntry`
- `_processExpenseEntry`
- `_processPaymentEntry`
- `_processDebtEntry`
- `_processEmployeeEntry`
- وبقية معالجات outbox الخاصة بالكيانات

**المسؤولية المقترحة:** ربط اسم الكيان بمعالج typed. هذا يمنع نمو `AppwriteSyncManager` كلما أضيف جدول Drift أو Collection جديدة.

### 7. `EntityPullHandlerRegistry` — أولوية متوسطة

**النطاق الحالي:**

- `_syncRooms`
- `_syncBookings`
- `_syncEmployees`
- `_syncExpenses`
- `_syncPayments`
- `_syncDebts`
- `_syncGuestInfos`
- `_syncInventoryItems`
- `_syncBookingNights`
- بقية `_sync*`

**المسؤولية المقترحة:** تطبيق المستندات البعيدة عبر adapters/repositories مع حراسة الهوية والعلاقات. يجب أن تدخل المستندات المحذوفة في مسار tombstone فقط، وألا تُرجع إلى الحالة النشطة.

### 8. `FinancialLinkReconciler` — أولوية متوسطة

**النطاق الحالي:**

- `_retryPendingFinancialLinks`
- `_resolveAndWriteMirrorExpenseId`
- `_prepareSalaryWithdrawalMirrorClaim`
- `_relinkMirrorExpenseIds`
- `_relinkExpenseWithdrawalUuids`
- `_employeeLocalUuidForId`

**المسؤولية المقترحة:** ربط المصروفات بسحوبات الرواتب وإعادة المحاولة الآمنة للعلاقات المؤجلة. هذه وحدة ذات قواعد مجال واضحة وتستحق اختبارات تكاملية مستقلة.

### 9. `SyncPayloadMapper` — أولوية متوسطة

**النطاق الحالي:**

- `_roomToRemote`
- `_bookingToRemote`
- `_expenseToRemoteWithEmployeeLink`
- `_paymentToRemote`
- `_debtToRemote`
- بقية `*_toRemote`
- `_withBookingUuid`
- `_loadBookingUuidIndex`

**المسؤولية المقترحة:** تحويل نماذج Drift إلى payloads Appwrite، مع إبقاء قواعد أسماء الحقول والتطبيع في مكان واحد.

### 10. `SyncStateRepository` — أولوية منخفضة

**النطاق الحالي:**

- `_getLocalEntityDeletedAt`
- `_getLocalLastModified`
- `_getLocalOrigin`
- `_readVectorClock`
- `_writeVectorClock`
- `_updateLastPullTs`
- دوال `*_LastModified`

**المسؤولية المقترحة:** تجميع قراءات حالة المزامنة من Drift بدل تكرارها داخل manager. يمكن تنفيذها تدريجيًا حسب entity groups.

## ترتيب التنفيذ المقترح

1. تثبيت اختبارات pure لـ `IdempotencyKeyBuilder` و`RemoteDocumentDeduplicator`.
2. استخراج `SyncCheckpointStore` و`SyncScheduler` مع إبقاء wrappers مؤقتة في manager.
3. استخراج `ConflictResolutionCoordinator` لأن `SyncManagerPort` أصبح متاحًا.
4. استخراج `OutboxProcessor` ثم نقل handlers حسب مجموعات المجال.
5. استخراج payload mappers وpull handlers.
6. استخراج `FinancialLinkReconciler` و`SyncStateRepository`.
7. بعد استقرار الاختبارات، تقليص `AppwriteSyncManager` إلى orchestrator ينسق الوحدات فقط.

## ما لا ينبغي فعله الآن

- عدم ترقية Appwrite SDK أثناء استخراج الوحدات؛ الترقية منفصلة لتقليل مساحة التغيير.
- عدم تغيير صيغة `idempotencyKey` بعد توحيدها دون migration أو توافق رجعي.
- عدم تغيير سياسة checkpoint أو حذف tombstones أثناء refactor.
- عدم نقل كل `_sync*` دفعة واحدة؛ يجب نقل مجموعة واحدة مع اختبارات regression ثم الانتقال للمجموعة التالية.

## معيار قبول كل مرحلة

- `flutter analyze` بدون أخطاء جديدة.
- اختبارات الوحدة الخاصة بالوحدة الجديدة ناجحة.
- اختبارات regression الخاصة بالمزامنة والـ outbox ناجحة.
- لا توجد استيرادات عكسية من الوحدات المستخرجة إلى God class إلا عبر عقود typed.
- لا يتم تسجيل checkpoint بعد سحب جزئي أو فاشل.
- لا تتم إعادة مزامنة السجلات ذات tombstone.
