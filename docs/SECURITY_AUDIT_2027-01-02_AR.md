# تقرير تدقيق شامل — Marina Hotel (Cloudflare Worker + Android)
**التاريخ:** 2027-01-02 · **الفرع:** `agent/android-cloudflare` · **المنهجية:** قراءة كاملة لـ 4 مناطق (مصادقة/حافة الـ Worker، محرك المزامنة والبيانات، طبقة بيانات/مزامنة Android، واجهة/بناء/CI) عبر 4 مدقّقين متوازيين + تحقق يدوي من النتائج الحرجة + تشغيل الاختبارات.

---

## أ. ما أُصلح في هذا الفرع (إصلاحات جذرية، مع اختبارات)

### حرج — أسرار مكشوفة في مستودع عام
| الثغرة | الإصلاح الجذري |
|---|---|
| مفتاح توقيع Android + كلمات المرور متتبَعة في git (3 ملفات) وCI يقرؤها من المستودع | إزالة من git، `.gitignore`، سكربت موحّد يستورد المادة من GitHub Secrets مع بصمة SHA-256، فشل مبكر في Gradle، فحص gitleaks في CI، `SECURITY.md` |
| كلمة مرور `admin` في الـ Worker مضمّنة في `CloudflareConfig.kt` | أُزيلت من الكود؛ الدخول التلقائي باقٍ عبر `BuildConfig` المملوء من الأسرار `MARINA_WORKER_*` (بقرار المالك) |

### عالي — تفويض في الـ Worker
| الثغرة | الدليل | الإصلاح |
|---|---|---|
| **الحذف الناعم عبر `create` يتجاوز كل بوابات الحذف**: `{"operation":"create","data":{"deleted_at":1}}` يدفن أي دفعة/مصروف/دين من staff دون `payments.delete` | مؤكد E2E على D1 | `isDeleteOperation` يعامل `create`+`deleted_at` كحذف (تتوافق الآن مع المنفّذ في `database.ts`) |
| **انتحال actor**: `actor` ادعاء من العميل غير مرتبط بالـJWT؛ حساب خدمة staff يدّعي UUID مدير + نسخة اعتمادات (عدد صغير يُخمَّن) فيتجاوز مصفوفة البوابات | مقروء ومؤكد | **سقف الصلاحية** في `evaluateActorAccess(…, jwtRole)`: الهوية المُدّعاة لا تتجاوز دور الـJWT (staff لا يتصرّف كحساب إداري، manager لا كـadmin). `rooms`/`employees` أُضيفا لكيانات القراءة المخزنية |

### متوسط
| الثغرة | الإصلاح |
|---|---|
| staff يعدّل `rooms.price` أو `employees.basic_salary` بلا بوابة بينما مسار AI يرفضه | بوابة `payments.discount` / `employees.withdraw` عند **تعديل** القيمة على صف قائم (الإنشاء بسعر يبقى متاحاً كي لا ينكسر إنشاء الغرف) |
| دلو تسجيل الدخول (anti brute-force) يفشل مفتوحاً عند عطل D1 | `checkRateLimit(…, failClosed=true)` لمسار login فقط |

**اختبارات انحدار جديدة:** `worker/test/security.regressions-20260102.test.ts` (3 اختبارات ناجحة). `npm run typecheck` سليم. اختبارات الـ Worker: 583 ناجح، 4 فاشلة **مسبقة** (من commit سياسة «المدير فقط» الأخير — غير متعلقة بهذه التعديلات).

---

## ب. ثغرات مؤكدة متبقية — تتطلب قرار المالك أو تغيير عقد

### حرج (تدوير إلزامي — راجع SECURITY.md)
- كل الأسرار في تاريخ Git: مفتاحا التوقيع، Service Role لـ Supabase، GitHub PAT، GitHub App token، مفتاح SSH، توكنات Telegram، مفاتيح Cloudflare في PHP. **تنظيف التاريخ يحتاج force-push وموافقتك** — لم يُنفَّذ.

### عالي
1. **حساب خدمة مشترك بدور admin لكل الأجهزة** (`ensureLoggedIn` يستخدم اعتماداً واحداً): يُبطل تفعيل RBAC في الـ Worker عملياً — كل جهاز مميّز، و`app_users.password` (هاشات PBKDF2) وكل الجداول تصل لكل هاتف. **الإصلاح الجذري:** تسجيل دخول لكل مستخدم (`users`/`app_users`) أو توكنات جلسة قصيرة العمر لكل جهاز.
2. **`actor` غير موقّع**: السقف يغلق التصعيد، لكن مديراً يملك توكن خدمة يستطيع إغفال actor أو ادعاء UUID مدير آخر. الإغلاق الكامل يتطلب توكن جلسة بشري موقّعاً من الخادم (تغيير عقد عميلين — مؤجل بقرار المالك في تعليقات `actor-access.ts`).
3. **توكنات JWT لا تنتهي** (`JWT_EXPIRY_HOURS="0"`) ولا يوجد مسار إبطال لكل مستخدم/جهاز (لا endpoint لتغيير كلمة المرور). الأثر: توكن مسروق صالح للأبد. الإصلاح: `POST /api/auth/change-password` يُحدّث `password_hash` (يبطل عبر `cred`) + سجل جلسات `jti` في D1.
4. **مدير مسار migrate يمكنه حقن استعلام فرعي داخل تعليق SQL** (`stripSqlStrings` لا يعرف التعليقات) لقراءة `users.password_hash` إلى جدول قابل للسحب. الإصلاح: رفض `--`/`/*` خارج النصوص + قواعد لكل VALUES.
5. **`op.deviceId` من العميل**: يسمح بخفي صفوف عن جهاز ضحية (تُعلَّم معرفات الأجهزة من realtime presence). الإصلاح: ختم `device_id` من الـJWT فقط.

### متوسط
6. `GET /api/telegram-config` يعيد توكن البوت نصاً لأي دور incl. staff — الأفضل إرسال الإشعارات من الخادم.
7. Android: تخزين الأسرار يتراجع للنص الصريح مدى عمر العملية بعد خطأ Keystore عابر (`AppModule.kt:196-197`) — يجب عدم التخزين النصي وإظهار الحالة المتدهورة.
8. Android: تصدير XLSX/JSON غير مشفّر يشمل `app_users.password` و`devices.fcm_token` وكل PII في `getExternalFilesDir` (مقروء على API 26–28 بتطبيقات أخرى) — استثناء `app_users`/`fcm_token` والكتابة في `filesDir`.
9. Android: عنوان Worker مخصص يُرسل إليه الـJWT وكلمة المرور لأي مضيف يدخله المستخدم بلا إعادة مصادقة (`WorkerEndpoints.setCustomUrl`) — قائمة سماح للمضيفين + إعادة دخول.
10. Android: مسؤول محلي ثابت (`LocalAdminAuth.ADMIN_PASSWORD_HASH` عام، لا يمكن إبطاله، بلا حد محاولات).
11. مزامنة Android: تعديل محلي أثناء pull جارٍ → الصف المحلي يتباعد عن الخادم دائماً حتى pull كامل (`SyncIngestorRegistry` LWW يتجاوز `hasPendingLocalEdit`; الدفع الناجح لا يُطابق الصف) — متابعة `Deferred` + إعادة تطبيق بعد push.
12. ساعة المزامنة تتقدم على الزمن الحقيقي بثانية لكل كتابة → تعديلات بلا `base` تُرفض `superseded` حتى يلحق بها الزمن.
13. CI: APK غير مبهم وموقّع بمفتاح الإنتاج + APK debuggable يُرفعان كـ artifacts في مستودع عام؛ `-keep` الواسع في ProGuard يعطّل التشويش لكل طبقة البيانات/المجال.

### منخفض (مختارات)
- PBKDF2 25k تكرار (OWASP 600k) — ارفع تدريجياً مع ترقية الهاش عند الدخول؛ سباق bootstrap في `/auth/register` (أصلحه بعبارة `INSERT … SELECT … WHERE NOT EXISTS` ذرية)؛ realtime hub يبثّ metadata كل الكيانات لكل دور بلا فلترة؛ `request.json()` بلا سقف حجم في login/register/AI؛ مسار AI يكتب `Date.now()` بالمللي ثانية في buoocked (`ai.ts:824`) ويقفز تحقق push؛ `countedPaymentExpr` يرجع لمعرّف رقمي محلي؛ تعريف «المصروف النقدي» مختلف بين التقرير اليومي وKPI.

---

## ج. دين الكود (خطة تدريجية واقعية)

| الأولوية | البند | الخطوة الأولى |
|---|---|---|
| 1 | `worker/src/database.ts` 4974 سطرًا، 11 مسؤولية، مسارا كتابة مزدوجان | استخراج الدوال النقية (`sync-merge.ts`, `sync-validation.ts`) ثم `SyncClock` ثم `PullEngine` ثم `StatementBuilder` — كل خطوة بسلوك محفوظ واختبارات موجودة |
| 2 | `SyncIngestorRegistry.kt` 2880 سطرًا | فصل: تطبيع wire، حل FK، قرار LWW، مخازن الكيانات |
| 3 | ثلاثة تعريفات لـ«نية الحذف» (`actor-access.ts`, `push-semantics.ts`, `database.ts`) — سبب الثغرة العالية الأولى | توحيدها في مسند واحد (`isTombstoneIntent`) |
| 4 | أربع دوال CORS مختلفة + منع 429 مكرر + فحوص دور inline | `corsHeaders` واحدة، `rateLimitedResponse()`، جدول مسارات `{method, path, roles}` بدل راوتر 585 سطرًا |
| 5 | `sync_conflicts` بلا فهارس وبلا حد نمو، يُفحص لكل سجل مسحوب | فهارس `(targetTable, uuid)`، `(hidden_at, resolution)` + سياسة احتفاظ |
| 6 | 290 `remember` مقابل 3 `rememberSaveable` — فقدان النماذج عند موت العملية | نقل حالة النماذج إلى ViewModels أو `rememberSaveable` |
| 7 | 4 وظائف `catch (e: Exception)` في coroutines تبتلع `CancellationException` (~145 موضعاً) | `runCatchingCancellable` الموحّد (موجود في 36 ملفًا) |
| 8 | 4,286 سلسلة عربية ثابتة، 0 `stringResource` | استخراج المشترك أولاً («إلغاء»، «حفظ»، «نقدي»، «مكتمل») |
| 9 | detekt فعلياً الافتراضي ولا يحمي الفرع | `detektBaseline` + `maxIssues: 0`، ثم قواعد complexity/exceptions/coroutines، ثم ربطه بـ`pull_request` |
| 10 | CI: 5 استخدامات `reactivecircus/android-emulator-runner@v2` وغيرها بوسوم متحركة، `persist-credentials` افتراضي، `${{ }}` في `run`، لا `pull_request` triggers | تثبيت على SHA، `persist-credentials: false`، تمرير عبر `env:`، إضافة `pull_request` |
| 11 | مسؤولو ملفات ضخمة: `PdfExporter.kt` 2183، `BookingFinancials.kt` 1659، `BookingPaymentViewModel.kt` 1442 | الانقسامات المقترحة في الجدول أدناه |

**أكبر الملفات (خطوط):** PdfExporter 2183 · BookingFinancials 1659 · SyncIngestorRegistry 2880 · OutboxRepository 1510 · BookingPaymentViewModel 1442 · EnhancedBookingCalculationService 1525 · GuestPriceAdjustmentService 1224 · SyncManager 1188 · DebtsListScreen 1307 · GuestsScreen 1298 · BookingPaymentScreen 1276 · GuestEditScreen 1252 · DashboardScreen 1252 · BookingEditScreen 1169 · database.ts 4974.

---

## د. ما فحصناه ووجدناه سليماً
توقيع JWT يُتحقق قبل الادعاءات مع HMAC ثابت (لا `alg:none`)؛ مقارنات constant-time لكلمة المرور والتوقيع ومفتاح الجسر؛ ترويسات `x-mh-*` لا تُصدَّق إلا بمفتاح جسر صحيح؛ Telegram config مشفّر AES-256-GCM بـIV عشوائي وHKDF؛ لا SQL injection كلاسيكي (كل القيم bound، أسماء الجداول بيضاء)؛ Room بلا `fallbackToDestructiveMigration`؛ enqueue ذري داخل معاملة؛ معرفات idempotency طرف-لطرف؛ المؤشر يُحفظ بعد التطبيق؛ لا `HttpLoggingInterceptor` ولا `GlobalScope`/`runBlocking`؛ Manifest/backup/network config سليمة.
