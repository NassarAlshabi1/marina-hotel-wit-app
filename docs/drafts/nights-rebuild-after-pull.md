# مسودة: إعادة بناء الليالي المحسوبة لكل ليلة بعد السحب (Android/Kotlin)

> **الحالة:** مسودة تحليل وتصميم. لا تُطبّق أي تغييرات على الكود أو قاعدة البيانات.
> **المراجعة الثانية:** 2026-12-08، بعد إعادة جلب الفرع. النسخة الأولى كتبت على `193264d` وهي متجاوَزة الآن.
> **الفرع المدروس:** `agent/android-cloudflare` بعد `git fetch` ثم `merge --ff-only` — **HEAD `c25d84b` «fix(android): exclude voided payments and add D1 migrations»**. المسافة من النسخة الأولى: **17 التزاماً**، أهمها `8cb9c56` «unified booking calculation engine, computed-field stripping, permanent-rejection reconciliation».
> **حدود التحقق:** قُرئ الكود على `c25d84b` سطراً بسطر للملفات المذكورة. لم يُبنَ APK ولم تُشغَّل `gradlew test` في هذه المراجعة، فلا ادعاء بنجاح أي اختبار. مراجع Dart من `marina-hotel-perf-v2/mobile/lib` (نسخة أخرى من المشروع) وهي مرجع سلوكي فقط.
> **مسارات Kotlin** نسبية إلى `mobile/android/app/src/main/kotlin/com/marina/marina/`، ومسارات Dart نسبية إلى `mobile/lib/`.

---

## 1. الخلاصة بعد التحقق

السؤال: كيف نعيد بناء الليالي المحسوبة لكل ليلة بعد السحب؟

الجواب القصير: **لا شيء في `c25d84b` يفعل ذلك بعد السحب، والفجوة صارت أدق مما كانت في `193264d`.** الالتزام `8cb9c56` أضاف محرك حساب موحّداً (`EnhancedBookingCalculationService`) وتفكيكاً ليلياً، لكن عقده صريح: **دفتر الليالي المخزن هو المصدر**، فإن وُجدت ليالٍ مخزنة تُعاد كما هي بلا إعادة تسعير (`EnhancedBookingCalculationService.kt:99`). لذلك استدعاء المحرك بعد السحب لا يصلح شيئاً — يعيد ما هو موجود.

الحاصل الآن:

1. السحب يعيد بناء **`bookings` فقط** عبر `updateFinancialCache` (5 أعمدة مشتقة).
2. صفوف `booking_nights` لا تُكتب ولا تُصحَّح في أي مسار تالٍ للسحب.
3. `BookingFinancials` يقرأ دفتر الليالي أولاً (`BookingFinancials.kt:69`)، فالإجمالي يُحسب من صفوف لم تُصحَّح.
4. المسار الإنتاجي الوحيد الذي يكتب ليالٍ هو «التفاوض على سعر الغرفة» من شاشة الدفع، وتعليق الكود نفسه يقول: «إن كان دفتر الليالي فارغاً (الحالة الشائعة اليوم — **لا مسار إنتاجي يبنيه بعد**)» (`BookingPriceAdjustmentService.kt:113`).

إذن المطلوب ليس «استدعاء المحرك» بل **مدخل جديد لإعادة الحساب القسري مع كتابة الصفوف**، بلا `outbox` وبلا `last_modified`.

---

## 2. ما تغيّر على الفرع منذ المسودة الأولى

| # | التغيير | الأثر على هذا التقرير |
|---|---|---|
| 1 | `EnhancedBookingCalculationService.kt` جديد (359 سطراً) | صار «المحرك الموحّد»؛ بنية التقرير تغيّرت |
| 2 | `BookingNightsRepositoryImpl` فقد 168 سطراً | `buildNightlyBreakdown` انتقل من المستودع إلى المحرك، وحُذف من الواجهة (`BookingNightsRepository.kt:13`) |
| 3 | `refreshCompletedStay` صار يستدعي المحرك مباشرةً | `BookingDerivedRefreshService.kt:184` |
| 4 | `HotelTimeEngine.stripComputedFields` + ربطه بـ`PushWireContract:33` | 12 حقلاً محسوباً للحجز لا تُرفع إلى D1 — يقلّل خطر LWW للحجز، لا لليالي |
| 5 | `BookingPriceAdjustmentService.kt` جديد | أول مسار يبني ليالٍ فعلاً، لكنه إجراء مستخدم لا إعادة بناء بعد سحب |
| 6 | `BookingNight` و`BookingPriceAdjustment` حصلا على حقول ناقصة (`bookingUuid`, `adjustmentType`, `adjustmentMode`, `appliedBy`, `appliedAt`) | الإدراج الجديد يجب أن يعبّئها |
| 7 | `SyncReconciliation.kt` + `SyncIngestorRegistry` (+115) | يخص P0-15؛ لا يغيّر مسار الليالي |
| 8 | كل ما في المسودة الأولى عن «`buildNightlyBreakdown` موجود في `BookingNightsRepositoryImpl:209`» | **متجاوَز**؛ الملف حذف الدالة |

---

## 3. المسار الحالي بعد السحب — بالأرقام على `c25d84b`

### 3.1 نقطة الاتصال

`data/repository/SyncManager.kt:675`:

```kotlin
private suspend fun refreshDerivedAfterCycle(pulledEntities: Set<String>, ingested: Int) {
    if (ingested <= 0 || !BookingDerivedRefreshService.affectsDerived(pulledEntities)) return
    try { derivedRefresh.refreshAllActiveBookings() } ...
}
```

تُستدعى من موضعين: `:645` (بعد رفض تثبيت مؤشر مسموم) و`:653` (بعد دورة ناجحة).

### 3.2 ماذا يفعل `refreshAllActiveBookings` (`BookingDerivedRefreshService.kt:75`)

- يقرأ الحجوزات النشطة (`listDerivedRefreshCandidates`) والمجمّدة (`listFrozenCompletedCandidates` مع `checkout <= moment`).
- يفتح معاملة واحدة، ويستدعي `refreshInTransaction` لكل حجز (`:149`).
- في `refreshInTransaction`:
  - `roomRate = roomsDao.getByNumber(booking.roomNumber)?.price ?: 0.0`
  - للـمجمّد: `enhancedCalculation.refreshCompletedStay(booking, moment)` (`:184`) → إجمالي من الصفوف المخزنة، كتابة cache فقط.
  - لغير المجمّد: `BookingFinancials.calculate(..., nights = nights, ...)` ثم `updateFinancialCache`.
- لا كتابة واحدة في `booking_nights` في أي فرع.

### 3.3 المحرك الموحّد — عقده الحقيقي

`data/repository/EnhancedBookingCalculationService.kt`:

| الدالة | السطر | ماذا تفعل | تستدعيها الإنتاج؟ |
|---|---|---|---|
| `calculateForBooking` | `:63` | تفكيك + ملخص مالي + حقول اشتقاق | لا |
| `buildNightlyBreakdown` | `:93` | **إن وُجد دفتر مخزّن: ترجعه كما هو** (`:99-100`). وإلا تبني من سعر الغرفة والخصم والتعديلات | لا (داخلية) |
| `recalculateAfterSync` | `:226` | `calculateForBooking` ثم `updateFinancialCache` | **لا — لا مستدعي إنتاجي، فقط اختبار** |
| `refreshCompletedStay` | `:253` | إجمالي من الصفوف المخزنة + cache | نعم، من `BookingDerivedRefreshService:184` |

هذا هو مربط الفرس: البند `:99` يجعل المحرك **قارئاً للدفتر لا كاتباً له**. أي «إعادة بناء» تستدعيه ستُرجع نفس القيم المخزنة، بما فيها القيم الخاطئة.

### 3.4 المرجع الدارتي يفعل ثلاثة أشياء مختلفة

| المهمة | Dart | Android على `c25d84b` |
|---|---|---|
| حجز نشط: إعادة تسعير صفوف الليالي وكتابتها | `updateNightlyRecords(forceRebuild: true, enqueueOutbox: false)` — `booking_derived_fields_service.dart:96` → `enhanced_booking_calculation_service.dart:180` | **غائب** |
| حجز منتهٍ: تحديث كل صف ليلي في مكانه من قيمته المخزنة | `refreshCompletedStay` (`booking_derived_fields_service.dart:253`) | `refreshCompletedStay` (`:253`) يقرأ الصفوف ويجمعها فقط، ولا يحدّث صفاً واحداً |
| حجز بلا ليالٍ: إنشاء الدفتر بـUUID حتمي | `_replaceBookingNights` (`enhanced_booking_calculation_service.dart:676`) مع `IdGen.bookingNightUuid` | **غائب**: لا `IdGen` في الشجرة، والإنشاء الوحيد في `BookingPriceAdjustmentService` يستخدم `replaceNights` بلا UUID حتمي |

---

## 4. لماذا لا يكفي المحرك ولا `replaceNights`

**`buildNightlyBreakdown`** لا يعيد التسعير لصفوف موجودة، ويحتاج معاملاً جديداً (`forceRecompute`) ليتجاوز البند `:99`.

**`BookingNightsRepositoryImpl.replaceNights` (`:41`)** ما زال غير صالح لدورة السحب:

- يدرج في `outbox` لكل صف: الحذف `:74`، والإدراج/التحديث `:138`.
- يرفع `last_modified` و`version` (‏`:73` وما بعده) ⇒ الصف المحلي يبدو أحدث في LWW فيُلغي تعديل جهاز آخر.
- يرمي على الليلة المحذوفة ناعماً: `:86` «الليلة … محذوفة سابقاً ولا يمكن إحياؤها».
- `require` على تكرار مفتاح اليوم (`:44-45`) ⇒ استثناء يُسقط الدورة.

**`BookingPriceAdjustmentService.applySurchargeToNights`** (`:117`) هو النموذج المفيد: يقرأ الدفتر، يعدّل `adjustment` و`final_rate`، ويبني من الصفر عند الغياب باستخدام `HotelTimeEngine.atHotelTime` و`hotelDayKey(checkin)`. مفيد كمرجع للتسعير، لكنه يستخدم `replaceNights` لأنه **إجراء مستخدم** يجب أن يُرفع.

---

## 5. معنى «إعادة البناء لكل ليلة» — تعريف دقيق

لكل حجز متأثر، ولكل يوم فندقي من الدخول إلى الخروج:

| العمود | من أين | قاعدة |
|---|---|---|
| `hotel_day_key` | `HotelTimeEngine.hotelDayKey` | المفتاح الطبيعي مع `booking_local_id` |
| `night_start` / `night_end` | `atHotelTime(...14:01)` و`+24h` | نمط `BookingPriceAdjustmentService.kt:135-143` |
| `base_rate` | سعر الغرفة الحالي **أو** القيمة المخزنة للحجز المجمّد | لا إعادة تسعير بعد الخروج الفعلي |
| `adjustment` | تعديلات تلك الليلة + الخصم التراكمي | من منطق `nightAmount`/`coversHotelDayKey` |
| `final_rate` | `(base_rate + adjustment)` مقصوصة `[0, base_rate*100]` | `nightly_rate` يطابقها |
| `applied_adjustment_uuid` / `_json` | تعديل واحد / قائمة | `null` عند التعدد |
| `sequence` | ترتيب اليوم | يبدأ من 1 |
| `booking_uuid_cache` | `booking.local_uuid` | مطلوب لعقد الرفع |

لا يُلمس لصف موجود: `local_uuid`, `created_at`, `server_id`, `origin`, `device_id`, `sync_timestamp`.

---

## 6. القرارات الملزمة

**D1 — بوابة أضيق من بوابة الإجماليات.** إعادة الليالي عند تقاطع الكيانات المسحوبة مع `{bookings, booking_nights, price_adjustments, booking_price_adjustments}`. `payments` و`payment_voids` لا تغيّر سعر ليلة.

**D2 — الترتيب: ليالٍ ثم إجماليات.** عكس الترتيب يعني جمع صفوف لم تُصحَّح.

**D3 — بلا `outbox` وبلا `last_modified`.** تُحدَّث `updated_at`/`updated_at_iso` فقط، كما في Dart: `lastModified: enqueueOutbox ? stamp : absent`. لاحظ أن التزام `8cb9c56` حذف 12 حقلاً محسوباً من حمولة `bookings` (`HotelTimeEngine.kt:399-411`, `PushWireContract.kt:33`)، لكنه **لم يفعل ذلك لصفوف الليالي** — لذلك D3 شرط، لا تحسين.

**D4 — المفتاح الطبيعي والهوية الثابتة.** مطابقة بـ`(booking_local_id, hotel_day_key)`، لا بالـ`id`؛ الصف الموجود يُحدَّث في مكانه وتبقى `local_uuid` كما هي.

**D5 — الليلة الجديدة تحتاج UUIDv5 حتمياً.** Dart: `IdGen.bookingNightUuid` = UUIDv5 على `Namespace.url` بالاسم `marina:booking_night:<bookingUuid بلا شرطات lowercase>:<hotelDayKey>` (`utils/id.dart:13`). لا مقابل في Android. بدونه يولّد جهازان هويتين مختلفتين لليلة نفسها فتصل نسختان عبر السحب، ويحذف LWW إحداهما عشوائياً.

**D6 — الليلة الزائدة تُحذف ناعماً بلا رفع.** تركها نشطة يجعل `BookingFinancials` يجمعها ⇒ إجمالي أعلى من الحقيقة. الحذف الناعم بلا push هو سلوك Dart عند `enqueueOutbox = false`. الثمن: قبر محلي غير مرئي للخادم قد «يُحيا» في سحب لاحق؛ مقبول لأن الدورة تعيد البناء، ويُسجَّل بعدّاد في سجل المزامنة.

**D7 — الحجز المجمّد لا يُعاد تسعيره.** مرجع Dart `_storedBaseRate`: `base_rate` إن كانت > 0، وإلا `final_rate - adjustment` مقصوصة عند 0. حجز منتهٍ بلا ليالٍ لا يُبنى له دفتر (Dart يرجع `null`)، ويبقى `refreshCompletedStay` الحالي هو المتصرف.

**D8 — لا تُصفَّر تعديلات لم يصل مصدرها.** مرجع Dart `hasCurrentAdjustmentSource` (`enhanced_booking_calculation_service.dart:271`): بلا تعديل ساري ولا خصم، أبقِ المخزَّن وامتنع عن الكتابة على `adjustment` و`applied_adjustments_json`. الحجر وتأجيل العلاقات يعنيان أن الصف قد يصل متأخراً.

**D9 — معاملة واحدة وحاجز عدم تزامن.** كـ`AtomicBoolean` في `BookingDerivedRefreshService.kt:63`.

**D10 — لا كتابة إن لم يتغيّر شيء.** مقارنة على القيم المكتوبة كلها (بما فيها `sequence` و`booking_uuid_cache`)، وإلا كل سحب يكتب كل ليلة.

**D11 — إعادة الحساب القسري تُضاف إلى المحرك، لا تُكرَّر خارجه.** تعديل `buildNightlyBreakdown(booking, forceRecompute: Boolean = false)` بحيث يتجاوز البند `:99` عند `true`، وإلا سيعيش منطق تسعير ثانٍ في المشروع ويتعارض مع الأول عند أول تعديل على أي منهما.

---

## 7. التصميم المقترح

### 7.1 تعديل المحرك

```kotlin
// EnhancedBookingCalculationService.kt:93
suspend fun buildNightlyBreakdown(
    booking: Booking,
    nowMillis: Long = System.currentTimeMillis(),
    forceRecompute: Boolean = false
): List<NightlyBreakdown> {
    val stored = nightsDao.getByBooking(booking.id).map { it.toDomain() }.sortedBy { it.sequence }
    if (stored.isNotEmpty() && !forceRecompute) return stored.map { it.toBreakdown() }
    ...
}
```

ومعه مدخل كتابة صريح `reconcileNightRows(booking, breakdown)` داخل نفس الملف، لأن كل الاعتماديات (nightsDao, adjustmentsDao, roomsDao) محقونة هناك أصلاً.

### 7.2 خدمة الإعادة

`data/repository/BookingNightsRebuildService.kt` — `@Singleton`:

```kotlin
suspend fun rebuildAfterPull(affectedBookingIds: Set<Long>? = null): Int
```

- `null` ⇒ كل الحجوزات النشطة/المجمّدة (مطابق لمدى `refreshAllActiveBookings`).
- لكل حجز: `frozen = parseDate(actualCheckout) <= moment`.
- نشط: `breakdown = engine.buildNightlyBreakdown(booking, moment, forceRecompute = true)` ثم `reconcileNightRows`.
- مجمّد: لكل صف مخزّن `baseRate = storedBaseRate(...)` وتعديلاته بـD8، تحديث في مكانه؛ **بلا إدراج ولا حذف**.
- تحقق قبل الكتابة: مفاتيح فريدة غير فارغة؛ التكرار ⇒ تسجيل وتخطٍّ (لا `require`).

### 7.3 إضافات DAO

`data/local/dao/BookingNightsDao.kt` — الملف لم يتغيّر في الـ17 التزاماً، والإضافات ما زالت مطلوبة:

```kotlin
@Query("""
    UPDATE booking_nights
    SET base_rate = :baseRate, adjustment = :adjustment, final_rate = :finalRate,
        nightly_rate = :finalRate, applied_adjustment_uuid = :appliedUuid,
        applied_adjustments_json = :appliedJson, sequence = :sequence,
        booking_uuid_cache = :bookingUuid, updated_at = :updatedAt,
        updated_at_iso = :updatedAtIso, updated_at_epoch = :updatedAt
    WHERE id = :id
""")
suspend fun updateComputedRates(...): Int
```

مع `revive(id, updatedAt, iso)` (تصفير `deleted_at`) و`softDeleteDerived(id, deletedAt, iso)`، ولا واحدة منها تذكر `last_modified` أو `version` أو `outbox`.

### 7.4 مولّد الهوية

`data/sync/IdGen.kt`:

```kotlin
fun bookingNightUuid(bookingLocalUuid: String, hotelDayKey: String): String =
    Uuid5.fromNamespaceUrl(
        "marina:booking_night:" +
            bookingLocalUuid.trim().lowercase().replace("-", "") + ":" + hotelDayKey.trim()
    )
```

اختبار مطابقة واحد مقابل قيمة Dart معروفة يكفي لكشف أي خلاف في التطبيع.

### 7.5 ربط الدورة

`SyncManager.kt:675`:

```kotlin
val nightsAffected = pulledEntities.any { it in NIGHTS_REBUILD_ENTITIES }
val totalsAffected = BookingDerivedRefreshService.affectsDerived(pulledEntities)
if (!nightsAffected && !totalsAffected) return
if (nightsAffected) nightsRebuild.rebuildAfterPull()   // أولاً
if (totalsAffected) derivedRefresh.refreshAllActiveBookings()
```

`NIGHTS_REBUILD_ENTITIES = setOf("bookings", "booking_nights", "price_adjustments", "booking_price_adjustments")`.

بديل أرخص: إرجاع `SyncIngestorRegistry.ingestPage` معرّفات الحجوزات المتأثرة، فيقتصر العمل على ما تغيّر بدل مسح كل الحجوزات.

---

## 8. المخاطر

| الخطر | السبب | الوقاية |
|---|---|---|
| حلقة سحب/رفع | إدراج في `outbox` | D3 |
| تعديل جهاز آخر يُلغى | رفع `last_modified`/`version` | D3 + DAO لا يذكرهما |
| نسختان لليلة واحدة | UUID عشوائي | D5 |
| خصم مؤقت يضيع | تصفير قبل وصول المصدر | D8 |
| إجمالي أعلى من الحقيقة | صف زائد نشط | D6 |
| تسعير تاريخي خاطئ | إعادة تسعير حجز منتهٍ بسعر اليوم | D7 |
| منطق تسعير مزدوج ينحرف | نسخ حساب الليلة خارج المحرك | D11 |
| سقوط الدورة باستثناء واحد | `require` داخل الحلقة | try/catch لكل حجز |
| بطء على جهاز 1GB | كتابة كل ليلة كل دورة | D10 + معاملة واحدة + فلترة المتأثر |

**نقطة تحتاج قراراً (لم تُحسم):** إدراج ليلة ناقصة بلا رفع (يصحّح الأرقام محلياً فقط، ولا تصل بقية الأجهزة) أم مع `outbox` للصفوف الجديدة فقط (تصل، لكن تُدخل كتابة مشتقة في مسار السحب). الأميَل إلى الثاني إن كان الهدف تطابق الأجهزة فعلاً.

---

## 9. الاختبارات المطلوبة

| # | الحالة | المتوقع |
|---|---|---|
| 1 | سحب ليلة `final_rate = 0` لحجز نشط | الصف يُصحَّح في مكانه بنفس `local_uuid` |
| 2 | نفس الدورة مرتين | المرة الثانية 0 كتابة |
| 3 | ليلة زائدة محلياً | حذف ناعم؛ لا صف `outbox`؛ الإجمالي ينقص |
| 4 | يوم ناقص | إدراج بـUUID حتمي مطابق لـDart، `booking_uuid_cache` مضبوط |
| 5 | حجز منتهٍ | لا تسعير بسعر الغرفة؛ `base_rate` من المخزَّن أو `final_rate - adjustment` |
| 6 | بلا مصدر تعديل محلي | `adjustment` المخزَّن لا يُصفَّر |
| 7 | صفان لنفس `hotel_day_key` | لا استثناء؛ تسجيل وتخطٍّ |
| 8 | ليلة محذوفة عادت في breakdown | تُحيا بنفس `local_uuid` |
| 9 | بعد السحب | `COUNT(outbox WHERE entity='booking_nights')` = 0 |
| 10 | بعد السحب | `last_modified` لكل ليلة لم يتغيّر |
| 11 | 14:00:59 مقابل 14:01:00 | العدد من `nightsWithCutoff` لا `calculateDays` |
| 12 | 398 ليلة | دورة واحدة بلا `SQLITE_BUSY` ولا كتابة زائدة |
| 13 | `buildNightlyBreakdown(forceRecompute = false)` | يرجع الصفوف المخزنة حرفياً (حماية من انحدار العقد الحالي) |

الملف المقترح: `app/src/test/java/com/marina/marina/data/repository/BookingNightsRebuildTest.kt` بنمط `EnhancedBookingCalculationServiceTest.kt` القائم.

---

## 10. خطوات التنفيذ

1. `forceRecompute` في المحرك + اختبار 13 (تثبيت السلوك القديم).
2. `IdGen.bookingNightUuid` + اختبار مطابقة مع Dart.
3. إضافات `BookingNightsDao` الثلاث.
4. `reconcileNightRows` داخل المحرك + `BookingNightsRebuildService`.
5. الربط في `SyncManager.refreshDerivedAfterCycle` بترتيب D2 + حقن Hilt.
6. اختبارات 1–12، ثم قياس دورة سحب فارغة (يجب 0 كتابة).
7. تحديث `docs/android-pull-parity-flutter.md` بجدول مطابقة الليالي.

**معايير القبول:** لا `outbox` من إعادة البناء؛ `last_modified` لا يتغيّر؛ هوية الليلة الموجودة لا تتغيّر؛ لا استثناء يقطع الدورة؛ دورتان متتاليتان = كتابة صفرية؛ مجموع `final_rate` بعد السحب يساوي `total_due_cached` لنفس الحجز.

---

## 11. أسئلة تحتاج قرارك

1. إدراج الليلة الناقصة: محلي فقط أم مع `outbox`؟ (القسم 8)
2. هل تُضاف الكتابة داخل المحرك (`reconcileNightRows`) أم في مستودع الليالي؟ أوصي بالمحرك: الاعتماديات محقونة هناك، ويبقى منطق التسعير في مكان واحد (D11).
3. هل يُعاد بناء الليالي في `refreshForBookingId` أيضاً (المسار المحلي)؟ اليوم لا يلمسها، وأي تعديل يدوي على السعر أو التواريخ يحتاجها.
