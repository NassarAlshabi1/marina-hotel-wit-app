# تقرير تدقيق التوافق — `agent/android-cloudflare` (Kotlin/Cloudflare) مقابل `refactor/performance-fixes-v2` (Dart/Appwrite)

> **الغرض:** تحديد الحقول والمنطق الناقصة أو المنحرفة في فرع Cloudflare (Kotlin أصلي) مقارنة بالفرع المرجعي للمنطق الوظيفي (Flutter/Dart)، تمهيدًا لإصلاحها **داخل فرع Cloudflare فقط**، دون تغيير آلية المزامنة (Cloudflare Worker + D1 تبقى كما هي) ودون المساس بفرع المرجع.
>
> **لا تعديلات كود نُفّذت في هذا التقرير — بحث واطّلاع فقط.**
>
> **تاريخ التدقيق:** 2026-12-08
> **نقطة المقارنة:** HEAD الحالي لكل فرع وقت التدقيق (`agent/android-cloudflare` @ `9bedd8c6`، `refactor/performance-fixes-v2` @ `b3bcface`)

---

## 0. ملاحظة جوهرية سبقت هذا التقرير

الفرعان ليسا بنفس التقنية:

| | `agent/android-cloudflare` | `refactor/performance-fixes-v2` |
|---|---|---|
| المنصّة | Kotlin أصلي (Jetpack Compose + Room) | Flutter/Dart (Drift) |
| آلية المزامنة | **Cloudflare Worker + D1** (موجودة، ناضجة، تُستبقى) | **لا يوجد `worker/` إطلاقًا** — التعليقات داخل الكود (`bookingComputedFields`) تشير إلى **Appwrite** |
| حالة المنطق الوظيفي | جزء كبير منقول **1:1** بعناية فعلية (تعليقات توثّق رقم السطر في Dart المصدر) | المصدر المرجعي |

**الخلاصة:** هذه ليست مهمة "نقل حقول من الصفر"، بل **تدقيق توافق دقيق** على عمل منقول مسبقًا بعناية، مع رصد نقاط انحراف محددة. التقرير أدناه مبني على فحص مباشر لملفات كل فرع عبر `git show`/`git grep`، نفّذه 5 عملاء بحث متوازيين كل واحد في مجال مستقل.

---

## 1. ترتيب الأولويات (الأهم أولًا)

| # | المشكلة | المجال | الخطورة | الملف (Kotlin) |
|---|---------|--------|---------|------------------|
| 1 | `financialFrozenAt`/`financialHash` تُصفَّر تلقائيًا عند أي تعديل محلي للحجز (فقدان بيانات حماية مالية) | حجوزات | **عالية — فقدان بيانات فعلي** | `EntityMappers.kt` (توليد `Booking.toEntity()`)، `domain/model/Booking.kt` |
| 2 | `calculateDays()`/`calculateTotalAmount()` خوارزمية مخترعة لا مثيل لها في Dart الحالي، مع توثيق كاذب "ported 1:1" | ليالي/أيام | **عالية — تضليل مطوّرين مستقبلًا** (الكود نفسه غير مستخدم حاليًا) | `HotelTimeEngine.kt:131-293` |
| 3 | `expenses.employee_link_cleared` مفهوم غير موجود إطلاقًا في فرع Dart الحالي (اختراع أثناء بناء فرع Cloudflare القديم) | مصروفات | **عالية — انحراف تصميمي** | `ExpenseEntity.kt:76-86` |
| 4 | `expenses.expense_kind` — فرع Dart **أزال هذا العمود عمدًا** (قرار منتج 2026-11-04) بينما Kotlin يحتفظ به كعمود دائم + CHECK constraint | مصروفات | **عالية — قرار منتج متعارض** | `ExpenseEntity.kt:32-34`, `worker/schema.sql:539` |
| 5 | لا يوجد تجديد تلقائي للحقول المشتقة عند عبور حدّ اليوم الفندقي (14:01) دون نشاط مزامنة/تعديل | تجديد الحقول المشتقة | **متوسطة** | غياب كامل — لا مقابل لـ `auto_backup_manager.dart:644-660` |
| 6 | `GuestDetailReportViewModel` يتجاهل `debtRemaining` عند حساب ملخص الحجز (يحتاج تأكيد مقابل Dart) | دفعات/ديون | **متوسطة — يحتاج تأكيد** | `GuestDetailReportViewModel.kt:76` |
| 7 | `isOverdue`/`needsCheckoutReview`/`hotelDayCheckin`/`hotelDayCheckout` لا تُعاد حسابها بعد Pull (موثّق كقرار متعمد، لا شاشة تقرؤها حاليًا) | حجوزات | **متوسطة — فخ مستقبلي** | `BookingDerivedRefreshService.kt:36-41` |
| 8 | `salary_withdrawals.recorder_name` حقل مفقود في Kotlin (موجود في Dart منذ migration 66) | رواتب | **متوسطة** | `SalaryWithdrawalEntity.kt` |
| 9 | منطق توزيع تعديلات السعر على الليالي (`booking_price_adjustment_service.dart`/`stay_balance_calculator.dart`) غير منقول إلى Kotlin — يوجد فقط DAO/Entity بلا منطق | تعديلات سعر | **متوسطة — ميزة غير مكتملة** | `BookingPriceAdjustmentsDao.kt`, `BookingPriceAdjustmentEntity.kt` |
| 10 | لا يوجد اختبار Kotlin مخصص لمنطق إلغاء الدفعة (`PaymentVoidSyncTest`) مقابل وجوده في Dart | دفعات | **منخفضة** | غياب — لا ملف اختبار مطابق |
| 11 | `deletedByDevice`/`deletedByName` غير موجودين في `PaymentEntity.kt` (موجودان في Dart) | دفعات | **منخفضة** | `PaymentEntity.kt` |
| 12 | `stayDurationIso`/`lastNightEpoch` موجودان في Room Entity لكن يُفقدان عبر `toDomain()`/`toEntity()` | حجوزات | **منخفضة (موثّق أنه لا قارئ لها حاليًا)** | `EntityMappers.kt:64-123` |

---

## 2. حساب الليالي والأيام (HotelTimeEngine)

### 2.1 النتيجة العامة: **الدالة الحقيقية المستخدمة في كل مسارات التسعير متطابقة تمامًا**

- `nightsWithCutoff` (Kotlin، `HotelTimeEngine.kt:197-220`) مطابقة سطرًا بسطر لـ `Time.nightsWithCutoff` (Dart، `mobile/lib/utils/time.dart`): نفس حد 14:01 بتوقيت `Asia/Aden`، نفس قاعدة "ليلة واحدة كحد أدنى"، نفس قاعدة "الوصول للحظة 14:01 بالضبط يضيف ليلة كاملة". لا يوجد أي استخدام لمنطقة زمنية الجهاز في أي من الطرفين — **لا انحراف**.
- `countNightsWithDiscount` (Kotlin) مطابق لـ `calculateDaysWithDiscount` (Dart) من حيث تطبيع تاريخ بداية الخصم على حد 14:01، و`effectiveStart = max(normalized, checkIn)`، وإرجاع صفر إن كان checkout ≤ effectiveStart. الفارق الوحيد: نسخة Kotlin تدعم `checkOut` اختياريًا (تتجاوز Dart التي تتطلبه غير اختياري) — توسيع غير كاسر، **لا مشكلة**.
- `resolvePaymentHotelDayKey`/`getHotelDayRange`/`hotelDayStart`/`hotelDayEnd` — تطابق كامل (فرق الحد الأعلى شامل/غير شامل بين الطرفين نظري بحت، لا يغيّر التصنيف الفعلي، ولا يوجد مستهلك حالي يكسره).
- جميع مسارات التسعير والدفع الحقيقية في Kotlin (`BookingFinancials.kt`, `BookingCheckoutViewModel.kt`, `BookingPaymentViewModel.kt`, `BookingPaymentScreen.kt`, `BookingEditViewModel.kt`, `BookingsViewModel.kt`, `BookingEditScreen.kt`, `RestoreFixService.kt`, `BookingDerivedRefreshService.kt`) تستخدم **فقط** `nightsWithCutoff`/`countNightsWithDiscount` — لا تستخدم `calculateDays`/`calculateTotalAmount` أبدًا.

### 2.2 المشكلة الفعلية: `calculateDays()` و`calculateTotalAmount()` كود منحرف وميت

- فرع Dart الحالي: `HotelTimeEngine.calculateDays` هو **سطر تفويض واحد** لـ `Time.nightsWithCutoff` فقط — لا توجد خوارزمية ثانية منفصلة في Dart الحالي (الدالة التوافقية `calculateNights` في ذيل الملف تستدعي بدورها `calculateDays`، أي نفس الدالة الواحدة).
- Kotlin (`HotelTimeEngine.kt:145`) يطبّق خوارزمية **مستقلة فعلًا** بفرق أيام تقويمي، وتعليق الكود نفسه يعترف صراحةً بوجود نتائج مختلفة عن `nightsWithCutoff` في حالات حدّية (إقامة يوم واحد بعد 14:01 → 2 عند `calculateDays` مقابل 1 عند `nightsWithCutoff`).
- **لا يوجد أي استدعاء إنتاجي** لهاتين الدالتين — فقط `HotelTimeEngineTest.kt`.
- **التوصية:** حذف `calculateDays()`/`calculateTotalAmount()` وتوثيقهما الكاذب "Ported 1:1" بالكامل، بدل إبقاء خوارزمية ثانية صامتة قابلة لأن يستخدمها مطوّر لاحقًا بالخطأ عبر البحث عن الاسم. هذا إصلاح **بلا خطر** لأنه حذف كود غير مستخدم، ويمنع خطأ تسعير مستقبليًا.

### 2.3 ثغرة ميزة غير مكتملة: توزيع تعديلات السعر على الليالي

- Dart: `mobile/lib/services/booking_price_adjustment_service.dart` و`stay_balance_calculator.dart` يحتويان منطق توزيع تعديل سعر "إجمالي" على عدد ليالٍ محسوب بفرق تقويمي خام (`rangeEnd.difference(rangeStart).inDays + 1`) — عمدًا **ليس** عبر `nightsWithCutoff`.
- Kotlin: يوجد فقط سقالة `BookingPriceAdjustmentsDao.kt`/`BookingPriceAdjustmentEntity.kt` بلا منطق توزيع فعلي — **الميزة غير منقولة بعد**، وليست خطأ توافق حاليًا بل غياب كامل.
- **تنبيه عند التنفيذ:** عند نقل هذا المنطق، يجب تقليد Dart بدقة واستخدام **فرق الأيام التقويمي الخام**، لا `nightsWithCutoff` — الخلط بينهما سينتج أرقامًا خاطئة لتوزيع الخصومات/الزيادات.

---

## 3. حقول الحجوزات (Bookings)

جدول `bookings` في Kotlin (`BookingEntity.kt`) مطابق حقليًا لجدول `Bookings` في Dart (`local_db.dart:136-175`) تقريبًا بالكامل: معرّفات الضيف، تواريخ الدخول/الخروج/الخروج الفعلي (نص ISO في كليهما لا epoch)، `discount`/`discountType`/`discountStartDate`، `expectedNights`/`calculatedNights`/`totalNightsCached`، حقول المزامنة المحمولة (`localUuid`/`serverId`/إلخ عبر `BaseSyncEntity` ↔ `SyncFields` mixin) — **متطابقة اسمًا ونوعًا**. قيم enum للحالة (نشط/مكتمل/...) منقولة 1:1 عبر `StatusUtils.kt`.

### 3.1 المشكلة الأهم: فقدان بيانات عبر الـ mapper (وليس عبر الحقل نفسه)

`BookingEntity.kt` يحتوي فعليًا على `stayDurationIso`، `lastNightEpoch`، `financialFrozenAt`، `financialHash` — **الأعمدة موجودة في قاعدة Room**. لكن `domain/model/Booking.kt` (النموذج النقي المستخدم في الشاشات) **لا يحتوي هذه الحقول**، و`EntityMappers.kt` (التحويل entity↔domain) يُسقطها بصمت:

- عند أي قراءة (`toDomain()`): تُفقد القيمة من الذاكرة (غير خطير بذاته).
- عند أي كتابة بعد تعديل محلي (`toEntity()`): تُعاد كتابتها كـ `null`/افتراضي، **فتُمحى القيمة المخزَّنة فعليًا في القاعدة** — حتى لو كانت قد وصلت صحيحة من آخر Pull.

`financialFrozenAt`/`financialHash` تحديدًا هما حقلا حماية/تجميد مالي (منطقة Room 72 المذكورة في `ARCHITECTURE.md`: "Financial integrity"). **هذا يعني أن أي تعديل محلي بسيط لحجز (مثل تغيير اسم الضيف) يُفقد بصمت بيانات التجميد المالي لذلك الحجز.** هذه ليست نقطة توثّق كقرار متعمد كما في حالة `isOverdue` أدناه — تبدو عطلاً غير مقصود في الـ mapper.

**التوصية:** إضافة `stayDurationIso`/`lastNightEpoch`/`financialFrozenAt`/`financialHash` إلى `domain/model/Booking.kt` وتصحيح `EntityMappers.kt` حتى لا تُفقد عند round-trip.

### 3.2 نطاق تجديد الحقول المشتقة بعد Pull — انحراف متعمد وموثّق، لكنه فخ مستقبلي

Dart تعيد حساب **12** حقلًا مشتقًا بعد كل Pull/تعديل (`BookingDerivedFieldsService`)، بينما Kotlin (`BookingDerivedRefreshService.kt:36-41`) يعيد حساب **5** فقط: `calculated_nights`/`total_due_cached`/`total_paid_cached`/`remaining_balance_cached`/`is_fully_paid`. التعليق في الكود يبرر ذلك بأن "لا شاشة Android تقرأ `isOverdue`/`needsCheckoutReview`/`hotelDayCheckin`/`hotelDayCheckout` حاليًا" — صحيح الآن، **لكنه فخ** لأي ميزة مستقبلية (مثل شارة "متأخر عن الخروج") تُبنى على هذه الأعمدة الراكدة في القاعدة دون أن تعلم أنها غير محدّثة.

### 3.3 `booking_nights` (دفتر الليالي لكل ليلة) — تطابق كامل

لا فروقات: `baseRate`/`adjustment`/`finalRate`/`nightlyRate`/`sequence`/`hotelDayKey`/إلخ مطابقة تمامًا بين `BookingNightEntity.kt` و`BookingNights` في Dart.

---

## 4. الدفعات والديون (Payments & Debts)

### 4.1 الديون — تطابق حقلي كامل

جدول `Debts` مطابق حرفيًا بين الطرفين: `debtUuid`، `bookingLocalId`/`bookingUuidCache`، `totalAmount`/`paidAmount`/`remainingAmount`، `isSettled` (0/1 في كليهما، وكلاهما يحمل TODO لتحويلها إلى Boolean حقيقي)، `pledge`/`pledgeType`، إلخ. لا يوجد عمود `payment_uuid` على الدين في أي الطرفين — الربط الوحيد هو `Payment.linkedDebtUuid` العكسي، **متماثل**.

### 4.2 الدفعات — فروقات صغيرة في النموذج النقي + فجوة تدقيق

- `isImmutable` موجود في `PaymentEntity.kt` لكنه غائب عن `domain/model/Payment.kt` النقي — إذا اعتمد أي منطق أعمال مستقبلي على قراءته من النموذج النقي، سيفشل بصمت.
- `discountAmount`/`discountStartDate`/`serverBookingId`/`bookingUuidCache` أيضًا غائبة عن النموذج النقي (موجودة في Entity فقط) — خطورة منخفضة حاليًا، تحتاج تتبّعًا إن استُخدمت لاحقًا في منطق خصم/استرجاع.
- `deletedByDevice`/`deletedByName` (تتبّع من قام بالحذف الناعم، مستقل عن سجل الإلغاء/void) موجودان في Dart (`local_db.dart:375-376`) **غائبان تمامًا** عن `PaymentEntity.kt` في Kotlin — فجوة تدقيق حقيقية لمسار الحذف الناعم (مميّزة عن مسار void الذي له حقوله الخاصة المطابقة بالفعل).

### 4.3 منطق الحسابات — تطابق قوي

- `resolvePaymentHotelDayKey`: تطابق كامل مع اختبار Kotlin مخصص (`HotelTimeEngineTest.kt:183-207`).
- تجميع الديون المتبقية لشاشة الدفع (`booking_payment_screen.dart:219-220` ↔ `BookingPaymentViewModel.kt:121-124`): نفس الفلتر (`isSettled==0 && remainingAmount>0`) ونفس التمرير إلى `BookingFinancials.calculate(... debtRemaining)`. لا تُقصّ القيم السالبة على الصفر في أي الطرفين — الدفع الزائد يظهر كـ `creditAmount` في كليهما. **متطابق**.
- استثناء الدفعات الملغاة (`isVoided`) والمعلّقة (`isPendingBalance`) من `paidAmount`: مطابق حرفيًا بين الطرفين (نفس الفلتر البولياني).
- منطق إلغاء الدفعة (`payment_void_service.dart` ↔ `PaymentsRepositoryImpl.kt:124-167`): المنطق مطابق مع استشهادات صريحة بأرقام أسطر Dart داخل تعليقات Kotlin — **لكن لا يوجد اختبار Kotlin مخصص مقابل** `payment_void_sync_test.dart` الموجود في Dart. يُنصح بإضافة اختبار Kotlin معادل للتحقق الآلي من هذا المسار الحساس ماليًا.

### 4.4 فجوة تحتاج تأكيدًا: تقرير تفاصيل النزيل يتجاهل الدين

`GuestDetailReportViewModel.kt:76` يستدعي `BookingFinancials.calculate(booking, roomRate, bookingPayments)` **بدون** تمرير قائمة الديون، فتبقى `hasDebt`/`debtAmount` دائمًا false/0 في هذا التقرير حتى لو كان على الحجز دين مفتوح فعليًا. **يحتاج فحصًا إضافيًا**: هل شاشة "تفاصيل النزيل" المقابلة في Dart تُدرج الدين في نفس الحساب أم تتجاهله هي أيضًا؟ إن كانت Dart تُدرجه، فهذا تراجع فعلي (under-reporting للدين) يستحق إصلاحًا بأولوية متوسطة-عالية.

---

## 5. المصروفات والرواتب — أهم نتائج التدقيق الطازج (يُلغي تقرير التوحيد القديم)

> ⚠️ يوجد تقرير سابق `docs/CLOUDFLARE_BRANCH2_3_PARITY_REPORT_AR.md` قارن فرعين مختلفين عن الفرعين الحاليين (كلاهما كان يستخدم Cloudflare وقتها). ذلك التقرير **لا يصف الوضع الحالي** لأن فرع المرجع تغيّر تمامًا إلى Appwrite. النتائج أدناه من مقارنة **طازجة** للفرعين الحاليين.

### 5.1 حقول UUID المحمولة — تطابق كامل وموثّق سلكيًا (wire-level)

جميع حقول الربط المحمولة التالية متطابقة اسمًا ونوعًا بين Kotlin Room entities، Dart Drift tables، **و**`worker/schema.sql` نفسه (الذي يخص فرع Cloudflare فقط، إذ لا يوجد مقابل في فرع Dart الذي لا يملك worker/):

`employee_uuid` (expenses/salary_cycles/salary_payments/salary_withdrawals/salary_carry_over_logs)، `withdrawal_uuid` (expenses)، `expense_uuid` (salary_withdrawals، مع فهرس فريد جزئي مطابق في الطرفين)، `cycle_uuid` (salary_payments)، `category_uuid`/`cash_flow_uuid` (expenses).

تم فحص `SyncWireFields.kt` (جدول استثناءات تسمية السلك الوحيد) ولا يحتوي أي استثناء لأي من هذه الحقول — أي أنها تُسلسل بأسمائها الحرفية بلا aliasing، ولا توجد فجوة "حقل موجود في Room لكن غير مرسل على السلك".

### 5.2 مشكلتان تصميميتان حقيقيتان (ليس نقص حقل، بل تعارض قرار منتج)

1. **`expenses.employee_link_cleared`**: موجود في `ExpenseEntity.kt:76-86` (Boolean، افتراضي 0) + عمود في `worker/schema.sql` + تحقّق في `worker/src/sync.ts`. **لا وجود له إطلاقًا بأي اسم** في فرع Dart الحالي (`git grep` فارغ تمامًا). هذا اختراع من مرحلة توحيد Cloudflare القديمة لم يعُد له مقابل في المرجع الحالي.

2. **`expenses.expense_kind`**: Kotlin يحتفظ به كعمود دائم + enum مُحقق (`normal/salary_advance/salary_installment/salary_withdrawal/salary_deduction/unclassified`) + CHECK constraint على D1. **فرع Dart كان يملك هذا العمود (migration 75) ثم أزاله عمدًا في migration 76** بقرار منتج مؤرَّخ 2026-11-04 موثّق داخل `local_db.dart`، والتصنيف الآن يُحسب لحظيًا من `expenseType` عبر `salary_expense_classifier.dart` دون تخزينه.

**هاتان ليستا "حقلًا ناقصًا يجب نقله" — بل قرار منتج متعارض يحتاج قرارًا من صاحب المنتج:** هل يُبقى فرع Cloudflare على التخزين الدائم (ويُعتبر Dart الذي تراجع عنه قديمًا بلا أثر)، أم يُطبَّق نفس التراجع على Cloudflare لمطابقة القرار الأحدث؟ **لا يُنصح بأي تعديل آلي هنا دون تأكيد صاحب المنتج.**

### 5.3 فجوة حقل حقيقية صغيرة

`salary_withdrawals.recorder_name` (أُضيف في Dart منذ migration 66، لإسناد اسم من سجّل العملية في التقارير) **غائب تمامًا** عن `SalaryWithdrawalEntity.kt` — هذه فجوة حقل فعلية بسيطة يمكن نقلها دون جدل.

---

## 6. تجديد الحقول المشتقة عند التعديل/الدفع/المزامنة

### 6.1 النقطة الأخطر في الطلب الأصلي — **مؤكَّدة أنها سليمة**

المخاوف من أن Pull من جهاز آخر لا يُعيد حساب الإجماليات محليًا **غير صحيحة**: `SyncManager.kt:674-681` يستدعي `refreshAllActiveBookings()` بعد كل دورة Pull لمست كيانات مؤثرة (`bookings`/`booking_nights`/`payments`/`price_adjustments`/`booking_price_adjustments`/`payment_voids`) وبشرط `ingested>0` — بالضبط كما تفعل Dart (`pulledDerivedEntities.isNotEmpty && totalPulled>0`). **لا فجوة هنا.**

### 6.2 لحظة الحساب الموحدة (`calculationMoment`)

Dart توثّق مفهوم "لحظة حساب واحدة مجمَّدة" تُمرَّر صراحة عبر دورة كاملة لتجنّب عبور حد 14:01 أثناء معالجة دفعية طويلة. Kotlin لا يملك اسمًا لهذا المفهوم، **لكن التطبيق الفعلي سليم**: `BookingDerivedRefreshService.kt` يلتقط `System.currentTimeMillis()` مرة واحدة فقط في بداية كل دالة دفعية (`refreshAllActiveBookings()` السطر ~80، `refreshForBookingId()` السطر ~132) ويمرّرها عبر كل المعاملة — **لا قراءات متكررة للساعة داخل الحلقة**. لا فجوة فعلية.

### 6.3 فجوتان حقيقيتان صغيرتان

1. **لا تجديد تلقائي عند عبور حد اليوم الفندقي (14:01) بلا أي نشاط آخر.** Dart لديها `auto_backup_manager.dart:644-660` تجدّد كل الحجوزات النشطة تلقائيًا مرة واحدة في اليوم عند أول نشاط بعد عبور الحد (`_lastRenewedHotelDay != currentHotelDay`)، **بشكل مستقل عن المزامنة أو أي تعديل**. لا مقابل في Kotlin — جهاز خامل بلا مزامنة طوال الليل تبقى حقوله المشتقة على قيمة اليوم السابق حتى أول تعديل/دفعة/مزامنة ناجحة. خطورة **متوسطة** (تتضرر فقط الأجهزة التي تعمل بلا مزامنة دورية لفترة تمتد عبر 14:01).
2. لا مقابل في Kotlin لتجديد شاشة التذكير بالحجوزات النشطة عند فتحها (`active_bookings_reminder_screen.dart:55`) — خطورة **منخفضة**.

### 6.4 نطاق الحقول المعاد حسابها — نفس ملاحظة القسم 3.2 أعلاه (قرار متعمد موثّق، فخ مستقبلي محتمل).

---

## 7. ما لا يحتاج أي تعديل (تأكيد صريح)

- خوارزمية `nightsWithCutoff` وكل مشتقاتها (الخصم، نطاق اليوم الفندقي، المنطقة الزمنية Asia/Aden): **مطابقة 100%**.
- حقول `booking_nights`، `debts`، كل حقول UUID المحمولة للرواتب/المصروفات، enum حالة الحجز: **مطابقة 100%**.
- مسار Pull يعيد حساب الإجماليات المالية الأساسية (الليالي، المستحق، المدفوع، المتبقي، مكتمل الدفع) بشكل صحيح ومضمون بعد كل مزامنة.
- `resolvePaymentHotelDayKey` وكل حسابات ربط الدفعة باليوم الفندقي.

---

## 8. خطوات مقترحة تالية (بدون تنفيذ بعد)

1. **إصلاحات بلا خطر (حذف كود ميت):** حذف `calculateDays()`/`calculateTotalAmount()` من `HotelTimeEngine.kt` بعد تأكيد عدم استخدامها في أي اختبار واجهة مخفي، وتصحيح توثيقها.
2. **إصلاح فقدان البيانات (أولوية عالية):** إضافة `stayDurationIso`/`lastNightEpoch`/`financialFrozenAt`/`financialHash` إلى `domain/model/Booking.kt` وتصحيح `EntityMappers.kt` لمنع فقدانها عند أي تعديل محلي.
3. **قرار منتج مطلوب أولًا (لا تنفيذ بلا تأكيد):** مصير `expense_kind`/`employee_link_cleared` — الإبقاء على نسخة Cloudflare أم تطبيق تراجع Dart؟
4. **نقل حقل بسيط:** `salary_withdrawals.recorder_name`.
5. **تأكيد مطلوب:** هل شاشة تفاصيل النزيل في Dart تُدرج الدين في حساباتها؟ إن كان الجواب نعم، إصلاح `GuestDetailReportViewModel.kt:76` لتمرير قائمة الديون.
6. **تحسين متوسط الأولوية:** إضافة تجديد تلقائي عند عبور حد 14:01 مستقل عن المزامنة (مطابقة `auto_backup_manager.dart`).
7. **تغطية اختبار:** إضافة اختبار Kotlin معادل لـ `payment_void_sync_test.dart`.
8. **ميزة مؤجلة (ليست خطأ توافق):** نقل منطق توزيع تعديلات السعر على الليالي (`booking_price_adjustment_service.dart`/`stay_balance_calculator.dart`) عند الحاجة لتفعيل هذه الميزة في Android — مع التذكير بأن التوزيع يستخدم فرق أيام تقويمي خام لا `nightsWithCutoff`.

---

## ملاحق — فهرس الملفات المرجعية

**Kotlin (`agent/android-cloudflare`):**
`mobile/android/app/src/main/kotlin/com/marina/marina/domain/util/HotelTimeEngine.kt`, `BookingFinancials.kt`, `domain/model/Booking.kt`, `Payment.kt`, `data/local/entity/{BookingEntity,BookingNightEntity,PaymentEntity,DebtEntity,ExpenseEntity,SalaryWithdrawalEntity,SalaryCycleEntity,SalaryPaymentEntity,SalaryCarryOverLogEntity,BaseSyncEntity}.kt`, `data/repository/{BookingsRepositoryImpl,PaymentsRepositoryImpl,ExpensesRepositoryImpl,BookingDerivedRefreshService,SyncIngestorRegistry}.kt`, `data/sync/SyncWireFields.kt`, `data/remote/PushWireContract.kt`, `presentation/bookings/{BookingEditViewModel,BookingsViewModel,BookingEditScreen}.kt`, `presentation/payments/{BookingPaymentViewModel,BookingPaymentScreen,BookingCheckoutViewModel}.kt`, `presentation/reports/GuestDetailReportViewModel.kt`, `SyncManager.kt`, `worker/schema.sql`, `worker/src/sync.ts`.

**Dart (`refactor/performance-fixes-v2`):**
`mobile/lib/utils/{time,hotel_timezone,hotel_time_engine}.dart`, `mobile/lib/services/local_db.dart`, `mobile/lib/services/{payment_void_service,enhanced_booking_calculation_service,salary_expense_classifier,auto_backup_manager,booking_price_adjustment_service,stay_balance_calculator}.dart`, `mobile/lib/screens/payments/booking_payment_screen.dart`, `mobile/lib/screens/settings/active_bookings_reminder_screen.dart`.

**تقرير سابق ذو صلة (منسوخ، لا يعكس الوضع الحالي):** `docs/CLOUDFLARE_BRANCH2_3_PARITY_REPORT_AR.md` (في `agent/android-cloudflare`).
