-- ═══════════════════════════════════════════════════════════════
--  0020 — إعداد Telegram المركزي المشفَّر (2026-12-25)
--
--  صف وحيد (id = 1) يحمل حمولة {botToken, chatId} مشفَّرة
--  AES-GCM-256 بمفتاح مشتق HKDF من سر البيئة
--  TELEGRAM_CONFIG_ENCRYPTION_SECRET (انظر src/telegram-config.ts).
--  لا عمود نصي لأي قيمة: ciphertext/iv بصيغة base64 فقط.
--
--  الجدولان خارج كيانات المزامنة عمداً (لا ENTITY_TABLES): التوكن
--  لا يدخل pull/push/outbox/الترحيل الخام. الجلب عبر
--  GET /api/telegram-config لكل مصادَق، والكتابة/الحذف لمدير/مشرف.
--  telegram_config_audit تدقيق بلا قيم (فعل + منفّذ + وقت).
--
--  ترتيب النشر (بأمر المالك فقط — لا نشر من هذا الملف):
--    1) wrangler secret put TELEGRAM_CONFIG_ENCRYPTION_SECRET
--       (قيمة عشوائية ≥ 32 حرفاً؛ بلا السر يفشل PUT مغلقاً 503)
--    2) تطبيق هذا الترحيل على D1 الحي
--    3) نشر الـWorker
--  التراجع: DROP TABLE telegram_config; DROP TABLE
--  telegram_config_audit; — يحذف الإعداد نهائياً ويحتاج المدير
--  إعادة إدخاله من العميل بعد أي إعادة إنشاء.
--
--  التشغيل: wrangler d1 execute marina-hotel-db --remote \
--             --file=./migrations/0020_telegram_config.sql
-- ═══════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS telegram_config (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  ciphertext TEXT NOT NULL,
  iv TEXT NOT NULL,
  key_version INTEGER NOT NULL DEFAULT 1,
  updated_at INTEGER NOT NULL,
  updated_by TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS telegram_config_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  action TEXT NOT NULL,
  actor_username TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_telegram_config_audit_created
  ON telegram_config_audit(created_at);
