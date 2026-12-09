# تقرير الفحص الهندسي — تطبيق Flutter (mobile)

> **النطاق:** مجلد `mobile/` فقط (تطبيق Flutter/Dart).
> **مستثنى من الفحص:** الأمان، الأسرار، والمصادقة (بناءً على طلب المالك).
> **التاريخ:** 2026-06-29
> **المنهجية:** تحليل ثابت فعلي للكود (أحجام ملفات، أنماط، استدعاءات) — كل رقم في هذا التقرير مستخرج من الكود مباشرة.

---

## 1. ملخص تنفيذي

تطبيق إدارة فندق ضخم: **432 ملف Dart، ‏221,245 سطر**. الكود وظيفي لكنه يعاني من فوائض بنيوية خطيرة، أبرزها **تضخّم وتعدّد أنظمة المزامنة** التي تستهلك ~25% من قاعدة الكود وتتنافس على نفس البيانات.

| المؤشر | القيمة |
|--------|--------|
| إجمالي ملفات Dart | 432 |
| إجمالي الأسطر | 221,245 |
| ملفات `lib/services/` | 215 (≈ نصف التطبيق) |
| كود المزامنة/النسخ | ~56,000 سطر (~25%) |
| أكبر ملف يدوي | `cloudflare_sync_manager.dart` (6,442 سطر) |
| إدارة الحالة | Riverpod (100 ملف) + setState متبقٍ (64 ملف) |
| نصوص عربية مكتوبة مباشرة | 1,153 |
| استدعاءات `DateTime.now()` المباشرة | 581 |
| إسكات `// ignore:` | 296 (منها 131 لـ BuildContext) |
| `debugPrint` / `print` خام | 1,074 / 74 |
| Singletons ساكنة | 76 |
| ملفات اختبار | 43 (تغطية ~10%) |

---

## 2. توزيع الكود

```
lib/services/      215 ملف   ← نصف التطبيق في مجلد واحد
lib/screens/        72 ملف   (منظّم حسب الميزة — جيد)
lib/utils/          27 ملف
lib/providers/      23 ملف
lib/sync/           12 ملف   ← قاعدة كود مزامنة ثانية!
lib/components/     12 ملف
lib/widgets/         6 ملف   ← إعادة استخدام UI ضعيفة
lib/models/          5 ملف   ← نموذج مجال هزيل
lib/repositories/    1 ملف   ← نمط Repository شبه غائب
```

أكبر الملفات المكتوبة يدويًا:

| الملف | الأسطر |
|------|-------|
| `services/local_db.g.dart` (مولّد) | 53,986 |
| `services/cloudflare_sync_manager.dart` | 6,442 |
| `screens/payments/booking_payment_screen.dart` | 4,177 |
| `services/gemini_service.dart` | 3,085 |
| `screens/reports/income_expense_report_screen.dart` | 2,710 |
| `services/local_db.dart` | 2,588 |
| `services/sync_core/sync_pull_service.dart` | 2,584 |
| `services/google_drive_backup_service.dart` | 2,273 |
| `services/appwrite_delta_sync.dart` | 2,215 |

---

## 3. النتائج مرتبة بالأولوية

### 🔴 #1 — تعدّد وتضخّم أنظمة المزامنة (العيب البنيوي المركزي)

**الأدلة:**
- ~56,000 سطر من كود المزامنة/النسخ (~25% من التطبيق).
- ~70 ملف خدمة متعلق بالمزامنة.
- **منسّقات متنافسة** تؤدي أدوارًا متداخلة:
  - `central_sync_coordinator.dart`
  - `database_sync_coordinator.dart`
  - `google_drive_unified_sync_coordinator.dart`
  - `sync_orchestrator.dart`
  - `unified_sync_orchestrator.dart` (اسمه "موحّد" لكنه ليس الوحيد)
  - `smart_sync_manager.dart` / `secondary_sync_manager.dart` / `cloudflare_sync_manager.dart`
  - `delta_sync_engine.dart` / `google_drive_auto_sync_engine.dart`
- **قاعدتا كود مزامنة متوازيتان** تعيدان تعريف نفس المفاهيم:
  - `lib/services/sync_core/` → `circuit_breaker`, `retry_strategy`, `optimistic_lock_helper`, `conflict_resolver`
  - `lib/sync/` → `vector_clock`, `delta_sync_engine`, `conflict_resolver`, مجلدات `processors/strategies/orchestrator`
- **أربع طبقات مزامنة متزامنة:** Appwrite أساسي + Appwrite ثانوي + Google Drive + Outbox/queue → مصادر حقيقة متعددة متنافسة.

**الأثر:** هذا المصدر المباشر لأخطاء P0 الموثّقة في سجل الـ commits (timeout rollback، sync_state poison، blacklist JSON). صيانة شبه مستحيلة.

**التوصية:** إعادة هيكلة جذرية — منسّق مزامنة **واحد** كنقطة دخول وحيدة، استراتيجية واحدة موثّقة (Outbox + Vector Clock)، وحذف/دمج المتنافسين. تقليص ممكن إلى الثلث.

---

### 🔴 #2 — ملفات "إله" وخلط المسؤوليات

**الأدلة:**
- `cloudflare_sync_manager.dart` = 6,442 سطر.
- `booking_payment_screen.dart` = **4,177 سطر لشاشة واحدة** → منطق حسابات الأسعار/الخصومات/المدفوعات داخل الـ Widget، رغم وجود خدمات مخصصة (`booking_price_adjustment_service`, `enhanced_booking_calculation_service`) → منطق مكرّر ومبعثر.
- `income_expense_report_screen.dart` = 2,710 سطر (منطق التقارير داخل الشاشة).

**التوصية:** كل ملف >800 سطر يُقسّم. انقل منطق الأعمال من الشاشات إلى Notifiers/خدمات؛ تبقى الشاشة للعرض فقط.

---

### 🔴 #3 — خطر BuildContext عبر فجوة async (131 إسكاتًا)

**الأدلة:** 131 تعليق `// ignore: use_build_context_synchronously` في شاشات مثل `dashboard_screen`, `booking_edit`, `payments_main_screen`, `settings_employees`, `settings_maintenance`, `debts_list`, `employees_list`...

**الأثر:** استخدام `context` بعد `await` دون فحص `mounted` = أعطال runtime حقيقية عند إغلاق المستخدم للشاشة أثناء عملية async. تم إسكات التحذير بدل إصلاحه.

**التوصية:** استبدال كل إسكات بـ `if (!context.mounted) return;` بعد الـ await.

---

### 🔴 #4 — لا يوجد تعريب فعلي (1,153 نص مكتوب مباشرة)

**الأدلة:** 1,153 سلسلة عربية داخل `Text('...')` مباشرة، رغم وجود `intl` في 35 ملفًا (غير مستغل عبر ARB/AppLocalizations).

**الأثر:** أي تعديل نصّي = تعديل كود + إعادة بناء؛ استحالة لغة ثانية؛ صعوبة المراجعة اللغوية.

**التوصية:** استخراج النصوص إلى `.arb` + `flutter gen-l10n`.

---

### 🟠 #5 — نموذج مجال هزيل مقابل خدمات متضخمة

**الأدلة:** `lib/models/` = 5 ملفات، `lib/repositories/` = ملف واحد، مقابل 215 ملف خدمة. (رغم وجود `repository_providers.dart`).

**الأثر:** المنطق محشور في "خدمات" بلا نماذج غنية → تكرار حسابات، صعوبة اختبار وإعادة استخدام.

**التوصية:** طبقة Repository فعلية لكل كيان (Booking/Payment/Room/Expense) + نماذج مجال غنية.

---

### 🟠 #6 — طبقتا قاعدة بيانات معًا (Drift + sqflite)

**الأدلة:** `local_db.dart` يستورد `package:drift/drift.dart` **و** `package:sqflite/sqflite.dart` معًا.

**الأثر:** استخدام SQL خام بالتوازي مع Drift يكسر type-safety ويفتح باب أخطاء schema.

**التوصية:** توحيد على Drift، واستبدال sqflite الخام بـ DAOs مولّدة.

---

### 🟠 #7 — التوقيت غير مركزي (581 استدعاء مباشر لـ DateTime.now())

**الأدلة:** 581 استدعاء مباشر لـ `DateTime.now()` رغم وجود `hotel_time_engine.dart`.

**الأثر:** الفندق بتوقيت `Asia/Aden (+3)` وله "يوم فندقي" منطقي → أخطاء توقيت/إغلاق يومي متناثرة + استحالة اختبار المنطق الزمني (لا يمكن تثبيت "الآن").

**التوصية:** منع `DateTime.now()` المباشر (lint rule) وتوجيه كل الزمن عبر ساعة قابلة للحقن / `hotel_time_engine`.

---

### 🟠 #8 — حالة عامّة مخفية (76 Singleton)

**الأدلة:** 76 نمط `static instance` (service locator يدوي) بالتوازي مع Riverpod.

**الأثر:** حالة عامّة مخفية صعبة الاختبار ومصدر تسابق (خصوصًا singletons المزامنة المتعددة على نفس قاعدة البيانات).

**التوصية:** تحويل الـ singletons إلى مزوّدات Riverpod لتوحيد دورة الحياة.

---

### 🟠 #9 — تنقّل فوضوي بلا جدول مسارات

**الأدلة:** 88 `Navigator.push` مبعثر، مسار مُسمّى واحد فقط، صفر `go_router`/`auto_route`.

**الأثر:** لا تحكّم مركزي، لا روابط عميقة، تكرار منطق، صعوبة اختبار التدفقات.

**التوصية:** اعتماد `go_router` بجدول مسارات مركزي.

---

### 🟡 #10 — إدارة حالة مختلطة (Riverpod + setState)

**الأدلة:** Riverpod في 100 ملف (`ProviderScope` في `main.dart`)، لكن `setState` في 64 ملف.

**التوصية:** هجرة `setState` التي تحمل منطق أعمال إلى Notifiers؛ إبقاء `setState` لحالة UI البحتة فقط.

---

### 🟡 #11 — تسجيل بدائي + إسكات linter مكثّف

**الأدلة:** 1,074 `debugPrint` + 74 `print()` خام + 296 `// ignore:`.

**الأثر:** تشخيص ضعيف، الـ `print` الخام يصل لـ release، إسكات تحذيرات حقيقية بدل إصلاحها.

**التوصية:** logger مركزي بمستويات (دمج `appwrite_logger`/`google_drive_logger`) يُطفأ في release؛ مراجعة الـ 296 إسكات.

---

### 🟡 #12 — تغطية اختبار ضعيفة في أخطر منطقة

**الأدلة:** 43 ملف اختبار مقابل 432 مصدر (~10%). نظام المزامنة (56k سطر، الأكثر هشاشة) لديه ~5 اختبارات فقط. كما أن `analysis_options.yaml` يستثني `test/**` من الفحص الصارم.

**التوصية:** تركيز جهد الاختبار على المزامنة والمدفوعات أولًا؛ إزالة استثناء `test/**`.

---

### 🟡 #13 — أداء عرض القوائم

**الأدلة:** 36 `ListView(` غير كسول مقابل 40 `ListView.builder`؛ 424 نمط `.map().toList()`.

**الأثر:** بناء قوائم كبيرة دفعة واحدة → استهلاك ذاكرة وتلعثم على قوائم الحجوزات/التقارير.

**التوصية:** تحويل القوائم الطويلة إلى `ListView.builder`/Slivers.

---

### 🟡 #14 — إعادة استخدام UI ضعيفة

**الأدلة:** 18 widget مشترك (`components/`+`widgets/`) مقابل 72 شاشة.

**الأثر:** تكرار عناصر الواجهة داخل الشاشات (يفسّر جزئيًا شاشات الـ 4000 سطر).

**التوصية:** استخراج مكوّنات مشتركة (بطاقة حجز، صف دفع، حقل مبلغ).

---

### 🟡 #15 — تضخّم وتداخل الاعتماديات

**الأدلة:** 50 اعتمادية وقت تشغيل، منها 7 حزم Firebase (core/analytics/crashlytics/messaging/database/remote_config/firebase_ai) + `dio` و`http` معًا (طبقتا HTTP: dio في ملفين، http في 9). ثلاثة backends متوازية: Firebase Database + Appwrite + Google Drive.

**التوصية:** توحيد طبقة HTTP على واحدة؛ مراجعة استخدام كل حزم Firebase فعليًا.

---

## 4. نقاط إيجابية (يُحافظ عليها)

- `analysis_options.yaml` صارم: `strict-casts`, `strict-inference`, `strict-raw-types`, `undefined_method: error` — قرار ممتاز (لكن تقوّضه الـ 296 إسكات).
- اختيارات تقنية سليمة: Riverpod + Drift + توليد الكود (14 ملف `.g.dart`).
- بنية الشاشات منظّمة حسب الميزة (`bookings/`, `payments/`, `reports/`...).
- لا توجد كتل `catch {}` فارغة (لا ابتلاع صامت كامل للأخطاء).

---

## 5. جدول الأولويات الموحّد

| # | المشكلة | الخطورة | الأثر |
|---|---------|---------|------|
| 1 | تعدّد أنظمة المزامنة (~56k سطر) | 🔴 حرجة | أخطاء P0، استحالة صيانة |
| 2 | ملفات الإله (6.4k / 4.1k سطر) | 🔴 حرجة | خلط منطق+UI |
| 3 | BuildContext عبر async (131) | 🔴 حرجة | أعطال runtime |
| 4 | لا تعريب (1,153 نص) | 🔴 عالية | صيانة النصوص |
| 5 | نموذج هزيل / لا Repository | 🟠 عالية | تكرار منطق |
| 6 | Drift + sqflite معًا | 🟠 عالية | أخطاء schema |
| 7 | DateTime.now() (581) | 🟠 عالية | أخطاء توقيت + اختبار |
| 8 | 76 Singleton | 🟠 متوسطة | حالة مخفية / تسابق |
| 9 | تنقّل بلا مسارات | 🟠 متوسطة | تنظيم |
| 10 | setState مختلط (64) | 🟡 متوسطة | تسرّب حالة |
| 11 | logging بدائي / 296 ignore | 🟡 متوسطة | تشخيص |
| 12 | تغطية اختبار ~10% | 🟡 متوسطة | انحدار |
| 13–15 | أداء القوائم / reuse / deps | 🟡 منخفضة | أداء / حجم |

---

## 6. خارطة طريق مقترحة

1. **توحيد المزامنة** (أعلى أثر) — خريطة استدعاءات أولًا، ثم منسّق واحد + استراتيجية واحدة + حذف المتنافسين.
2. **إصلاح خطر BuildContext** (131) — مكسب استقرار منخفض المخاطر.
3. **تفكيك ملفات الإله** — بدءًا بـ `appwrite_sync_manager` و`booking_payment_screen`.
4. **توحيد قاعدة البيانات** على Drift وإزالة sqflite الخام.
5. **مركزة التوقيت** عبر ساعة قابلة للحقن.
6. **إدخال Repository** ونماذج مجال غنية.
7. **استخراج التعريب** إلى ARB.
8. **رفع تغطية الاختبار** للمزامنة والمدفوعات.

---

*أُعدّ هذا التقرير عبر تحليل ثابت فعلي للكود؛ جميع الأرقام قابلة لإعادة التحقق عبر أوامر `grep`/`wc` على مجلد `lib/`.*
