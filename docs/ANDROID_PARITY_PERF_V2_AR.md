# خطة مطابقة مشروع Android الأصلي لسلوك refactor/performance-fixes-v2
 
> المرجع: `refactor/performance-fixes-v2` → `mobile/` (Flutter + Drift + Appwrite).
> الهدف: `agent/android-cloudflare` → `mobile/android/` (Kotlin + Compose + Room) مع إبقاء مزامنة Cloudflare Worker/D1.
> تاريخ الجرد: مقارنة ملفات الشاشات 69 (Flutter) مقابل 37 (Kotlin) + 42 Room entity + 54 اختبار وحدة.

## الترتيب التنفيذي

يمنع تعديل طبقة المزامنة قبل إصلاح توقيت اليوم الفندقي، لأن مفاتيح الأيام تُختم على كل صف.

### P0 — أموال وسلامة بيانات

| # | الفجوة | مرجع Flutter | هدف Kotlin | الحالة |
|---|---|---|---|---|
| P0-1 | المنطقة الزمنية مثبتة على Asia/Aden بدل توقيت الجهاز | `utils/hotel_timezone.dart:9` | `domain/util/HotelTimeEngine.kt:48` | قيد التنفيذ |
| P0-2 | تاريخ بلا وقت يُنسب إلى 14:01 لا 00:00 | `utils/hotel_time_engine.dart:208` | `HotelTimeEngine.parseDate:269` | قيد التنفيذ |
| P0-3 | بناء `booking_nights` محلياً (لا مستدعي لـ `replaceNights`) | `enhanced_booking_calculation_service.dart:676-921` | `data/repository/BookingNightsRepositoryImpl.kt:41` | مفتوح |
| P0-4 | `booking_price_adjustments` بلا أثر محاسبي | `enhanced_booking_calculation_service.dart:474-554` | `domain/util/BookingFinancials.kt:67` | مفتوح |
| P0-5 | إلغاء تعديل السعر يمحو الليالي التاريخية | `booking_price_adjustment_service.dart:850-942` | `BookingNightsRepositoryImpl.kt:175` | مفتوح |
| P0-6 | الرصيد السالب (دائن) يُقص إلى صفر | `enhanced_booking_calculation_service.dart:586` | `BookingFinancials.kt:138` | مفتوح |
| P0-7 | الدفعات المرتبطة بـ `booking_uuid_cache` تُهمل | `payments_booking_link_backfill_service.dart:9` | `data/local/dao/PaymentsDao.kt:69` | مفتوح |
| P0-8 | `void` بلا فحص تكرار/كسور + لا تحديث رصيد | `payment_void_service.dart:85-253` | `PaymentsRepositoryImpl.kt:109` | مفتوح |
| P0-9 | الديون: لا دفعات جزئية ولا `linkedDebtUuid` | `debts_repository.dart:111` | `DebtsRepositoryImpl.kt:67` | مفتوح |
| P0-10 | `hotelDayKey` للمصروف من «الآن» لا من تاريخ المصروف | `expenses_repository.dart:411-448` | `ExpensesRepositoryImpl.kt:41` | مفتوح |
| P0-11 | «تسديد سلفة» يُصنَّف NORMAL فيتضخم رصيد السلف | `salary_expense_classifier.dart:54` | `domain/model/ExpenseKind.kt:17` | مفتوح |
| P0-12 | السحوبات المباشرة من `salary_withdrawals` لا تُخصم | `salary_entitlement_service.dart:812-929` | `SalaryEntitlementCalculator.kt:185` | مفتوح |
| P0-13 | لا دورات رواتب شهرية ولا ترحيل | `salary_entitlement_service.dart:503-587` | `SalaryRepositoryImpl.kt:100` | مفتوح |
| P0-14 | dead-letter بعد 5 محاولات = فقدان تعديلات محلية | `appwrite_sync_manager.dart:896` | `OutboxRepository.kt:47,107` | مفتوح |
| P0-15 | لا تسوية عند رفض الخادم (تباعد صامت دائم) | `appwrite_sync_manager.dart:2260` | `OutboxRepository.kt:149` | **مكتمل** — أضيف `fetchServerRecord` + منطق التسوية (LOCAL_ADOPT/SERVER_ADOPT/MANUAL) في `reconcileOnRejection`/`applyReconciliation` |
| P0-16 | الحذف لا يُنشر لستة كيانات | `_pushTombstone:4628` | `BookingsRepositoryImpl.kt:138` وغيره | مفتوح |
| P0-17 | سحب تلقائي/Realtime بلا بوابة outbox | `sync/outbox_pull_policy.dart:6` | `SyncManager.kt:213` | مفتوح |
| P0-18 | التوكن لا يُجدَّد في مسار الرفع | `appwrite_sync_manager.dart:3982` | `CloudflareSyncService.kt:104` | مفتوح |

### P1 — سلوك مستخدم وتقارير

- شاشة الضيوف/تعديل ضيف + حقل `entryDate` (غائب في نموذج الضيف).
- المستخدمون والصلاحيات (`settings_users.dart` + `permission_matrix_editor.dart`).
- واتساب: تقرير يومي، تنبيه تأخر الدفع، إقفال اليوم ببيانات حقيقية.
- شاشة تعارضات المزامنة + سجل `sync_conflicts` غير مكتوب أبداً في Kotlin.
- vector clock لا يُزاد قبل الرفع ⇒ كشف التعارض المتزامن معطّل.
- backoff/jitter للـ sync، ومؤشر سحب لكل كيان بدل مؤشر عام.
- تسجيل الجهاز لـ FCM (`MarinaMessagingService.onNewToken` فارغ).
- الموظفون: تاريخ التعيين، الحالات الخمس، «حذف رغم ذلك».
- تقارير: كشف النزيل، إقفال اليوم، تحرير المخزون كدلتا.
- أربعة كيانات تُسحب ولا تُرفع: `audit_logs`, `price_adjustments`, `app_users`, `devices`.

### P2 — تجميلي/تحسيني

- إعادة تعبئة `entryDate` القديم، إصلاح `hotelDayKey` للدقيقة 14:00، حركة رصيد افتتاحي للمخزون، تنبيه الحد الأدنى عند `min=0`.

## قاعدة العمل

كل حزمة تُغلق باختبارات وحدة Kotlin تحت `app/src/test` تثبت التكافؤ مع سلوك Flutter، ثم بناء `:app:testDebugUnitTest`.
