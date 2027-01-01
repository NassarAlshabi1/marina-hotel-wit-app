# سياسة الأمان وحادثة تسريب الأسرار — Marina Hotel

> **التاريخ:** 2027-01-02 · **الفرع:** `agent/android-cloudflare` · **المستودع عام (Public)**

## 1. ملخّص الحادثة

عُثر في الفرع (في الشجرة الحالية **وفي تاريخ Git**) على مادة توقيع واعتمادات حقيقية.
لأن المستودع عام، فهي تُعدّ مكشوفة للجميع ويجب **تدويرها** — إزالتها من الكود لا تكفي.

| # | ما تسرب | أين | الخطوة الواجبة على المالك |
|---|---------|-----|---------------------------|
| 1 | مفتاح توقيع Android `marina-hotel-key` (binary + base64) وكلمتا المرور `Marina2025!…` | `mobile/Keystore.txt`، `mobile/android/key.properties`، CI يفكّه في 4 workflows | **بقرار المالك (2027-01-02): المفتاح نفسه محفوظ ونُقل إلى GitHub Secrets** (`MARINA_KEYSTORE_*`) ولم يُحذف. التدوير يبقى موصى به لاحقاً لأن المفتاح كان عاماً (القسم 3) |
| 2 | مفتاح توقيع أقدم `release.keystore` (SHA-256 يبدأ `0a3d8c88…`) | `mobile/android/app/release.keystore` | يُعدّ مكشوفاً أيضاً؛ إن كان يوقّع أي إصدار سابق فدوّره |
| 3 | كلمة مرور حساب `admin` في الـ Worker | `CloudflareConfig.kt` (`DEFAULT_PASSWORD = "admin"`) + تاريخ Git | **بقرار المالك: الدخول التلقائي باقٍ** والاعتماد يُحقن وقت البناء من الأسرار `MARINA_WORKER_USERNAME/PASSWORD` (أُنشئتا بالقيمة الحالية). غيّر كلمة `admin` على الخادم ثم حدّث السر — الكلمة نفسها ما زالت مكشوفة في التاريخ |
| 4 | مفتاح Supabase **Service Role** + Anon key + حساب اختبار | `mobile/lib/utils/supabase_config.dart`، `test/supabase_sync_test.dart`، `CREDENTIALS_CONFIGURED.md` (history) | تدوير مفاتيح Supabase من لوحة التحكم؛ حذف مشروع Supabase إن لم يُستخدم |
| 5 | GitHub Fine-grained PAT | `.github/workflows/summary.yml` (history) | **إبطال التوكن** من GitHub → Settings → Developer settings |
| 6 | GitHub App token | `opencode.json` (history) | إبطال التوكن/إعادة توليده |
| 7 | مفتاح SSH خاص | `mobile/test/fixtures/tunnel_certs/server.testkey` (history) | إزالة المفتاح العام من أي `authorized_keys`/نفق وتوليد زوج جديد |
| 8 | توكنات Telegram Bot | `mobile/lib/utils/env.dart`، `scripts/appwrite/*.json/py` (history) | إبطال التوكن عبر BotFather (`/revoke`) |
| 9 | مفاتيح Cloudflare API داخل PHP | `includes/functions.php`، `MARINA_HOTEL_PORTABLE/**`، `fix_payment_system.php` (history) | تدوير مفاتيح Cloudflare (Global API Key / Token) من لوحة Cloudflare |
| 10 | مفاتيح WhatsApp / Google Drive / API عامة | `whatsapp_service.dart`، `GOOGLE_DRIVE_CONFIG_UPDATE.md`، `.env` (history) | تدوير ما ينطبق |
| 11 | التوكن الذي استُخدم لهذا التدقيق (صلاحيات `admin:org`, `delete_repo`) | محادثة الدعم | **إبطاله فوراً** — لا تُرسل توكنات في المحادثات |

## 2. ما أُصلح في الكود (هذا الفرع)

- **إزالة الملفات المتتبَعة:** `mobile/Keystore.txt`، `mobile/android/key.properties`، `mobile/android/app/release.keystore` لم تعد في git، وكل ما يشبهها محجوب في `.gitignore`.
- **الاستيراد من الأسرار فقط:** سكربت موحّد `.github/scripts/android-restore-signing-key.sh` يبني مادة التوقيع وقت البناء من GitHub Secrets ويتحقق من بصمة SHA-256. تستخدمه الـ workflows الأربعة بدل قراءة ملف من المستودع.
- **فشل مبكر في Gradle:** `assembleRelease` بلا مادة توقيع يفشل برسالة واضحة بدل إنتاج APK غير موقّع بصمت (`-PmarinaUnsignedRelease` للاختبار المحلي فقط).
- **حاجز ضد التكرار:** workflow `secrets-scan.yml` (gitleaks مثبّت على commit SHA) + `.gitleaks.toml` بقائمة سماح ضيقة موثّقة + `.gitleaksignore` لبصمات التسريبات التاريخية فقط.
- **الدخول التلقائي في Android باقٍ، والاعتماد من الأسرار:** `CloudflareConfig.DEFAULT_*` تُقرأ من `BuildConfig` الذي يملؤه Gradle من `MARINA_WORKER_*` (بيئة CI أو `local.properties` محلياً). غياب السرّ = شاشة الدخول الصريحة.
- **الأسرار أُنشئت فعلاً في المستودع (2027-01-02):** `MARINA_KEYSTORE_BASE64/PASSWORD/SHA256`، `MARINA_KEY_ALIAS`، `MARINA_KEY_PASSWORD`، `MARINA_WORKER_USERNAME/PASSWORD`.
- **إصلاحات الـ Worker الأمنية** (تفاصيلها في `docs/SECURITY_AUDIT_2027-01-02_AR.md`).

## 3. أسرار GitHub (أُنشئت بالفعل — هذه الخطوات للتدوير أو التحديث)

```
Settings → Secrets and variables → Actions → New repository secret
  MARINA_KEYSTORE_BASE64     = base64 -w0 marina-hotel-NEW.jks
  MARINA_KEYSTORE_PASSWORD   = <كلمة المخزن>
  MARINA_KEY_ALIAS           = marina-hotel-key
  MARINA_KEY_PASSWORD        = <كلمة المفتاح>
  MARINA_KEYSTORE_SHA256     = sha256sum marina-hotel-NEW.jks   (اختياري لكن مُوصى به)
```

محلياً: `cp mobile/android/key.properties.example mobile/android/key.properties` ثم تعبئة القيم (الملف متجاهَل في git).

لاعتتماد الدخول التلقائي في بناء محلي أضف إلى `mobile/android/local.properties` (متجاهَل في git):
```
MARINA_WORKER_USERNAME=<اسم المستخدم>
MARINA_WORKER_PASSWORD=<كلمة المرور>
```

ملاحظة: الاعتماد المُحقن يُضمَّن داخل APK (كأي اعتماد عميل) ويستخرج بفك التجميع؛ إزالته من الكود العام تغلق الوصول الحرّ إليه فقط. الحل الدائم يبقى دخولاً لكل مستخدم (القسم ب/1 من تقرير التدقيق).

## 4. تنظيف تاريخ Git (يتطلب موافقة المالك — لم يُنفَّذ)

الأسرار أعلاه ما زالت في تاريخ الفرع. الخطوات (قوية/غير قابلة للتراجع — انسخ نسخة احتياطية أولاً):

```bash
git clone --mirror https://github.com/NassarAlshabi1/marina-hotel-wit-app.git repo-mirror.git
cd repo-mirror.git
pip install git-filter-repo
git filter-repo --invert-paths --path mobile/Keystore.txt \
  --path mobile/android/key.properties --path mobile/android/app/release.keystore \
  --path mobile/lib/utils/supabase_config.dart --path test/supabase_sync_test.dart \
  --path CREDENTIALS_CONFIGURED.md --path opencode.json --path .github/workflows/summary.yml \
  --path mobile/test/fixtures/tunnel_certs/server.testkey --path mobile/lib/utils/env.dart \
  --path scripts/appwrite/appwrite_cloud_backup.json --path scripts/appwrite/appwrite_cloud_restore.py \
  --path includes/functions.php --path "includes/functions - Copy.php" \
  --path MARINA_HOTEL_PORTABLE/includes/functions.php --path "MARINA_HOTEL_PORTABLE/includes/functions - Copy.php" \
  --path fix_payment_system.php --path mobile/.env --path marinahotel/.env \
  --path-regex '^mobile/lib/services/(whatsapp_service|cloudflare_sync_manager|providers)\.dart$' \
  --path-regex '^mobile/lib/services/repositories/expenses_repository\.dart$' \
  --path-regex '^mobile/lib/(screens/settings/whatsapp_settings_screen\.dart|providers/repository_providers\.dart)$' \
  --use-base-name-of-ref
git push --force --mirror
```

بعد ذلك احذف `.gitleaksignore` (لم تعد البصمات 필요) واطلب من GitHub تعطيل أي caches/PR diffs قديمة (Support إذا لزم).

## 5. قواعد للمستقبل

1. لا ملف `.jks/.keystore/.env/key.properties` في git — الحاجز في CI يرفضها.
2. أي اعتماد جديد → GitHub Secrets أو `wrangler secret put`، لا ثوابت في الكود.
3. التوكنات تُمنح بأقل صلاحية (`repo` فقط للاستخدام العادي)، وتُلغى بعد كل استخدام لمرة واحدة.
