# جرد الوعود العائمة وتأكيد الرفع — Worker (2026-12-24)

المنهج: فحص أنواع TypeScript لكل عبارة في `src/*.ts` (13 ملفاً) —
أي استدعاء يعيد `Promise` كعبارة مستقلة دون `await`/`return`/إسناد/
تمرير، و`void` على وعد، وcallback ‏`async` إلى `forEach`. البوابة
الدائمة: `scripts/check-floating-promises.mjs` ضمن `npm run typecheck`
(لا eslint في المشروع؛ الفحص بمحلّل TypeScript الموجود أصلاً).
النتيجة: **صفر وعود عائمة**.

## التصنيف

| الموضع | النمط | التصنيف |
|---|---|---|
| `index.ts` ‏scheduled | `ctx.waitUntil(handleScheduledCleanup…then/catch)` — الموضع الوحيد | عمل يمكن فقدانه بأمان: تنظيف idempotency رتيب، فشله يُسجَّل JSON ويُكمله cron الغد؛ لا تأكيد عميل يعتمد عليه |
| `index.ts` ‏checkD1Health | وعد مشترك مخزَّن يُعاد ويُنتظَر، `then/finally` عليه | التزام قبل الرد: `/health` ينتظره؛ خاسر سباق المهلة قراءة `SELECT 1` فقط |
| `ai.ts` ‏withAiTimeout | `Promise.race` بمهلة + AbortController | خاسر السباق تصنيف AI (قراءة/نموذج) لا كتابة؛ REST يُلغى فعلياً، وربط [AI] قد يكمل خلفياً بلا أثر بيانات. كتابات AI نفسها `await batch/run/updateRecord` قبل رد التأكيد |
| `sync.ts` ‏handlePush broadcast | `await Promise.all(broadcast…)` بعد التزام كل العمليات، فشله يُسجَّل | أثر قابل للمصالحة: realtime تحسين فقط، التقارب بالسحب الدوري/المؤشر |
| `database.ts` ‏pullChanges | `await Promise.all(entities.map(fetchTableChanges))` | قراءة منتظَرة قبل الرد |
| `realtime-hub.ts` | `void ws/message/code…` | إهمال معاملات متزامنة، لا وعود |
| `sync.ts` ‏handleMigrate | دفعات `await batch` متسلسلة، ثم تقدم sync_clock وتطهير version بفشل مُسجَّل غير فادح | الكتابات ملتزمة قبل `success`؛ الأثران اللاحقان قابلان للمصالحة (حارس version عند أول تعديل، وتقدم الساعة عند ترحيل/تخصيص لاحق) — موثّق لا صامت |
| لا مواضع | `Promise.allSettled`، سلاسل `then` منفصلة، `map/forEach` ‏async | — |

## الثغرة التي وجدها الجرد وأُصلحت

تأكيد الرفع نفسه كان منتظَراً (`await executeOperationAtomically`
لكل عملية بالتسلسل)، لكن مطالبة idempotency في فروع الطفرة
المحروسة (تحديث/حذف/إحياء) كانت تُكتب في الـbatch نفسه **بردّ
نجاح نهائي قبل معرفة نتيجة الطفرة**؛ فإن خسرت الطفرة سباقاً
(0 صف) وفشل تصحيح المطالبة بعد الالتزام، ردّت إعادة المحاولة
بالمفتاح نفسه النجاح المخطط، فيحذف العميل صف outbox لم تُطبَّق
طفرته. كذلك غياب `meta.changes` كان يُعامل نجاحاً بلا تحقق.

الإصلاح (`database.ts`): المطالبة تحمل `_idem_state:'pending'`
وبصمة الانتقال (version+updated_at الفريد الذي تكتبه الطفرة
وحدها)؛ لا تأكيد نجاح إلا بعد التزام الـbatch وتثبيت الرد
النهائي، وفشل التثبيت/التصحيح يخرج فشلاً صريحاً يبقي outbox.
إعادة تشغيل pending تُحسم بفحص الصف نفسه: بصمة مطابقة ⇒
الطفرة التزمت فيُؤكَّد النجاح؛ غير ذلك ⇒ `lost_race` صريح مع
الصف الفائز (أو `deleted` إن قام القبر) — لا نجاح لم يحدث.
غياب `meta.changes` لطفرة محروسة صار فشلاً صريحاً لا تخميناً.

اختبارات: `test/sync.push.ack-after-commit.test.ts` — batch مؤجل
عمداً فلا نتيجة قبله؛ خسارة سباق + فشل تصحيح ⇒ فشل ثم
`lost_race`؛ نجاح طفرة + فشل تثبيت ⇒ فشل ثم تأكيد من البصمة.
