# تنفيذ إعادة بناء ليالي الحجز بعد السحب (Android/Kotlin)

> **الحالة:** منفَّذ محلياً في شجرة العمل، **غير مدفوع** إلى الفرع (لا `push` ولا PR)، وغير مُودَع في commit.
> **التاريخ:** 2026-12-08.
> **الأساس:** `agent/android-cloudflare` عند `c25d84b` (بعد `git fetch` و`merge --ff-only`).
> **الوثيقة المرافقة للتصميم:** [nights-rebuild-after-pull.md](nights-rebuild-after-pull.md).

---

## 1. المشكلة التي يحلها التنفيذ

بعد دورة سحب، كان Android يكتب الحقول المشتقة في `bookings` فقط. صفوف `booking_nights` تبقى كما وصلت، و`BookingFinancials` يقرأ الدفتر أولاً (`domain/util/BookingFinancials.kt:69`)، فأي ليلة مسحوبة بـ`final_rate = 0` أو بتعديل قديم تُنتج إجمالياً خاطئاً يبقى خاطئاً.

كذلك كان المحرك الموحّد `EnhancedBookingCalculationService` يعيد الليالي المخزنة كما هي بلا إعادة حساب (`:99`)، فلا يوجد أي مسار يصلح الصفوف.

---

## 2. ما تم تغييره — قائمة الملفات

| الملف | التغيير | حالة git |
|---|---|---|
| `mobile/android/app/src/main/kotlin/com/marina/marina/data/sync/IdGen.kt` | **جديد** — UUIDv5 حتمي لليلة | untracked |
| `mobile/android/app/src/main/kotlin/com/marina/marina/data/repository/BookingNightsRebuildService.kt` | **جديد** — خدمة إعادة البناء | untracked |
| `mobile/android/app/src/test/java/com/marina/marina/data/repository/BookingNightsRebuildTest.kt` | **جديد** — 8 اختبارات | untracked |
| `.../data/local/dao/BookingNightsDao.kt` | 3 استعلامات كتابة مشتقة بلا مزامنة | modified |
| `.../data/repository/EnhancedBookingCalculationService.kt` | `forceRecompute` + إعادة البناء والكتابة | modified |
| `.../data/repository/SyncManager.kt` | حقن الخدمة + ترتيب ليالٍ ثم إجماليات | modified |
| `.../test/.../SyncPullParityTest.kt`, `SyncWireFieldParityTest.kt`, `SyncIngestorRegistryTest.kt`, `BookingDerivedRefreshParityTest.kt` | تمرير المعامل السابع الجديد لبناء `SyncManager` | modified |

---

## 3. تفصيل كل تغيير

### 3.1 `data/sync/IdGen.kt` (جديد)

`IdGen.bookingNightUuid(bookingLocalUuid, hotelDayKey)` = UUIDv5 على `Namespace.url` بالاسم:

```
marina:booking_night:<uuid بلا شرطات، lowercase>:<hotelDayKey>
```

مطابق حرفياً لـ`IdGen.bookingNightUuid` في Dart (`utils/id.dart:13`). لم يكن هناك مكافئ في Android، فكان كل جهاز يولّد هوية مختلفة لليلة نفسها.

**تحقق:** 3 متجهات ثابتة مولّدة بـ`uuid.uuid5(NAMESPACE_URL, …)` في Python ومثبتة في الاختبار:

| حجز | يوم | UUIDv5 |
|---|---|---|
| `calc-b1` | `2026-01-01` | `52231506-32cd-54b5-942f-2830652072d7` |
| `A1B2C3D4-1111-2222-3333-444455556666` | `2026-03-14` | `b9e207a3-f306-5703-ae68-01f29d05c688` |
| `book-uuid` | `2099-12-31` | `b7e34dcb-1b9d-5076-97d5-48c55f718299` |

### 3.2 `BookingNightsDao.kt` (3 استعلامات)

| الدالة | الغرض | ما لا تلمسه |
|---|---|---|
| `getAllByBookingIncludingDeleted(bookingId)` | قراءة كل الصفوف بما فيها المحذوفة ناعماً، لتفادي إدراج نسخة ثانية ليوم محذوف | — |
| `updateComputedRates(...)` | تحديث `base_rate` / `adjustment` / `final_rate` / `nightly_rate` / `applied_adjustment_uuid` / `applied_adjustments_json` / `sequence` / `booking_uuid_cache` / `updated_at` | `last_modified`, `last_modified_epoch`, `version`, `local_uuid`, `created_at`, `server_id`, `origin`, `device_id` |
| `softDeleteDerived(id, deletedAt, iso)` | حذف ناعم لليلة خرجت من نطاق الحساب | نفس ما سبق |

لا واحدة منها تدرج في `outbox`، وهذا مقصود: الكتابة هنا اشتقاق محلي لا تعديل مستخدم.

### 3.3 `EnhancedBookingCalculationService.kt`

**أ) معامل جديد — عقد القراءة محفوظ:**

```kotlin
suspend fun buildNightlyBreakdown(
    booking: Booking,
    nowMillis: Long = System.currentTimeMillis(),
    forceRecompute: Boolean = false
)
```

مع `forceRecompute = false` يبقى السلوك القديم: الدفتر المخزَّن يُعاد كما هو. مع `true` يُعاد بناء التفكيك من سعر الغرفة الحالي والخصم وتعديلات `booking_price_adjustments` النشطة.

**ب) مدخل إعادة البناء:**

```kotlin
suspend fun rebuildNightsForBooking(booking: Booking, nowMillis: Long): Int
```

- حجز مجمّد (`actual_checkout` ماضٍ): بلا ليالٍ ⇒ `0` ولا يُختلق دفتر. بليالٍ ⇒ `reconcileFrozenNights`.
- حجز نشط: `buildNightlyBreakdown(forceRecompute = true)` ثم `reconcileComputedNights`.

**ج) `reconcileComputedNights` — قاعدة التطبيق:**

1. رفض التفكيك إن كان فيه مفتاح فارغ أو مكرر (تسجيل وتخطٍّ، بلا استثناء).
2. مطابقة بـ`(booking_local_id, hotel_day_key)` — لا بالـ`id`.
3. صف قائم ⇒ مقارنة كل القيم (بتسامح `0.005`) ثم `updateComputedRates` عند الاختلاف فقط. `local_uuid` لا يتغيّر.
4. يوم غير موجود ⇒ إدراج بـ`IdGen.bookingNightUuid`، `origin = "derived"`، `last_modified = 0`.
5. يوم موجود لكن محذوف ناعماً ⇒ **تخطٍّ بلا إحياء**: القبر قد يكون قادماً من جهاز آخر، والإحياء بلا رفع يقلب القرار بين الأجهزة.
6. صف نشط خارج نطاق الحساب ⇒ `softDeleteDerived`.

**د) `reconcileFrozenNights` — بلا إعادة تسعير:**

- الأساس التاريخي يُقرأ من `base_rate` إن وُجد، وإلا يُستنتج `final_rate - adjustment` (نفس `_storedBaseRate` في Dart).
- التعديلات الحالية تُعاد حسب مفتاح اليوم (`coversHotelDayKey` / `nightAmount`) مع الخصم التراكمي لأول الليالي.
- `final = (base + adjustment)` مقصوصة بين `0` و`base × 100`.
- **بلا مصدر تعديل محلي** (`adjustments.isEmpty() && legacyDiscount <= 0`) ⇒ لا كتابة أصلاً، كي لا تُصفَّر قيمة مخزَّنة وصل مصدرها متأخراً.
- لا إدراج ولا حذف في هذا المسار.

**هـ) مساعدات:** `storedBaseRate`, `deterministicNightUuid`, `appliedJson`, `sameMoney`, `TAG`.

### 3.4 `BookingNightsRebuildService.kt` (جديد)

```kotlin
suspend fun rebuildAfterPull(nowMillis: Long = System.currentTimeMillis()): Int
suspend fun rebuildForBooking(bookingId: Long, nowMillis: Long = System.currentTimeMillis()): Int
```

- `AtomicBoolean running` يمنع دورتين متداخلتين (نفس نمط `BookingDerivedRefreshService`).
- يمرّ على الحجوزات النشطة (`listDerivedRefreshCandidates` + `StatusUtils.isBookingActive`) والمكتملة (`listFrozenCompletedCandidates` مع `checkout <= moment`).
- معاملة واحدة لكل الدورة؛ فشل حجز واحد يُسجَّل ويُتخطى، ولا يُسقط الدورة.
- `NIGHTS_REBUILD_ENTITIES = { bookings, booking_nights, price_adjustments, booking_price_adjustments }` — `payments` و`payment_voids` خارجها عمداً لأنها تغيّر الإجماليات لا سعر ليلة.

### 3.5 `SyncManager.kt`

- معامل بناء سابع: `nightsRebuild: BookingNightsRebuildService`.
- `refreshDerivedAfterCycle` صار:

```kotlin
val totalsAffected = BookingDerivedRefreshService.affectsDerived(pulledEntities)
val nightsAffected = pulledEntities.any { it in BookingNightsRebuildService.NIGHTS_REBUILD_ENTITIES }
if (!totalsAffected && !nightsAffected) return
if (nightsAffected) nightsRebuild.rebuildAfterPull()   // الليالي أولاً
if (totalsAffected) derivedRefresh.refreshAllActiveBookings()
```

الترتيب مقصود: جمع الإجماليات من صفوف لم تُصحَّح بعد يعطي رقماً خاطئاً.

### 3.6 تحديث مواقع الاختبار

تغيّر توقيع `SyncManager`، فحُدِّثت مواضع البناء في:

- `SyncPullParityTest.kt` (+import)
- `SyncWireFieldParityTest.kt` (+import)
- `BookingDerivedRefreshParityTest.kt` (`nightsRebuild()` مساعدة)
- `SyncIngestorRegistryTest.kt` (`nightsRebuild()` مساعدة + 7 مواضع)

---

## 4. قواعد الكتابة — مرجع سريع

| الحالة | يُكتب | لا يُكتب |
|---|---|---|
| ليلة قائمة تغيّر سعرها | القيم المحسوبة + `updated_at` | `last_modified`, `version`, `outbox`, `local_uuid` |
| ليلة ناقصة | صف جديد بـUUID حتمي، `origin = derived`, `last_modified = 0` | `outbox` |
| ليلة زائدة | حذف ناعم (`deleted_at`) | `outbox`, `last_modified` |
| ليلة محذوفة عادت للنطاق | لا شيء | إحياء محلي |
| حجز منتهٍ بلا ليالٍ | لا شيء | اختلاق دفتر |
| حجز منتهٍ بمصدر تعديل | قيم مشتقة من الأساس التاريخي | إعادة تسعير بسعر الغرفة الحالي |
| حجز منتهٍ بلا مصدر تعديل | لا شيء | تصفير القيم المخزَّنة |

---

## 5. ما لم يُنفَّذ (حدود متعمَّدة)

1. **الليلة المُدرجة لا تُرفع**: تُحفظ محلياً بـ`last_modified = 0` ولا تُضاف إلى `outbox`، فلا تصل الأجهزة الأخرى حتى يعدّلها المستخدم. القرار مفتوح في وثيقة التصميم (القسم 8).
2. **لا إحياء للقبر**: يخالف Dart، لكنه يمنع تذبذب `deleted_at` بين الأجهزة.
3. **لا تقليص لنطاق الحجوزات**: تُمسح كل الحجوزات النشطة/المكتملة عند أي كيان مؤثر، لا الصفوف المتأثرة فقط (يحتاج معرّفات من `SyncIngestorRegistry`).
4. **المسار المحلي (`refreshForBookingId`) لا يلمس الليالي** — التغيير يخص دورة السحب فقط.
5. **`coversHotelDayKey` لم يُعدَّل**: تعديل بلا `endHotelDay` يسري على يوم واحد فقط (السلوك الحالي)، بينما Dart يجعله سارياً من `effectiveHotelDay` بلا نهاية. تغييره يمسّ تسعيراً قائماً، فتُرك خارج نطاق هذه الإصلاحات.

---

## 6. الاختبارات المضافة

`mobile/android/app/src/test/java/com/marina/marina/data/repository/BookingNightsRebuildTest.kt` — Robolectric + Room في الذاكرة:

| الاختبار | يثبت |
|---|---|
| `bookingNightUuidMatchesReferenceVectors` | مطابقة UUIDv5 لثلاثة متجهات مرجعية |
| `rebuildFillsZeroRatesInPlaceWithoutOutboxOrLastModified` | الصف صفر الأسعار يُصحَّح في مكانه، الهوية و`last_modified` ثابتان، `outbox = 0` |
| `secondRunWritesNothing` | إعادة التشغيل الثانية = 0 كتابة |
| `missingNightGetsDeterministicUuid` | الإدراج بـUUID الحتمي و`sequence` و`booking_uuid_cache` و`origin = derived` |
| `extraNightIsSoftDeletedWithoutOutbox` | الليلة الزائدة تُحذف ناعماً بلا outbox و`last_modified` ثابت |
| `frozenStayKeepsStoredBaseRate` | الحجز المنتهي يحفظ `base_rate = 80` رغم سعر الغرفة 200، ويضيف التعديل الجديد فقط |
| `frozenStayWithoutAdjustmentSourceKeepsStoredValues` | لا مصدر تعديل ⇒ 0 كتابة وقيم مخزَّنة كما هي |
| `frozenStayWithoutNightsIsNotInvented` | لا دفتر مختلق لحجز منتهٍ |
| `buildNightlyBreakdownKeepsStoredLedgerUnlessForced` | العقد القديم محفوظ عند `forceRecompute = false` |

---

## 7. التحقق

**الأمر المستخدم (محلي، على الجهاز):**

```bash
cd mobile/android
export GRADLE_USER_HOME=/data/user/0/com.androidharness.app/files/.harness-scratch/gradle-home
export TMPDIR=/data/user/0/com.androidharness.app/files/.harness-scratch/tmp
export JAVA_TOOL_OPTIONS="-Djava.io.tmpdir=$TMPDIR"
bash ./gradlew :app:testDebugUnitTest \
  --tests "com.marina.marina.data.repository.BookingNightsRebuildTest" \
  --console=plain --no-daemon
```

**تهيئة البيئة المطلوبة على الهاتف (خارج git):**

- `local.properties` بـ`sdk.dir` (ملف مستبعَد من git).
- مجلد `build-tools/35.0.0` بروابط رمزية إلى `aapt2`/`d8`/`apksigner` من البادئة، لأن SDK الكامل غير مثبّت.
- `GRADLE_USER_HOME` و`TMPDIR` في مساحة تنفيذ خاصة (تخزين المشاركة لايدعم صلاحية التنفيذ، و`java.io.tmpdir` الافتراضي كان مسار Termux غير موجود).

**نتيجة التشغيل:** لم يكتمل بعد عند كتابة هذه الوثيقة — التشغيل الأول فشل قبل البناء بسبب `java.io.tmpdir`، والثاني كان ما زال يعمل (تنزيل تبعيات Gradle). لا يُدَّعى نجاح أي اختبار حتى تظهر نتيجته الفعلية؛ سيُحدَّث هذا القسم بالنتيجة عند اكتمالها.

---

## 8. ملاحظة النشر

كل ما ورد هنا موجود في شجرة العمل المحلية فقط: **لا commit، ولا push، ولا PR.** لم يُعدَّل أي ملف في الفرع البعيد.
