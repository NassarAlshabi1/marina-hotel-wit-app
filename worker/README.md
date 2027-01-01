# Marina Hotel — Cloudflare Worker API + D1 Sync

**التقنيات:** Cloudflare Worker (TypeScript) + D1 Database + Durable Objects.
**عقد البيانات:** snake_case مرآة 1:1 لجداول Drift المحلية (خطة D4).

## البنية الفعلية

```
worker/
  src/
    index.ts               ← Router + CORS + rate limit (D1) + Auth + /health + cron
    auth.ts                ← JWT HMAC-SHA256 + PBKDF2 (25k، versioned) + أدوار
    access.ts              ← بوابات الأدوار المميزة وهويات أجهزة الاختبار
    sync.ts                ← pull / push / migrate / log / conflicts + SQL whitelist
    database.ts            ← كيانات المزامنة + sync_clock أحادي + LWW/VC + PRAGMA whitelist
    sync-lock.ts           ← SyncLockDO: أقفال كيانات + cursors
    realtime-hub.ts        ← RealtimeHubDO: WebSocket hub (Hibernation API)
    ai.ts                  ← مساعد AI (Workers AI + REST fallback، مهلة وسقف prompt)
    finance.ts / finance-data.ts / finance-routes.ts ← تقارير مالية بنافذة تاريخية
    expense-kind.ts        ← تصنيف المصروفات
    maintenance.ts         ← cron يومي: تنظيف idempotency_log (احتفاظ 30 يوماً)
    actor-access.ts        ← بوابات صلاحيات actor مقابل صف D1 الحالي
    telegram-config.ts     ← إعداد Telegram المركزي المشفَّر (AES-GCM في D1)
    daily-report.ts        ← ملخص اليوم الفندقي (daily_summary)
  schema.sql               ← مخطط D1 الأساسي
  migrations/              ← 0002…0022 (آخرها 0022 تحقق الليالي/التواريخ)
  relay/                   ← جسر pages.dev (هوية العميل الحقيقية، RELAY_SECRET)
  test/                    ← vitest + @cloudflare/vitest-pool-workers (37 ملفاً)
  wrangler.toml            ← إعدادات النشر (D1 + DO×2 + AI + cron، بلا KV)
  vitest.config.ts
  tsconfig.json / tsconfig.test.json
```

> ملاحظة: **لا يوجد R2 ولا storage.ts داخل هذا المستودع** — عميلا المزامنة
> هما تطبيق Kotlin في `mobile/android/` (فرع `agent/android-cloudflare`)
> وعميل Dart على فرعه الخاص، وكلاهما يكلّم هذا الـWorker.

## الإعداد

### 1. قاعدة بيانات D1

```bash
# إنشاء قاعدة جديدة (مرة واحدة)
wrangler d1 create marina-hotel-db
# ← ضع database_id الناتج في wrangler.toml

# قاعدة جديدة: طبّق المخطط الكامل ثم الترقيع
npm run db:init
npm run db:migrate

# قاعدة قائمة أُنشئت قبل ترقيع inventory/blacklist: الترقيع فقط
npm run db:migrate
```

### 2. الأسرار (Cloudflare Secrets — لا تُخزن في wrangler.toml أبداً)

```bash
wrangler secret put JWT_SECRET    # توقيع JWT؛ تدويره يُبطل كل التوكنات دفعة واحدة
wrangler secret put AI_TOKEN      # Workers AI REST fallback في src/ai.ts
wrangler secret put RELAY_SECRET  # جسر pages.dev — ⚠️ حيّ في الإنتاج وغير موجود
                                  # في wrangler.toml: أي نشر يعيد بناء الربطات
                                  # من الملف وحده سيفقده (انظر قائمة النشر أدناه)
wrangler secret put TELEGRAM_CONFIG_ENCRYPTION_SECRET
                                  # تشفير إعداد Telegram المركزي في D1
                                  # (src/telegram-config.ts) — قيمة عشوائية
                                  # ≥32 حرفاً؛ بدونه يفشل PUT /api/telegram-config
                                  # مغلقاً 503 ولا يُخزَّن شيء. السر الرابع:
                                  # به يصبح مجموع الربطات 15 (أدناه).
```

### 3. النشر والتحقق

```bash
npm install
npm run typecheck && npm test                  # بوابة محلية إلزامية
npx wrangler deploy --dry-run --outdir dist    # تحقق تجميع بلا نشر
npm run deploy                                 # نشر فعلي (بأمر المالك فقط)
curl https://api.adenmarina.dpdns.org/health   # النطاق الأساسي → {"status":"ok","d1":"ok",…}
curl https://<worker>.workers.dev/health       # الاحتياطي — نفس الرد
```

## قائمة نشر/تراجع Worker (إلزامية — لا تنشر من الذاكرة)

النشر عبر API/الموصّل قد يستبدل الإعدادات القائمة بصمت؛ لذلك:

- [ ] **keep_bindings**: أي نشر يجب أن يحفظ الربطات الـ15 كلها
      (D1 `DB` + DO `SYNC_LOCK`/`REALTIME_HUB` + AI + 7 vars + الأسرار
      الأربعة `AI_TOKEN`/`JWT_SECRET`/`RELAY_SECRET`/
      `TELEGRAM_CONFIG_ENCRYPTION_SECRET`). ملف `wrangler.toml` يعلن
      11 فقط (4 موارد + 7 vars — تحقق بـ`wrangler deploy --dry-run`)؛
      الأسرار الأربعة خارجه. لا تعيد بناء الربطات من الملف وحده —
      `RELAY_SECRET` وسر Telegram غير موجودين فيه وسيُفقدان.
- [ ] **ترتيب نشر Telegram/0020 إلزامي** (بأمر المالك فقط، و0020
      ملف غير مطبق حتى يُنفَّذ هذا): 1) ضبط السر الرابع
      `TELEGRAM_CONFIG_ENCRYPTION_SECRET` بقيمة عشوائية ≥32 حرفاً
      (`wrangler secret put …`) ← 2) تطبيق ترحيل `0020` على D1
      (`npm run db:migrate:telegram-config:remote`) ← 3) نشر
      الـWorker بـkeep_bindings شاملاً الربطات الـ15 ← 4) تحقق
      `/health` على النطاقين (200 + `d1:"ok"`). لا تعكس الترتيب:
      كود يقرأ جدولاً غير موجود أو سراً غير مضبوط يفشل مغلقاً.
- [ ] **`db:migrate:remote:full`** يغطي الآن 0002…0022 بالترتيب
      (آخرها `0022_nights_dates_validation.sql`، وسكربته الفردي
      `db:migrate:nights-dates-validation:remote`)،
      وهو لقاعدة جديدة/مرجع تسلسل — **لا تشغّله على إنتاج قائم**
      دفعة واحدة: ترحيلات `ADD COLUMN` (0005/0006/0007/0011/0012/
      0015/0016/0017/0019) ترتدّ إن العمود موجود أصلاً. على القائم
      طبّق الناقص فقط بعد فحص `PRAGMA table_info` على الحي.
- [ ] **cron** `17 3 * * *` (تنظيف idempotency_log) يبقى كما هو.
- [ ] **ترحيلات DO** `v1` (SyncLockDO) و`v2` (RealtimeHubDO) تُحفظ؛
      لا حذف ولا إعادة تسمية كلاسات.
- [ ] **ترحيلات D1 قبل الـWorker** إن اعتمد الكود الجديد على مخطط جديد
      (كما في 0019)؛ وافحص `PRAGMA table_info` على الحي قبل أي إعادة
      تشغيل لترحيل يحوي `ADD COLUMN`.
- [ ] **النطاقان**: `api.adenmarina.dpdns.org` أساسي (Custom Domain،
      منطقة Active؛ النطاق الحر ينتهي 2027-09-28 والتجديد يفتح قبلها
      بـ~120 يوماً) وworkers.dev احتياطي تلقائي في العميل. تحقق من
      `/health` على الاثنين بعد النشر (200 + `d1:"ok"`).
- [ ] **التراجع**: إعادة نشر النسخة السابقة من لوحة Cloudflare
      (Workers → marina-hotel-api → Deployments → Rollback) بنفس
      الربطات المحفوظة، ثم `/health` على النطاقين. ترحيلات D1
      الإضافية لا تُراجع — الكود السابق يتجاهل الأعمدة الجديدة.
- [ ] لا staging حالياً: النشر يذهب للإنتاج مباشرة، فبوابة
      typecheck + الاختبارات الكاملة + dry-run هي خط الدفاع الوحيد.

## التشغيل والمراقبة (runbook مختصر)

- **`/health`** (بلا مصادقة): يفحص D1 فعلياً (`SELECT 1`، مهلة ثانيتين،
  نتيجة مخزنة 10 ثوانٍ لكل عزل). سليم → 200 `status:"ok", d1:"ok"`؛
  D1 مقطوعة → 503 `status:"degraded", d1:"unreachable"` بلا تفاصيل خام.
  503 ليست من حالات تدوير النطاق في العميل فلا churn عند عطل مشترك.
- **`/api/health/d1`** (بمصادقة): نفس الفحص + `latency_ms` وقدرة
  `expense_kind` — يستدعيه التطبيق عند الفتح.
- **السجلات**: طلبات JSON منظمة
  (`request_id/method/path/status/duration_ms`)،
  وأحداث منظمة بحقل `event` قابلة للعدّ والبحث في Workers Logs:
  `maintenance_cleanup_ok`/`maintenance_cleanup_failed` (cron)،
  `health_d1_unreachable` (تدهور D1، مسقوف بمرة/10 ثوانٍ/عزل)،
  `migrate_sync_clock_advance_failed` (فشل تقدّم ساعة المزامنة بعد
  ترحيل خام — الرد 500 صريح)، `unhandled_error`،
  `rate_limit_fail_open` (تحديد المعدل متوقف لعطل D1 والطلبات تمر —
  تنبيه فوري: حماية login ضد brute-force متوقفة معه)،
  `realtime_broadcast_failed` (بث realtime فشل، المزامنة الدلتا
  تُكمل التقارب — تنبيه عند التكرار لا عند المرة الواحدة).
  فشل cron لا يعطل الخدمة؛ التشغيل التالي (24 ساعة) يكمل الحذف.
- **معرّف الارتباط وترويسات الرد** (2026-12-26): كل رد (عدا ترقية
  WebSocket 101) يحمل `X-Request-Id` — قيمة `cf-ray` الآمنة من
  الحافة أو UUID مولّد — ونفس القيمة في سطر سجل الطلب وأحداثه
  المنظمة: بلاغ جهاز برقم الطلب يقود مباشرة إلى سطره في Workers
  Logs. وكل رد يحمل `Cache-Control: no-store` (إن لم يضبطها
  المعالج بنفسه) و`X-Content-Type-Options: nosniff` — ردود
  التوكنات والمزامنة والمالية وتوكنات FCM لا تُخزَّن عند وسيط.
- **`[observability]` مفعَّل في `wrangler.toml`** (2026-12-25):
  يحفظ سجلات Workers لتبقى الأحداث أعلاه قابلة للبحث بعد انتهاء
  الطلب. إعداد نشر فقط — لا يغيّر bindings/cron/secrets ولا يسري
  إلا مع النشر القادم بأمر المالك.
- **لا تنبيهات خارجية بعد — قرار/تفعيل مالك**: لا يوجد رصد آلي
  يوقظ أحداً عند 503 أو فشل cron؛ الاكتشاف يدوي عبر `/health`
  والسجلات. الخيارات عند قرار المالك: أ) مراقب خارجي يطرق
  `https://api.adenmarina.dpdns.org/health` كل بضع دقائق وينبّه
  عند 503/انقطاع متكرر (الأبسط، يغطي D1 والنطاق معاً)؛
  ب) Cloudflare Notifications على أخطاء/استخدام Workers إن توفرت
  في الخطة؛ ج) تنبيه على أحداث `event` أعلاه في Workers Logs
  (أي `maintenance_cleanup_failed` أو
  `migrate_sync_clock_advance_failed` مرة واحدة يكفي للتنبيه،
  و`health_d1_unreachable` المتكرر). لم يُفعَّل أيٌّ منها من الكود.
- **عند تدهور `/health`**: جرّب النطاقين؛ إن تدهور الاثنان فالعطل في
  D1/الـWorker لا في النطاق. راجع Workers Logs عن
  `health_d1_unreachable` و`unhandled_error`، ثم تراجع عن آخر نشر
  إن تزامن معه (أعلاه).

### جاهزية إنتاجية (PRR) — حالة وشروط متبقية (2026-12-26)

مراجعة بمهارة Production Readiness Reviewer على الـWorker وحده.
المُنجز في الكود: صحة D1 حقيقية، سجلات منظمة بمعرّف ارتباط،
أحداث `event` قابلة للتنبيه (أعلاه)، `[observability]`، تحديد
معدل + دلو login، مهلات وسقوف AI، `no-store`/`nosniff`، تراجع
موثق، cron تنظيف idempotency. **شروط متبقية لا تُغلق من الكود
وحده — قرار/تفعيل مالك، ولا تُعدّ منجزة حتى تُفعَّل فعلاً:**

1. **تنبيه خارجي** (الأهم): لا شيء يوقظ أحداً عند 503/فشل cron/
   `rate_limit_fail_open` — الخيارات في فقرة التنبيهات أعلاه.
2. **لا staging**: النشر للإنتاج مباشرة؛ بوابة typecheck+اختبارات+
   dry-run هي الدفاع الوحيد (قائمة النشر أعلاه).
3. **سعة غير مختبرة بحمل**: لا load test؛ حدود D1/Workers في
   الخطة الحالية هي السقف الفعلي، وأول ما يختنق غالباً كتابات
   `rate_limits` لكل طلب. يُراجع عند نمو عدد الأجهزة.
4. **احتفاظ سجلات التدقيق**: `sync_log`/`sync_conflicts` ينموان
   بلا TTL (عمداً — سجل مالي/تدقيقي)؛ أي تقليم حذفٌ يحتاج قرار
   مالك صريحاً بمدة احتفاظ، لا يُفعَّل من الكود تلقائياً.
5. **on-call شخص واحد** هو المالك؛ لا مناوبة ولا تصعيد — مقبول
   لحجم فندق واحد، ويُعاد تقييمه إن صار الاعتماد تشغيلياً حرجاً.
6. حدود معروفة بقرار مالك سابق لا تُفتح هنا: JWT بلا انتهاء
   تلقائي، `CORS_ORIGIN="*"` (عملاء أصليون + توكن)، وربط `actor`
   بتوكن جلسة موقّع لكل مستخدم (إغلاقه الكامل قرار مالك).

### 4. أول مستخدم (bootstrap)

```bash
curl -X POST https://<worker>.workers.dev/api/auth/register \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"...","role":"admin"}'
```
بعد وجود مستخدم نشط واحد، التسجيل المفتوح يُقفل تماماً؛ إنشاء مستخدمين
جدد يتطلب توكن admin صالح.

## الاختبارات

```bash
npm install
npm test          # 482 اختباراً (37 ملفاً) عبر vitest-pool-workers + miniflare D1/DO محلي
npm run typecheck # tsc للـ src وللـ tests
```

## نقاط النهاية

| Method | Path | Auth | الوصف |
|--------|------|------|-------|
| GET | `/health`, `/` | — | فحص حيوية شامل D1 (200 ok / 503 degraded) |
| GET | `/api/health/d1` | ✅ | فحص D1 + latency + قدرة expense_kind |
| GET | `/api/ping` | — | قياس سرعة الشبكة (~1KB) |
| POST | `/api/auth/register` | — (أول مستخدم فقط) ثم admin | bootstrap + إنشاء مستخدمين |
| POST | `/api/auth/login` | — | دخول → JWT (بلا انتهاء تلقائي: `JWT_EXPIRY_HOURS=0`) |
| POST | `/api/ai/query` | ✅ | مساعد AI (مهلة وسقف حجم prompt) |
| GET/POST | `/api/finance/*` | ✅ | تقارير مالية بنافذة تاريخية |
| POST | `/api/admin/sync/rotate-epoch` | admin | تدوير جيل المزامنة (أدناه) |
| GET | `/api/sync/pull?cursor=0&limit=200&exclude_device=X` | ✅ | سحب دلتا + مرشح echo |
| POST | `/api/sync/push` (gzip اختياري) | ✅ | دفع outbox ≤100 عملية |
| POST | `/api/sync/migrate` (gzip) | ✅ | ترحيل SQL دفعي — INSERT whitelist ذرّية |
| GET | `/api/sync/log?limit=&offset=` | ✅ | سجل تدقيق المزامنة |
| GET | `/api/sync/conflicts?limit=` | ✅ | سجل التعارضات |
| POST | `/api/sync/lock` / `unlock`, GET `/api/sync/locks` | ✅ | أقفال كيانات عبر SyncLockDO |
| GET | `/api/realtime` (Upgrade: websocket) | ✅ | WebSocket realtime hub |
| POST | `/api/devices/register`, GET `/api/devices/tokens` | ✅ | أجهزة FCM |
| GET | `/api/stats` | ✅ | عدّادات كل الجداول |
| GET/PUT/DELETE | `/api/telegram-config` | ✅ (PUT/DELETE مدير/مشرف) | إعداد Telegram المركزي المشفَّر — خارج المزامنة/outbox |

## عقد المزامنة

- **الهوية:** `local_uuid` هو مفتاح العميل (UNIQUE)؛ `id` AUTOINCREMENT
  داخلي يُولده الخادم ولا يُشير إليه العملاء.
- **الحقول:** snake_case مطابق لأعمدة Drift؛ الحقول غير المعروفة تُرشّح
  عبر `PRAGMA table_info` قبل الكتابة (حماية SQLi على مستوى المعرّفات).
- **الدفع:** كل عملية تحمل `idempotencyKey` — التكرار يُعاد كـ `skipped`
  بنفس الاستجابة المخزنة في `idempotency_log`.
- **السحب:** مؤشر صحيح `updated_at` مُخصص من `sync_clock` أحادي
  (غير قابل للتكرار عالمياً) — مؤشر الخادم هو المرجع دائماً.
- **`exclude_device`:** يستبعد سجلات الجهاز نفسه من السحب (echo filter) —
  أعمدة الخادم (`device_id=''`) لا تُستبعد أبداً.
- **الحد الزمني للسحب:** `limit` يُقص فعلياً إلى [1, 200].

## حل التعارض

- **التصنيف:** مقارنة ساعات المتجهات — equal / local_newer / remote_newer /
  concurrent.
- **LWW:** الطابع الزمني للعملية (`updatedAt` من الـ outbox = clientTs) هو
  مرجع القرار؛ عند **تساوي** الزمن يفصل العداد `version` الأعلى — جهاز
  بساعة متأخرة يفوز برباط الزمن فقط إذا كان تعديله أحدث فعلاً.
- **التعارض المتزامن:** يُحفظ في `sync_conflicts` (الحل `last_write_wins`)
  مع كامل الحمولتين، وتُدمج ساعات المتجهات.
- **الحذف:** tombstone ناعم (`deleted_at`) بطابع `updated_at` فريد — يصل
  لكل الأجهزة مرة واحدة بالضبط عبر مؤشر الدلتا.

## الأمان

- JWT HMAC-SHA256 ذاتي التوقيع + مقارنة زمن ثابت للتواقيع وكلمات المرور.
- PBKDF2-SHA256 إصداري (25k للمفاتيح الجديدة، دعم legacy 10k للقراءة).
- Rate limiting على **D1** (نافذة ثابتة، UPSERT ذرّي + `RETURNING`) —
  لا KV (سقف الكتابة اليومي المجاني 1000/يوم وانفجار الاتساق النهائي)؛
  دلو login منفصل أصمد (20/نافذة) + `Retry-After` على 429؛ fail-open
  عند فشل الد1 للحفاظ على التوفر.
- `/api/sync/migrate`: كل عبارة تُحلَّل ببنية صارمة قبل التنفيذ
  (`src/migrate-sql.ts`: `INSERT [OR IGNORE] INTO <كيان> (أعمدة) VALUES
  (literals)` فقط — أي تعليق/استعلام فرعي/دالة/ON CONFLICT يرفض الدفعة)؛ التنفيذ
  بدفعات `db.batch()` ذرّية (50 عبارة/دفعة) مع fail-fast وإعادة محاولة
  آمنة (INSERT OR IGNORE فقط — OR REPLACE مرفوض). بعد التنفيذ تتقدم
  `sync_clock` فوق طوابع الصفوف المُرحَّلة؛ فشل التقدّم رد صريح
  500 + `success:false` + `syncClockAdvanced:false` (لا نجاح صامت
  قد يقفز بمؤشر سحب فوق كتابات لاحقة) وإعادة الدفعة نفسها تسترده.
- سقف مزدوج للحجم: مضغوط 10MB + مفكوك 10MB (دفاع zip-bomb).

## جيل بيانات المزامنة (epoch) — إعادة مزامنة كل الأجهزة من الصفر

كل رد `GET /api/sync/pull` يحمل `epoch` (جدول `sync_meta`، ترحيل `0010`).
التطبيق يحفظه؛ عند تغيّره يهمل الصفحة الحالية ويصفّر مؤشره ويعيد السحب
الكامل من الصفر تلقائياً.

**متى تُدوّره:** فقط بعد جراحة بيانات خادمية تحفظ الطوابع القديمة
(`updated_at`) — استعادة D1 Time Travel، إعادة استيراد، إصلاح جماعي —
لأن صفوفاً أقدم من مؤشرات الأجهزة لن تصلها بالسحب الدلتا أبداً.
**الكلفة:** كل جهاز يعيد سحباً كاملاً (ثقيل على الشبكات البطيئة) — لا
تدوّره لغير هذا السبب.

```bash
curl -X POST https://<worker>/api/admin/sync/rotate-epoch \
  -H "Authorization: Bearer <admin-jwt>"      # admin فقط (403 لغيره)
```

> ملاحظة ترحيل: 0008/0009 كانا مطبّقين يدوياً دون تسجيل في `d1_migrations`؛
> سُجّلا مع 0010 في 2026-09-29 (كلها `IF NOT EXISTS` — آمنة لإعادة التشغيل).

**إجراء الاستعادة الإلزامي (فجوة #18):** الاستعادة المتّسقة (Time Travel /
نسخة كاملة) تُعيد `sync_meta` و`sync_clock` مع البيانات، فلا إشارة داخل
القاعدة المستعادة تكشفها — التدوير التلقائي الكلي مستحيل بلا مرساة
خارجية. لذلك: **دوّر epoch يدوياً فوراً بعد أي استعادة** بالأمر أعلاه قبل
أن تسحب الأجهزة. ما يكشفه الـWorker تلقائياً هو الاستعادة غير المتّسقة
فقط (epoch موجود و`sync_clock` مفقود/صفر مع وجود بيانات) فيدوّر مرة
واحدة ويعيد زرع الساعة.

## ربط الجداول بالـUUID — لا اعتماد على id (ترحيل 0019)

مبدأ المالك: الـ`id` الرقمي مفتاح داخلي محلي فقط. هوية المزامنة وربط
الجداول والقيود الفريدة وإزالة التكرار وحل التعارض بالـ`local_uuid`
ورفقاء `*_uuid` حصراً؛ `server_id` والأعمدة الرقمية القديمة
(`employee_id`، `booking_local_id`، `related_id`…) ظلال تشخيصية لا
تدخل أي قرار عابر للأجهزة.

- قيود طبيعية UUID: `booking_nights(booking_uuid_cache, hotel_day_key)`
  و`salary_cycles(employee_uuid, cycle_key)` و
  `custom_list_items(list_key, name)` — فهارس فريدة جزئية على الصفوف
  الحية؛ صف قديم بلا UUID غير مقيد حتى يُدفع بالرفيق.
- رفقاء جدد: `expenses/payments.cash_transaction_uuid`،
  `payments.received_by_user_uuid`،
  `cash_transactions.reference_uuid/register_uuid/created_by_uuid`،
  `inventory_transactions.user_uuid` (إضافة لما كان: `employee_uuid`،
  `expense_uuid`، `booking_uuid_cache`، `cycle_uuid`،
  `item_local_uuid`، `entity_uuid`…).
- فشل قيد فريد يعود بـ`status` صريح في رد الدفع:
  `duplicate` (هوية طبيعية موجودة) أو `conflict` (قيمة تصادم صفاً
  آخر) أو `validation_error` (NOT NULL/CHECK) مع اسم القيد.
- **ترتيب نشر 0019 إلزامي:** الترحيل على D1 أولاً
  (`npm run db:migrate:sync-gaps:remote`) ثم نشر الـWorker — جدول
  `custom_list_items` يدخل نطاق السحب، وقبل الترحيل يبلّغ السحب خطأه
  ولا يتقدم مؤشر العميل. قبل التشغيل افحص
  `PRAGMA table_info(blacklist)` و`PRAGMA table_info(price_adjustments)`:
  إن وُجدت أعمدة `sync_timestamp/sync_origin` (المتوقع على الحي)
  احذف القسم الأخير (§9) من نسخة التنفيذ، وإلا قد يرتدّ الملف كله
  إن لفّه المنفّذ بمعاملة — انظر رأس ملف الترحيل.
- عقود سلك 0019: `status` ∈ {`duplicate`, `conflict`,
  `validation_error`} مع `constraint`؛ مسح null صريح عند التحديث
  يطبَّق على الأعمدة القابلة، وعند الإدراج يفشل NOT NULL مصنّفًا
  (لا تحويل لصفر)؛ الحقول المسقَطة تُبلَّغ في `dropped_fields`
  (نجاح مع تنبيه، لا إسقاط صامت)؛ `withdraw_date` بصيغة
  `yyyy-MM-dd` (توقيت عدن) مع قبول الصيغ الإرثية؛ `applied_at`
  بالثواني؛ الكيان `custom_list_items`.
