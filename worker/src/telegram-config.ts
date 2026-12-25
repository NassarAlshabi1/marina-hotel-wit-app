// ═══════════════════════════════════════════════════════════════
//  telegram-config.ts — إعداد Telegram المركزي (توكن البوت + Chat ID)
//
//  العقد مع العميلين (Kotlin/Dart):
//    GET    /api/telegram-config  → { configured, botToken?, chatId?,
//                                     updatedAt? }
//    PUT    /api/telegram-config  ← { botToken, chatId }
//                                 → { configured: true, chatId }
//                                   (لا يُعاد التوكن في رد PUT أبداً)
//    DELETE /api/telegram-config  → { configured: false }
//
//  الصلاحيات (قرار المالك 2026-12-25): الجلب لكل مستخدم مصادَق
//  (admin/manager/staff) حتى يُسحب الإعداد مرة واحدة ويعمل تلقائياً
//  على كل جهاز؛ التعديل والحذف admin/manager فقط (staff → 403)،
//  وبلا مصادقة 401 من بوابة index.ts قبل الوصول هنا.
//
//  الأمان:
//  * لا نص صريح في D1 إطلاقاً: الحمولة {botToken, chatId} تُشفَّر
//    AES-GCM-256 بمفتاح مشتق HKDF-SHA256 من سر بيئة مخصص
//    TELEGRAM_CONFIG_ENCRYPTION_SECRET (Cloudflare Secret عبر
//    `wrangler secret put TELEGRAM_CONFIG_ENCRYPTION_SECRET` —
//    لا قيمة في الكود ولا في wrangler.toml). IV عشوائي لكل كتابة،
//    وAAD يربط النص المشفر بهذا الغرض وحده.
//  * غياب السر (أو قصره عن 32 حرفاً) = fail-closed: PUT يرد 503
//    ولا يُخزَّن شيء، وGET على إعداد مخزَّن يرد 503 بدل أي قيمة.
//    الحذف وحده لا يحتاج السر (حذف نص مشفر آمن دائماً) فيبقى
//    ممكناً للمدير حتى عند فقدان السر.
//  * الجدولان telegram_config / telegram_config_audit خارج
//    ENTITY_TABLES عمداً: لا يدخل التوكن المزامنة العامة ولا
//    pull/push/outbox ولا الترحيل الخام ولا /api/stats.
//  * لا قيم في السجلات أو الأخطاء: هذا الملف لا يسجّل شيئاً،
//    والأخطاء ردود عامة بلا صدى للمدخلات، وكل الردود no-store.
//  * تدقيق بلا قيم: كل PUT/DELETE يكتب صفاً في
//    telegram_config_audit (الفعل + اسم/دور المنفّذ + الوقت فقط)
//    في الـbatch الذري نفسه مع الكتابة. قراءات GET لا تُدقَّق
//    (جلب مرة واحدة لكل جهاز — حجم بلا قيمة تدقيقية مقابلة).
//
//  حدّ صريح لا يُدّعى إغلاقه: JWT المزامنة على الأجهزة حساب خدمة
//  مدير مشترك (انظر actor-access.ts)، فبوابة الدور هنا تفرّق بين
//  حسابات JWT (staff بشري مقابل مدير/خدمة) لا بين البشر على
//  الجهاز نفسه — من يملك توكن خدمة المدير يستطيع PUT أيضاً.
//  وبقرار المالك GET متاح لـstaff أصلاً، فالتوكن يصل كل جهاز
//  مصادَق ليُخزَّن محلياً لدى العميل؛ حمايته بعدها مسؤولية العميل.
//  تدوير السر يُبطل فك الإعداد المخزَّن (GET → 503) حتى يعيد
//  المدير PUT بالقيم — لا مسار إعادة تشفير تلقائي هنا.
// ═══════════════════════════════════════════════════════════════

import { isPrivilegedRole } from './access';
import type { AuthContext } from './auth';

/** اسم سر البيئة المطلوب ضبطه عند النشر (الاسم فقط — لا قيمة). */
export const TELEGRAM_CONFIG_SECRET_NAME =
  'TELEGRAM_CONFIG_ENCRYPTION_SECRET';

const MIN_SECRET_LENGTH = 32;
const MAX_BODY_BYTES = 4096;
const MAX_BOT_TOKEN_LENGTH = 128;
const MAX_CHAT_ID_LENGTH = 64;
const KEY_VERSION = 1;
const AAD = 'marina:telegram-config:v1';
const HKDF_SALT = 'marina-telegram-config-v1';
const HKDF_INFO = 'aes-gcm-256';

// شكل توكن بوت Telegram: معرّف رقمي ثم ':' ثم سر أبجدي/رقمي مع
// '-' و'_' (حالياً ~35 حرفاً). تحقق شكلي فقط — لا اتصال بـTelegram
// من الـWorker هنا، فصحة التوكن الفعلية تظهر عند أول إرسال عميل.
const BOT_TOKEN_PATTERN = /^[0-9]{5,16}:[A-Za-z0-9_-]{30,64}$/;
// Chat ID رقمي (قد يكون سالباً للمجموعات/القنوات) أو @username قناة.
const CHAT_ID_PATTERN = /^(-[0-9]{1,19}|[0-9]{1,19}|@[A-Za-z0-9_]{5,32})$/;

export interface TelegramConfigEnv {
  DB: D1Database;
  CORS_ORIGIN?: string;
  TELEGRAM_CONFIG_ENCRYPTION_SECRET?: string;
}

interface StoredRow {
  ciphertext: string;
  iv: string;
  key_version: number;
  updated_at: number;
}

function json(
  data: unknown,
  status: number,
  origin: string | undefined
): Response {
  const headers = new Headers({ 'Content-Type': 'application/json' });
  headers.set('Access-Control-Allow-Origin', origin || '*');
  // رد يحمل سراً (GET) أو يمسّه: لا تخزين وسيط/متصفح إطلاقاً.
  headers.set('Cache-Control', 'no-store');
  headers.set('Pragma', 'no-cache');
  return new Response(JSON.stringify(data), { status, headers });
}

function secretUnavailable(origin: string | undefined): Response {
  return json(
    {
      error: 'Telegram config encryption secret is not configured',
      required_secret: TELEGRAM_CONFIG_SECRET_NAME,
    },
    503,
    origin
  );
}

function storageUnavailable(origin: string | undefined): Response {
  // جدول غائب (ترحيل 0020 لم يُطبَّق) أو عطل D1 أو نص مشفر لا
  // يُفكّ (سر مدوَّر/بيانات تالفة): رد عام واحد بلا تفاصيل SQL
  // وبلا أي قيمة — fail-closed في كل الحالات.
  return json(
    { error: 'Telegram config storage is not available' },
    503,
    origin
  );
}

function usableSecret(env: TelegramConfigEnv): string | null {
  const secret = env.TELEGRAM_CONFIG_ENCRYPTION_SECRET;
  if (typeof secret !== 'string' || secret.length < MIN_SECRET_LENGTH) {
    return null;
  }
  return secret;
}

async function deriveKey(secret: string): Promise<CryptoKey> {
  const material = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    'HKDF',
    false,
    ['deriveKey']
  );
  return crypto.subtle.deriveKey(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt: new TextEncoder().encode(HKDF_SALT) as BufferSource,
      info: new TextEncoder().encode(HKDF_INFO) as BufferSource,
    },
    material,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt']
  );
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

function base64ToBytes(text: string): Uint8Array {
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

async function encryptConfig(
  secret: string,
  botToken: string,
  chatId: string
): Promise<{ ciphertext: string; iv: string }> {
  const key = await deriveKey(secret);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plaintext = new TextEncoder().encode(
    JSON.stringify({ botToken, chatId })
  );
  const cipher = await crypto.subtle.encrypt(
    {
      name: 'AES-GCM',
      iv: iv as BufferSource,
      additionalData: new TextEncoder().encode(AAD) as BufferSource,
    },
    key,
    plaintext as BufferSource
  );
  return {
    ciphertext: bytesToBase64(new Uint8Array(cipher)),
    iv: bytesToBase64(iv),
  };
}

async function decryptConfig(
  secret: string,
  row: StoredRow
): Promise<{ botToken: string; chatId: string } | null> {
  try {
    if (row.key_version !== KEY_VERSION) return null;
    const key = await deriveKey(secret);
    const plain = await crypto.subtle.decrypt(
      {
        name: 'AES-GCM',
        iv: base64ToBytes(row.iv) as BufferSource,
        additionalData: new TextEncoder().encode(AAD) as BufferSource,
      },
      key,
      base64ToBytes(row.ciphertext) as BufferSource
    );
    const parsed = JSON.parse(new TextDecoder().decode(plain)) as {
      botToken?: unknown;
      chatId?: unknown;
    };
    if (
      typeof parsed.botToken !== 'string' ||
      typeof parsed.chatId !== 'string'
    ) {
      return null;
    }
    return { botToken: parsed.botToken, chatId: parsed.chatId };
  } catch {
    // سر خاطئ/مدوَّر أو بيانات تالفة — بلا تفاصيل وبلا قيم.
    return null;
  }
}

type Validation =
  | { ok: true; botToken: string; chatId: string }
  | { ok: false; error: string };

function validatePutBody(body: unknown): Validation {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return { ok: false, error: 'JSON object body is required' };
  }
  const { botToken, chatId } = body as Record<string, unknown>;

  if (typeof botToken !== 'string' || botToken.trim().length === 0) {
    return { ok: false, error: 'botToken is required' };
  }
  const token = botToken.trim();
  if (
    token.length > MAX_BOT_TOKEN_LENGTH ||
    !BOT_TOKEN_PATTERN.test(token)
  ) {
    return { ok: false, error: 'botToken has an invalid format' };
  }

  // chatId يصل نصاً أو رقماً من العميلين؛ يُطبَّع نصاً دائماً حتى
  // لا تضيع دقة معرّفات القنوات الطويلة في أعداد JS.
  const chat =
    typeof chatId === 'number' && Number.isSafeInteger(chatId)
      ? String(chatId)
      : typeof chatId === 'string'
        ? chatId.trim()
        : '';
  if (chat.length === 0) {
    return { ok: false, error: 'chatId is required' };
  }
  if (chat.length > MAX_CHAT_ID_LENGTH || !CHAT_ID_PATTERN.test(chat)) {
    return { ok: false, error: 'chatId has an invalid format' };
  }

  return { ok: true, botToken: token, chatId: chat };
}

async function handleGet(
  env: TelegramConfigEnv,
  origin: string | undefined
): Promise<Response> {
  let row: StoredRow | null;
  try {
    row = await env.DB.prepare(
      'SELECT ciphertext, iv, key_version, updated_at ' +
        'FROM telegram_config WHERE id = 1'
    ).first<StoredRow>();
  } catch {
    return storageUnavailable(origin);
  }
  if (!row) {
    // غير مُهيأ بعد — حقيقة آمنة حتى قبل ضبط السر/الترحيل جزئياً،
    // فيعرف العميل أن لا شيء يُسحب دون ادعاء عطل.
    return json({ configured: false }, 200, origin);
  }
  const secret = usableSecret(env);
  if (!secret) return secretUnavailable(origin);
  const config = await decryptConfig(secret, row);
  if (!config) return storageUnavailable(origin);
  return json(
    {
      configured: true,
      botToken: config.botToken,
      chatId: config.chatId,
      updatedAt: row.updated_at,
    },
    200,
    origin
  );
}

async function handlePut(
  request: Request,
  env: TelegramConfigEnv,
  ctx: AuthContext,
  origin: string | undefined
): Promise<Response> {
  const declaredLength = Number(request.headers.get('Content-Length'));
  if (Number.isFinite(declaredLength) && declaredLength > MAX_BODY_BYTES) {
    return json({ error: 'Request body too large' }, 413, origin);
  }
  let raw: string;
  try {
    raw = await request.text();
  } catch {
    return json({ error: 'Invalid request body' }, 400, origin);
  }
  if (new TextEncoder().encode(raw).length > MAX_BODY_BYTES) {
    return json({ error: 'Request body too large' }, 413, origin);
  }
  let body: unknown;
  try {
    body = JSON.parse(raw) as unknown;
  } catch {
    // رسالة عامة: خطأ تحليل JSON قد يحمل مقتطفاً من الجسم.
    return json({ error: 'Invalid JSON body' }, 400, origin);
  }
  const validation = validatePutBody(body);
  if (!validation.ok) {
    return json({ error: validation.error }, 400, origin);
  }

  // fail-closed: بلا سر صالح لا تشفير ولا تخزين — ولا سقوط لأي
  // نص صريح أو سر بديل (JWT_SECRET وغيره لا يُستخدم هنا أبداً).
  const secret = usableSecret(env);
  if (!secret) return secretUnavailable(origin);

  const encrypted = await encryptConfig(
    secret,
    validation.botToken,
    validation.chatId
  );
  const now = Math.floor(Date.now() / 1000);
  try {
    await env.DB.batch([
      env.DB.prepare(
        'INSERT INTO telegram_config ' +
          '(id, ciphertext, iv, key_version, updated_at, updated_by) ' +
          'VALUES (1, ?, ?, ?, ?, ?) ' +
          'ON CONFLICT(id) DO UPDATE SET ciphertext = excluded.ciphertext, ' +
          'iv = excluded.iv, key_version = excluded.key_version, ' +
          'updated_at = excluded.updated_at, updated_by = excluded.updated_by'
      ).bind(
        encrypted.ciphertext,
        encrypted.iv,
        KEY_VERSION,
        now,
        ctx.username
      ),
      env.DB.prepare(
        'INSERT INTO telegram_config_audit ' +
          '(action, actor_username, actor_role, created_at) VALUES (?, ?, ?, ?)'
      ).bind('put', ctx.username, ctx.role, now),
    ]);
  } catch {
    return storageUnavailable(origin);
  }
  // لا صدى للتوكن في رد الكتابة — العميل يملكه أصلاً.
  return json(
    { configured: true, chatId: validation.chatId, updatedAt: now },
    200,
    origin
  );
}

async function handleDelete(
  env: TelegramConfigEnv,
  ctx: AuthContext,
  origin: string | undefined
): Promise<Response> {
  const now = Math.floor(Date.now() / 1000);
  try {
    await env.DB.batch([
      env.DB.prepare('DELETE FROM telegram_config WHERE id = 1'),
      env.DB.prepare(
        'INSERT INTO telegram_config_audit ' +
          '(action, actor_username, actor_role, created_at) VALUES (?, ?, ?, ?)'
      ).bind('delete', ctx.username, ctx.role, now),
    ]);
  } catch {
    return storageUnavailable(origin);
  }
  return json({ configured: false }, 200, origin);
}

/**
 * نقطة /api/telegram-config. المصادقة نفسها بوابة index.ts (401
 * قبل الوصول)؛ فحص ctx هنا دفاع ثانٍ لو استُدعي المعالج مباشرة.
 * GET لكل دور مصادَق، وPUT/DELETE لمدير/مشرف فقط — تُفحص البوابة
 * قبل قراءة الجسم أو حالة السر حتى لا يتسرب شيء لـstaff.
 */
export async function handleTelegramConfigRequest(
  request: Request,
  env: TelegramConfigEnv,
  ctx: AuthContext | null
): Promise<Response> {
  const origin = env.CORS_ORIGIN;
  if (!ctx) {
    return json({ error: 'Authentication required' }, 401, origin);
  }
  switch (request.method) {
    case 'GET':
      return handleGet(env, origin);
    case 'PUT':
      if (!isPrivilegedRole(ctx.role)) {
        return json(
          { error: 'Manager or admin role required' },
          403,
          origin
        );
      }
      return handlePut(request, env, ctx, origin);
    case 'DELETE':
      if (!isPrivilegedRole(ctx.role)) {
        return json(
          { error: 'Manager or admin role required' },
          403,
          origin
        );
      }
      return handleDelete(env, ctx, origin);
    default:
      return json({ error: 'Method not allowed' }, 405, origin);
  }
}
