// ═══════════════════════════════════════════════════════════════
//  index.ts — Cloudflare Worker Main Entry
//  Router + Rate Limiting + CORS + Auth Middleware
// ═══════════════════════════════════════════════════════════════

import { Database, ALL_TABLE_NAMES } from './database';
import { authMiddleware, credentialsFingerprint, handleLogin, hashPassword, resolveExpiryHours, signToken } from './auth';
import { handlePull, handlePush, handleRecord, handleSyncLog, handleConflicts, handleMigrate, setSyncCorsOrigin } from './sync';
import { canUsePrivilegedEndpoint, isPrivilegedRole, isTestDeviceIdentity } from './access';
import { SyncLockDO, type RealtimeMessage } from './sync-lock';
import { RealtimeHubDO } from './realtime-hub';
import { handleAiRequest } from './ai';
import { handleScheduledCleanup } from './maintenance';
import { handleFinanceRequest } from './finance-routes';
import { handleTelegramConfigRequest } from './telegram-config';

// ─── Environment bindings ─────────────────────────────────────

export { SyncLockDO, RealtimeHubDO };

export interface Env {
  DB: D1Database;
  AI: Ai;
  SYNC_LOCK: DurableObjectNamespace;
  REALTIME_HUB: DurableObjectNamespace;
  JWT_SECRET: string;
  JWT_EXPIRY_HOURS: string;
  RATE_LIMIT_WINDOW: string;
  RATE_LIMIT_MAX: string;
  CORS_ORIGIN: string;
  // ✅ (2026-09-20) مسار REST الاحتياطي لمساعد AI: الربط [AI] المُنشر
  // يفشل في الإنتاج، فالتصنيف يسقط إلى REST بنفس الطراز عند توفر السر.
  // AI_TOKEN = سر Cloudflare (cfut_…، عبر `wrangler secret put AI_TOKEN`)
  // وCLOUDFLARE_ACCOUNT_ID = var عام في wrangler.toml (ليس سراً).
  AI_TOKEN?: string;
  CLOUDFLARE_ACCOUNT_ID?: string;
  // ✅ (2026-09-24) تنظيف idempotency_log اليومي (scheduled → maintenance.ts):
  // أيام الاحتفاظ (افتراضي 30) وحجم دفعة الحذف (افتراضي 500، سقف صلب 500).
  IDEMPOTENCY_RETENTION_DAYS?: string;
  IDEMPOTENCY_CLEANUP_BATCH?: string;
  // ✅ (2026-09-28) سر جسر pages.dev (wrangler secret put RELAY_SECRET):
  // يوقّع طلبات marina-hotel-api-relay.pages.dev ليُقبل منها هوية
  // العميل الحقيقية (x-mh-client-ip / x-mh-client-country) رغم اقتطاع
  // Cloudflare لترويسات CF-* في الـsubrequest. اختياري — غيابه يعني
  // تجاهل ترويسات الجسر كلياً (السلوك السابق).
  RELAY_SECRET?: string;
  // ✅ (2026-12-25) سر تشفير إعداد Telegram المركزي
  // (wrangler secret put TELEGRAM_CONFIG_ENCRYPTION_SECRET، قيمة
  // عشوائية ≥ 32 حرفاً): مفتاح AES-GCM مشتق منه HKDF في
  // telegram-config.ts. اختياري في النوع لأن غيابه حالة تشغيلية
  // متوقعة قبل الضبط — المعالج يفشل مغلقاً 503 ولا يخزّن شيئاً.
  TELEGRAM_CONFIG_ENCRYPTION_SECRET?: string;
}

// ─── Realtime Broadcast Adapter (plan phase 3) ────────────────
// Forwards change events to the RealtimeHubDO WebSocket hub so connected
// devices pull deltas immediately. Best-effort by contract: every error
// is swallowed here — realtime is an optimization, never a correctness
// guarantee (auto-sync + delta cursor still converge all devices).
// ✅ (2026-09-17) Targets the dedicated hibernation hub — sessions survive
// deploys, so a push right after `wrangler deploy` still reaches devices.
function realtimeBroadcaster(
  env: Env,
  requestId?: string
): (msg: RealtimeMessage) => Promise<void> {
  return async (msg: RealtimeMessage) => {
    try {
      const hubId = env.REALTIME_HUB.idFromName('global');
      const stub = env.REALTIME_HUB.get(hubId);
      await stub.fetch(
        new Request('https://do.internal/broadcast', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(msg),
        })
      );
    } catch (err) {
      // ✅ (2026-12-26) حدث منظم بحقل event كي يُعدّ ويُنبَّه عليه في
      // Workers Logs — كان نصاً حراً لا يُبحث عنه بدقة. السلوك نفسه:
      // فشل البث غير قاتل والمزامنة الدلتا تُكمل التقارب.
      console.error(
        JSON.stringify({
          event: 'realtime_broadcast_failed',
          request_id: requestId ?? null,
          error: err instanceof Error ? err.message : String(err),
        })
      );
    }
  };
}

// ─── Rate Limiting ────────────────────────────────────────────

async function checkRateLimit(
  db: Database,
  clientId: string,
  window: number,
  maxRequests: number,
  requestId?: string,
  failClosed = false,
): Promise<{ allowed: boolean; remaining: number; resetAt: number }> {
  const now = Date.now();
  const windowStart = Math.floor(now / (window * 1000)) * (window * 1000);
  const resetAt = windowStart + window * 1000;

  try {
    // Use D1 for rate limiting (no daily write limit, unlike KV)
    // INSERT … ON CONFLICT(client_id, window_start) DO UPDATE
    // atomically increments the counter (never REPLACE: that would
    // delete+reinsert the row instead of updating it in place)
    const result = await db.raw.prepare(
      'INSERT INTO rate_limits (client_id, window_start, count) VALUES (?, ?, 1) ' +
      'ON CONFLICT (client_id, window_start) DO UPDATE SET count = count + 1 ' +
      'RETURNING count'
    ).bind(clientId, windowStart).first<{ count: number }>();

    const current = result?.count ?? 1;
    const allowed = current <= maxRequests;
    const remaining = Math.max(0, maxRequests - current);

    // Clean up old windows periodically (1% chance per request)
    if (Math.random() < 0.01) {
      const cutoff = now - (window * 1000 * 2); // keep last 2 windows
      await db.raw.prepare('DELETE FROM rate_limits WHERE window_start < ?')
        .bind(cutoff).run();
    }

    return { allowed, remaining, resetAt };
  } catch (err) {
    // If D1 fails, allow the request (fail-open for availability).
    // ✅ (2026-12-26) حدث منظم: الـfail-open يعني أن حماية المعدل
    // (ومنها دلو login ضد brute-force) متوقفة مؤقتاً — يجب أن يكون
    // قابلاً للعدّ والتنبيه في Workers Logs لا نصاً حراً يضيع.
    // السلوك نفسه تماماً: السماح حفاظاً على التوفر.
    console.warn(
      JSON.stringify({
        event: 'rate_limit_fail_open',
        request_id: requestId ?? null,
        error: err instanceof Error ? err.message : String(err),
      })
    );
    // دلو تسجيل الدخول يفشل مغلقًا: عطل D1 لا يعطّل حماية brute-force.
    if (failClosed) {
      console.warn(JSON.stringify({ event: 'rate_limit_fail_closed', request_id: requestId ?? null }));
      return { allowed: false, remaining: 0, resetAt: now + window * 1000 };
    }
    return { allowed: true, remaining: maxRequests, resetAt: now + window * 1000 };
  }
}

// ─── Trusted relay identity (pages.dev bridge) ────────────
// ✅ (2026-09-28) جسر marina-hotel-api-relay.pages.dev (حل حجب
// workers.dev في اليمن بلا شراء دومين): داخل subrequest تقتطع
// Cloudflare ترويسات CF-* فيرى الـ Worker عنوان خروج الجسر لكل
// العملاء — مثبت بـwrangler tail (client_id = 2a06:98c0:…). الجسر
// يعيد الهوية الحقيقية تحت x-mh-client-ip/x-mh-client-country ويوقّع
// الطلب بـx-mh-relay-key = RELAY_SECRET. القبول مشروط بمطابقة السر
// (مقارنة زمن-ثابت) — لا انتحال هوية من المتصلين المباشرين بـ
// workers.dev ولا من عبر الجسر، وتحديد المعدل يبقى لكل عميل حقيقي.
function secureCompare(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  const subtleExt = (
    globalThis as unknown as { crypto?: Crypto }
  ).crypto?.subtle as SubtleCrypto & {
    timingSafeEqual?: (a: ArrayBuffer, b: ArrayBuffer) => boolean;
  };
  if (typeof subtleExt?.timingSafeEqual === 'function') {
    try {
      const enc = new TextEncoder();
      return subtleExt.timingSafeEqual(
        enc.encode(a).buffer as ArrayBuffer,
        enc.encode(b).buffer as ArrayBuffer,
      );
    } catch {
      return false;
    }
  }
  // Fallback: XOR تراكمي — الطول متساوٍ مسبقاً فلا تسريب طول.
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// Cloudflare adds the request country through request.cf at the edge.
// ✅ P2 (2026-09-24) اليمن لم يعد معفياً من تحديد المعدل — الإعفاء الكامل
// كان يعطّل الحماية كلها. الآن حزمة اليمن أعلى من الحزمة العامة (سماحية
// لظروف الاتصال) لكنها ليست غير محدودة:
//   global: RATE_LIMIT_MAX (افتراضي 1000)/window
//   Yemen:  RATE_LIMIT_MAX * RATE_LIMIT_YEMEN_MULTIPLIER (افتراضي 3)
//   login:  20/window لكل الجنسيات — حماية brute-force بلا استثناء.
const RATE_LIMIT_YEMEN_MULTIPLIER = 3;
const LOGIN_RATE_LIMIT_MAX = 20;

function isYemenRequest(request: Request): boolean {
  const country = (request as Request & { cf?: { country?: string } }).cf?.country;
  return country?.toUpperCase() === 'YE';
}

// ─── CORS Headers ─────────────────────────────────────────────

function corsHeaders(origin: string): Headers {
  const headers = new Headers();
  headers.set('Access-Control-Allow-Origin', origin || '*');
  headers.set('Access-Control-Allow-Methods', 'GET, POST, PUT, DELETE, OPTIONS');
  headers.set(
    'Access-Control-Allow-Headers',
    'Authorization, Content-Type, X-Device-Id'
  );
  headers.set('Access-Control-Max-Age', '86400');
  // ✅ (2026-12-26) عميل متصفح لا يقرأ X-Request-Id من الرد بلا كشف
  // صريح — بدونه يضيع معرّف الارتباط عند أول بلاغ من واجهة ويب.
  headers.set('Access-Control-Expose-Headers', 'X-Request-Id');
  return headers;
}

// ─── JSON Response ────────────────────────────────────────────

function json(data: unknown, status: number = 200, env?: Env): Response {
  const headers = new Headers({ 'Content-Type': 'application/json' });
  if (env) {
    const cors = corsHeaders(env.CORS_ORIGIN);
    cors.forEach((val, key) => headers.set(key, val));
  }
  return new Response(JSON.stringify(data), { status, headers });
}

// ─── Logging + request correlation ────────────────────────────

// ✅ (2026-12-26) معرّف ارتباط لكل طلب (Production Readiness:
// observability): سطر السجل والرد والأحداث المنظمة تحمل الرقم
// نفسه، فيستطيع المشغّل تتبّع طلب واحد من بلاغ جهاز إلى سطره في
// Workers Logs. المصدر الأول cf-ray الذي تضعه Cloudflare على الحافة
// (يربط سجل الـWorker بسجل الحافة)؛ لا يُقبل إلا بصيغة آمنة ضيقة
// حتى لا يتحول إلى حقن سجلات، وغيابه/فساده → UUID جديد. لا يُقبل
// معرّف من العميل نفسه — انتحاله يكسر قيمة التتبع.
const REQUEST_ID_SAFE = /^[A-Za-z0-9-]{8,64}$/;

function resolveRequestId(request: Request): string {
  const ray = request.headers.get('cf-ray');
  if (ray && REQUEST_ID_SAFE.test(ray)) return ray;
  return crypto.randomUUID();
}

function logRequest(
  method: string,
  path: string,
  status: number,
  durationMs: number,
  clientId: string,
  requestId?: string
): void {
  const timestamp = new Date().toISOString();
  console.log(
    JSON.stringify({
      timestamp,
      request_id: requestId ?? null,
      method,
      path,
      status,
      duration_ms: durationMs,
      client_id: clientId,
    })
  );
}

// ✅ (2026-12-26) ترويسات أمان/تخزين موحدة على كل رد (Production
// Readiness: security): ردود هذا الـWorker كلها JSON حساسة (توكنات
// دخول، بيانات مزامنة ومالية، توكنات FCM) ولم يكن يحمل no-store
// إلا /api/telegram-config — وسيط أو متصفح قد يخزّن البقية.
// no-store لا يُفرض فوق قيمة قائمة (احترام أي معالج يضبطها بنفسه)،
// وnosniff يمنع تخمين نوع المحتوى. إضافي بحت: العملاء يتجاهلون
// الترويسات الزائدة، ولا يمسّ جسم الرد ولا عقد المزامنة.
// رد ترقية WebSocket (101) لا يُعاد بناؤه — ترويساته نهائية من الـDO.
function decorateResponse(response: Response, requestId: string): Response {
  if (response.status === 101) return response;
  const headers = new Headers(response.headers);
  headers.set('X-Request-Id', requestId);
  headers.set('X-Content-Type-Options', 'nosniff');
  if (!headers.has('Cache-Control')) {
    headers.set('Cache-Control', 'no-store');
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

// ─── Health: فحص D1 خفيف مخزّن ────────────────────────────────
// ✅ (2026-12-23) /health كان سطحياً (حياة Worker فقط) فيعلن «ok»
// وD1 مقطوعة. الآن SELECT 1 حقيقي بمهلة 2 ثانية، لكن النقطة بلا
// مصادقة وبلا تحديد معدل، فالنتيجة تُخزَّن 10 ثوانٍ في العزل
// والفحوص المتزامنة تتشارك وعداً واحداً — سقف ضربات D1 من هذه
// النقطة فحص واحد كل 10 ثوانٍ لكل عزل مهما كثر الطارقون.
const HEALTH_D1_CACHE_MS = 10_000;
const HEALTH_D1_TIMEOUT_MS = 2_000;
let healthD1Cache: { at: number; ok: boolean; latencyMs: number } | null = null;
let healthD1InFlight: Promise<{ ok: boolean; latencyMs: number }> | null = null;

/** للاختبارات فقط: تصفير كاش /health حتى يُختبر مسار 503 المتدهور
 *  والاسترداد منه دون انتظار نافذة الـ10 ثوانٍ. لا أثر إنتاجياً. */
export function resetHealthD1CacheForTests(): void {
  healthD1Cache = null;
  healthD1InFlight = null;
}

async function checkD1Health(env: Env): Promise<{ ok: boolean; latencyMs: number }> {
  const now = Date.now();
  if (healthD1Cache && now - healthD1Cache.at < HEALTH_D1_CACHE_MS) {
    return healthD1Cache;
  }
  if (!healthD1InFlight) {
    healthD1InFlight = (async () => {
      const started = Date.now();
      try {
        await Promise.race([
          env.DB.prepare('SELECT 1 AS ok').first<{ ok: number }>(),
          new Promise<never>((_resolve, reject) =>
            setTimeout(
              () => reject(new Error('D1 health check timed out')),
              HEALTH_D1_TIMEOUT_MS
            )
          ),
        ]);
        return { ok: true, latencyMs: Date.now() - started };
      } catch (err) {
        // الخام للسجل فقط — الرد يحمل d1:'unreachable' بلا تفاصيل.
        // ✅ (2026-12-25) سجل منظم بحقل event (كأحداث cron) حتى
        // يُعدّ تدهور health ويُبحث عنه ويُبنى عليه تنبيه لاحقاً في
        // Workers Logs؛ الكاش أعلاه يسقّفه بمرة كل 10 ثوانٍ لكل عزل.
        console.error(
          JSON.stringify({
            event: 'health_d1_unreachable',
            error: err instanceof Error ? err.message : String(err),
          })
        );
        return { ok: false, latencyMs: Date.now() - started };
      }
    })()
      .then((result) => {
        healthD1Cache = { at: Date.now(), ...result };
        return result;
      })
      .finally(() => {
        healthD1InFlight = null;
      });
  }
  return healthD1InFlight;
}

// ─── Main Worker ──────────────────────────────────────────────

async function handleRequest(request: Request, env: Env, requestId: string): Promise<Response> {
  const startTime = Date.now();
  // ✅ P2: مصدر CORS واحد — دوال sync كانت ترسل '*' دائماً بينما بقية
  // الردود تستخدم env.CORS_ORIGIN. القيمة ثابتة لكل deployment فلا تعارض
  // بين الطلبات المتزامنة داخل نفس العزل.
  setSyncCorsOrigin(env.CORS_ORIGIN);
  const url = new URL(request.url);
    const path = url.pathname;
    const method = request.method;

    // ─── CORS Preflight ──────────────────────────────────────
    if (method === 'OPTIONS') {
      return new Response(null, { headers: corsHeaders(env.CORS_ORIGIN) });
    }

    // ─── Health check (no auth) ──────────────────────────────
    // ✅ (2026-12-23) يشمل D1 الآن (checkD1Health المخزّن أعلاه):
    // status:'ok' + d1:'ok' عند سلامة المسار كله، و503
    // status:'degraded' + d1:'unreachable' عند قطع D1 — 503 ليست
    // من حالات تدوير النطاق في العميل (403/404/520-530) فلا churn
    // failover على عطل D1 مشترك بين النطاقين أصلاً. الحقول القديمة
    // (status/timestamp/version) كما هي لعملاء قائمين.
    if (path === '/health' || path === '/') {
      const d1 = await checkD1Health(env);
      return json(
        {
          status: d1.ok ? 'ok' : 'degraded',
          d1: d1.ok ? 'ok' : 'unreachable',
          d1_latency_ms: d1.latencyMs,
          timestamp: Date.now(),
          version: '1.0.0',
        },
        d1.ok ? 200 : 503,
        env
      );
    }

    // ─── Ping endpoint for network speed measurement (no auth, no rate limit) ──
    // Returns a ~1KB payload so the client can measure download speed.
    // Used by CloudflareMigrationService to adjust batch size dynamically.
    // Excluded from rate limiting because it's a single lightweight request
    // that runs once before migration starts.
    if (path === '/api/ping') {
      const payload = {
        status: 'ok',
        timestamp: Date.now(),
        server_time: Math.floor(Date.now() / 1000),
        // 1KB of padding for speed measurement
        padding: 'x'.repeat(1024),
      };
      return json(payload, 200, env);
    }

    // ─── Extract client ID for rate limiting ─────────────────
    // ✅ (2026-09-28) هوية موثوقة عبر جسر pages.dev (انظر secureCompare
    // أعلاه): بلا سر مطابق تبقى ترويسات x-mh-* مهملة تماماً.
    const relaySecret = env.RELAY_SECRET ?? '';
    const relayKey = request.headers.get('x-mh-relay-key') ?? '';
    const relayIp = request.headers.get('x-mh-client-ip');
    const relayCountry = request.headers.get('x-mh-client-country');
    const trustedRelay =
      relaySecret !== '' && relayIp !== null && secureCompare(relayKey, relaySecret);
    const clientIp = trustedRelay
      ? relayIp!
      : request.headers.get('CF-Connecting-IP') || 'unknown';
    const rateLimitWindow = parseInt(env.RATE_LIMIT_WINDOW, 10) || 60;
    const rateLimitMax = parseInt(env.RATE_LIMIT_MAX, 10) || 1000;
    // عبر الجسر يعكس cf.country البيئة الداخلية لا العميل — بلد العميل
    // الحقيقي يصل في x-mh-client-country (مضاعف اليمن 3× يبقى منصفاً).
    const isYemen = trustedRelay
      ? (relayCountry ?? '').toUpperCase() === 'YE'
      : isYemenRequest(request);

    // ─── Rate limit check (D1-based, no KV daily limit) ─────
    // ✅ P2: اليمن حزمة أعلى (مضاعف) وليست إعفاءً — الحماية فعالة للجميع.
    const rateDb = new Database(env.DB);
    const effectiveMax = isYemen
      ? rateLimitMax * RATE_LIMIT_YEMEN_MULTIPLIER
      : rateLimitMax;
    const rateResult = await checkRateLimit(rateDb, clientIp, rateLimitWindow, effectiveMax, requestId);
    if (!rateResult.allowed) {
      logRequest(method, path, 429, Date.now() - startTime, clientIp, requestId);
      // ✅ Add Retry-After header (seconds) for proper HTTP 429 semantics.
      // Client should respect this header and not retry before it elapses.
      const retryAfterSec = Math.ceil((rateResult.resetAt - Date.now()) / 1000);
      const headers = new Headers({ 'Content-Type': 'application/json' });
      const cors = corsHeaders(env.CORS_ORIGIN);
      cors.forEach((val: string, key: string) => headers.set(key, val));
      headers.set('Retry-After', String(Math.max(1, retryAfterSec)));
      return new Response(
        // ✅ P2: retry_after الآن بالثواني (عدد نسبي) متطابقاً مع هيدر
        // Retry-After — كان epoch-ms وبعض العملاء تفسّره خطأً.
        JSON.stringify({ error: 'Rate limit exceeded', retry_after: Math.max(1, retryAfterSec) }),
        { status: 429, headers }
      );
    }

    // ─── Auth endpoint (no token needed) ─────────────────────
    if (path === '/api/auth/login' && method === 'POST') {
      // ✅ Dedicated brute-force bucket per IP — far stricter than the
      // global limit (LOGIN_RATE_LIMIT_MAX attempts/window) so password
      // guessing is not drowned in the global budget.
      // ✅ P2: الحماية تشمل اليمن أيضاً — brute-force لا جنسية له.
      const loginLimit = await checkRateLimit(
        new Database(env.DB),
        `login:${clientIp}`,
        rateLimitWindow,
        LOGIN_RATE_LIMIT_MAX,
        requestId,
        true
      );
      if (!loginLimit.allowed) {
        logRequest(method, path, 429, Date.now() - startTime, clientIp, requestId);
        const retryAfterSec = Math.ceil((loginLimit.resetAt - Date.now()) / 1000);
        const headers = new Headers({ 'Content-Type': 'application/json' });
        const cors = corsHeaders(env.CORS_ORIGIN);
        cors.forEach((val: string, key: string) => headers.set(key, val));
        headers.set('Retry-After', String(Math.max(1, retryAfterSec)));
        return new Response(
          JSON.stringify({ error: 'Too many login attempts', retry_after: Math.max(1, retryAfterSec) }),
          { status: 429, headers }
        );
      }

      const db = new Database(env.DB);
      const response = await handleLogin(
        request,
        db,
        env.JWT_SECRET,
        resolveExpiryHours(env.JWT_EXPIRY_HOURS)
      );
      // Add CORS headers
      const corsHeaders_ = corsHeaders(env.CORS_ORIGIN);
      const newResponse = new Response(response.body, {
        status: response.status,
        headers: response.headers,
      });
      corsHeaders_.forEach((val, key) => newResponse.headers.set(key, val));
      logRequest(method, path, newResponse.status, Date.now() - startTime, clientIp, requestId);
      return newResponse;
    }

    // ─── Auth: Register (admin only — first user bootstrap) ──
    if (path === '/api/auth/register' && method === 'POST') {
      const db = new Database(env.DB);
      try {
        // Bootstrap is allowed only while the database has no active users.
        // After that, only an authenticated admin may create another account.
        const activeUsers = await db.countActiveUsers();
        if (activeUsers > 0) {
          const authResult = await authMiddleware(request, { JWT_SECRET: env.JWT_SECRET, DB: env.DB });
          if (!authResult.authenticated) {
            return json({ error: 'Admin authentication required' }, 401, env);
          }
          if (authResult.context?.role !== 'admin') {
            return json({ error: 'Admin role required' }, 403, env);
          }
        }

        const body = await request.json() as { username?: string; password?: string; role?: string };
        const username = body.username?.trim();
        const password = body.password;
        const role = body.role || 'staff';

        if (!username || !password) {
          return json({ error: 'Username and password required' }, 400, env);
        }
        if (!['admin', 'manager', 'staff'].includes(role)) {
          return json({ error: 'Invalid role' }, 400, env);
        }
        // ✅ (2026-09-30) Credential policy — the endpoint previously
        // accepted ANY non-empty password (even 1 char) and unbounded
        // usernames. Applies to bootstrap AND admin-created accounts;
        // existing stored hashes are unaffected (policy is create-time
        // only — no forced rotation, no login-side minimum).
        if (username.length > 64) {
          return json({ error: 'Username too long (max 64 characters)' }, 400, env);
        }
        if (password.length < 8) {
          return json({ error: 'Password too short (min 8 characters)' }, 400, env);
        }
        if (password.length > 256) {
          return json({ error: 'Password too long (max 256 characters)' }, 400, env);
        }

        const hash = await hashPassword(password);
        const userId = await db.createUser(username, hash, role);

        const token = await signToken(
          { sub: userId, username, role, cred: await credentialsFingerprint(hash) },
          env.JWT_SECRET,
          resolveExpiryHours(env.JWT_EXPIRY_HOURS)
        );

        return json(
          { token, user: { id: userId, username, role } },
          201,
          env,
        );
      } catch (err) {
        const msg = String(err);
        // Duplicate username (UNIQUE constraint on users.username) → 409
        if (msg.includes('UNIQUE') && msg.includes('users.username')) {
          return json({ error: 'Username already exists' }, 409, env);
        }
        // ✅ (2026-12-23) الخطأ الخام (SQL) للسجل الخادمي فقط — الرد عام.
        console.error('[AUTH/REGISTER] Error:', err);
        return json({ error: 'Registration failed' }, 500, env);
      }
    }

    // ─── Auth middleware for all other /api/ routes ──────────
    if (path.startsWith('/api/')) {
      const authResult = await authMiddleware(request, { JWT_SECRET: env.JWT_SECRET, DB: env.DB });

      if (!authResult.authenticated) {
        logRequest(method, path, 401, Date.now() - startTime, clientIp, requestId);
        return json({ error: authResult.error }, 401, env);
      }

      const ctx = authResult.context!;
      const db = new Database(env.DB);

      // ─── Natural-language hotel assistant ───────────────────
      // Workers AI classifies intent; this Worker owns the allow-listed SQL.
      // Writes always require a second request with confirm=true.
      if (path === '/api/ai/query' && method === 'POST') {
        const response = await handleAiRequest(request, env, ctx.role);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── D1 Health Probe ────────────────────────────────
      // ✅ (2026-09-17) طلب المستخدم: «عند فتح التطبيق يفترض يفحص تلقائيا
      // الاتصال مع cloudflare worker d1». /health يثبت حياة الـ Worker فقط
      // (بلا D1) — هذه النقطة تكمل المسار: شبكة → worker → مصادقة → D1
      // عبر أبسط استعلام ممكن (SELECT 1) مع قياس زمن الاستجابة خادمياً.
      // محمية بالمصادقة (تمر من بوابة 401 أعلاه) وخاضعة لتحديد المعدل
      // العام مثل بقية /api/* — استدعاء واحد عند كل فتح تطبيق لا يُذكر.
      if (path === '/api/health/d1' && method === 'GET') {
        const d1Start = Date.now();
        try {
          await db.raw.prepare('SELECT 1 AS ok').first<{ ok: number }>();
          // قدرة expense_kind (عقد docs/expense-kind-contract.md): العميل
          // لا يرسل مصروفاً مصنّفاً حتى يعلن Worker أن ترحيل 0015 مطبّق
          // فعلاً في D1 المربوطة — غياب الإعلان كان يحبس كل دفعة فيها
          // مصروف مصنّف رغم وجود العمود. يُفحص العمود نفسه لا يُفترض.
          const expenseKindColumn = await db.raw
            .prepare(
              "SELECT name FROM pragma_table_info('expenses') WHERE name = 'expense_kind'"
            )
            .first<{ name: string }>();
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json(
            {
              status: 'ok',
              d1: 'ok',
              expense_kind: expenseKindColumn != null,
              latency_ms: Date.now() - d1Start,
              server_time: Math.floor(Date.now() / 1000),
              timestamp: Date.now(),
            },
            200,
            env
          );
        } catch (err) {
          console.error('[HEALTH/D1] Error:', err);
          logRequest(method, path, 503, Date.now() - startTime, clientIp, requestId);
          return json(
            { status: 'error', d1: 'unreachable' },
            503,
            env
          );
        }
      }

      // ─── Sync Pull ──────────────────────────────────────
      if (path === '/api/sync/pull' && method === 'GET') {
        const response = await handlePull(request, db, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Sync Record (settlement fetch by UUID, بند 9) ──
      if (path === '/api/sync/record' && method === 'GET') {
        const response = await handleRecord(request, db, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Sync Push ──────────────────────────────────────
      if (path === '/api/sync/push' && method === 'POST') {
        const response = await handlePush(request, db, ctx, realtimeBroadcaster(env, requestId));
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Migration (raw SQL batch insert) ───────────────
      // Fast path for one-time migration: client sends gzipped SQL
      // INSERT statements, Worker executes them via D1 exec().
      // ~10x faster than /api/sync/push for bulk migration.
      if (path === '/api/sync/migrate' && method === 'POST') {
        const response = await handleMigrate(request, db, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── P2 (2026-09-24) بوابات الأدوار للنقاط الإدارية/المراقبة ───
      // /api/stats و/api/sync/log و/api/sync/conflicts معلومات تشغيلية
      // حساسة (أحجام الجداول وسجل التزامن والتعارضات) — admin/manager فقط.
      // ✅ عزل الأدوار (2026-12-18 بند 4): pull/push/record بمصفوفة
      // دور×كيان داخل sync.ts/access.ts، وmigrate/tokens لمدير/مشرف.
      const privileged = isPrivilegedRole(ctx.role);

      if ((path === '/api/stats' || path === '/api/sync/log' || path === '/api/sync/conflicts') && !privileged) {
        logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
        return json({ error: 'Manager or admin role required' }, 403, env);
      }

      // ─── Admin-only maintenance: normalize timestamps ─────────
      // ✅ P1: الصيانة انتقلت من GET /api/sync/pull?normalize_timestamps=1
      // (كتابة داخل GET) إلى endpoint إداري مخصص. معامل الـ GET يبقى
      // متوافقاً لـ admin/manager (انظر handlePull) فلا يتكسر العميل الحالي.
      if (path === '/api/admin/sync/normalize-timestamps' && method === 'POST') {
        if (ctx.role !== 'admin') {
          logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
          return json({ error: 'Admin role required' }, 403, env);
        }
        try {
          const result = await db.normalizeTimestamps(500);
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({ success: true, ...result, server_time: Math.floor(Date.now() / 1000) }, 200, env);
        } catch (err) {
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[ADMIN/NORMALIZE] Error:', err);
          return json({ error: 'Normalization failed' }, 500, env);
        }
      }

      // ─── Admin: rotate sync epoch ────────────────────────
      // ✅ (2026-09-29) رافعة «أعد مزامنة كل الأجهزة من الصفر» بعد جراحة
      // بيانات خادمية (استعادة Time Travel، إعادة استيراد بطوابع قديمة).
      // admin فقط — كل جهاز سيعيد سحباً كاملاً (كلفة شبكية حقيقية).
      if (path === '/api/admin/sync/rotate-epoch' && method === 'POST') {
        if (ctx.role !== 'admin') {
          logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
          return json({ error: 'Admin role required' }, 403, env);
        }
        try {
          const epoch = await db.rotateSyncEpoch();
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({ success: true, epoch }, 200, env);
        } catch (err) {
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[ADMIN/ROTATE-EPOCH] Error:', err);
          return json({ error: 'Epoch rotation failed' }, 500, env);
        }
      }

      // ─── Admin: booking paid-cache recompute (dry-run default) ──
      // ✅ (2026-12-19) أداة آمنة: بلا confirm=true لا كتابة إطلاقاً.
      if (path === '/api/admin/bookings/recompute-paid-cache' && method === 'POST') {
        if (ctx.role !== 'admin') {
          logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
          return json({ error: 'Admin role required' }, 403, env);
        }
        try {
          const body = (await request.json().catch(() => ({}))) as {
            confirm?: boolean;
            limit?: number;
          };
          const result = await db.recomputeActiveBookingPaidCache({
            apply: body.confirm === true,
            limit: body.limit,
          });
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({ success: true, ...result }, 200, env);
        } catch (err) {
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[ADMIN/RECOMPUTE-PAID-CACHE] Error:', err);
          return json({ error: 'Recompute failed' }, 500, env);
        }
      }

      // ─── Sync Log ───────────────────────────────────────
      if (path === '/api/sync/log' && method === 'GET') {
        const response = await handleSyncLog(request, db, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Stats (monitoring endpoint) ────────────────────
      // Returns aggregate stats for monitoring/debugging
      if (path === '/api/stats' && method === 'GET') {
        try {
          // ✅ Table list derived from the single source of truth — the old
          // hardcoded list drifted from the schema and made /api/stats 500.
          // ✅ P2: COUNT(*) لكل الجداول في دفعة D1 واحدة (atomic batch =
          // رحلة شبكية واحدة بدل ~26 رحلة متسلسلة) — أسرع وأرخص، ولا يمس
          // مسار التزامن إطلاقاً.
          const countStmts = ALL_TABLE_NAMES.map((t) =>
            db.raw.prepare(`SELECT COUNT(*) as c FROM ${t}`)
          );
          const countResults = await db.raw.batch(countStmts);
          const tableCounts: Record<string, number> = {};
          ALL_TABLE_NAMES.forEach((t, i) => {
            const r = countResults[i] as { results?: Array<{ c: number }> } | undefined;
            tableCounts[t] = r?.results?.[0]?.c ?? 0;
          });
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({
            tables: tableCounts,
            rate_limit_entries: tableCounts['rate_limits'] ?? 0,
            server_time: Math.floor(Date.now() / 1000),
            uptime_hint: 'Workers are stateless — no uptime tracking',
          }, 200, env);
        } catch (err) {
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[STATS] Error:', err);
          return json({ error: 'Stats failed' }, 500, env);
        }
      }

      // ─── Sync Conflicts ─────────────────────────────────
      if (path === '/api/sync/conflicts' && method === 'GET') {
        const response = await handleConflicts(request, db, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Device Management (for FCM) ──────────────────────
      // POST /api/devices/register — register/update device + FCM token
      if (path === '/api/devices/register' && method === 'POST') {
        const db = new Database(env.DB);
        try {
          const body = await request.json() as { deviceId: string; fcmToken?: string; deviceName?: string; platform?: string; localUuid?: string };
          // ✅ Production guard: deviceId anchors BOTH the sync identity
          // (local_uuid) and the device row — a missing value would fail
          // deep in D1 with NOT NULL violation (raw 500); reject clearly.
          if (!body.deviceId || typeof body.deviceId !== 'string' || body.deviceId.trim().length === 0) {
            logRequest(method, path, 400, Date.now() - startTime, clientIp, requestId);
            return json({ error: 'deviceId is required' }, 400, env);
          }
          // ✅ (2026-12-19) أجهزة اختبار/CI لا تُسجَّل إنتاجياً، وأي
          // مصادَق لا يكتب تسجيل جهاز غيره: مدير/مشرف (خدمة الأجهزة)
          // أو صاحب الجهاز نفسه (device_id في التوكن يطابق الطلب).
          if (isTestDeviceIdentity(body.deviceId, body.deviceName, body.platform)) {
            logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
            return json({ error: 'Test/emulator devices cannot register' }, 403, env);
          }
          if (!canUsePrivilegedEndpoint(ctx.role) && ctx.deviceId !== body.deviceId) {
            logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
            return json({ error: 'Manager or admin role required to register another device' }, 403, env);
          }
          // localUuid anchors the sync identity — REST registration and
          // outbox pushes (devices is a synced entity) converge on one row.
          await db.registerDevice(body.deviceId, body.fcmToken || null, body.deviceName, body.platform, body.localUuid);
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({ registered: true, deviceId: body.deviceId }, 200, env);
        } catch (err) {
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[DEVICES/REGISTER] Error:', err);
          return json({ error: 'Device registration failed' }, 500, env);
        }
      }

      // GET /api/devices/tokens — list all FCM tokens (excludes current device)
      // ✅ بند 4: توكنات FCM كلها لمدير/مشرف فقط (خدمة الإشعارات
      // تعمل بحساب المزامنة المدير) — موظف لا يحصد توكنات الأجهزة.
      if (path === '/api/devices/tokens' && method === 'GET') {
        if (!canUsePrivilegedEndpoint(ctx.role)) {
          logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
          return json({ error: 'Manager or admin role required' }, 403, env);
        }
        try {
          const tokens = await db.getDeviceTokens(url.searchParams.get('exclude') || undefined);
          logRequest(method, path, 200, Date.now() - startTime, clientIp, requestId);
          return json({ tokens, count: tokens.length }, 200, env);
        } catch (err) {
          // ✅ Was previously unguarded — a missing devices table surfaced as
          // an opaque Cloudflare 500 without CORS headers.
          logRequest(method, path, 500, Date.now() - startTime, clientIp, requestId);
          console.error('[DEVICES/TOKENS] Error:', err);
          return json({ error: 'Device token fetch failed' }, 500, env);
        }
      }

      // ─── Telegram config: جلب لكل مصادَق، كتابة/حذف لمدير/مشرف ──
      // ✅ (2026-12-25) قرار المالك: GET متاح admin/manager/staff
      // ليُسحب الإعداد مرة واحدة ويعمل على كل الأجهزة؛ PUT/DELETE
      // admin/manager فقط (بوابة الدور داخل المعالج، و401 بلا
      // مصادقة من البوابة أعلاه). القيم مشفرة في D1 ولا تدخل
      // المزامنة العامة — التفاصيل والحدود في telegram-config.ts.
      // logRequest يسجّل الطريقة/المسار/الحالة فقط، بلا جسم.
      if (path === '/api/telegram-config') {
        const response = await handleTelegramConfigRequest(request, env, ctx);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Finance: نموذج 13 أسبوعاً + KPI + اللقطات والانحراف ───
      // الحساب خادمي على D1 الحية (مصدر حقيقة واحد عبر الأجهزة).
      // القراءة لكل الأدوار؛ الاعتماد والمقارنة admin/manager
      // (بوابة الدور داخل handleFinanceRequest نفسه).
      if (path.startsWith('/api/finance/')) {
        const response = await handleFinanceRequest(request, db.raw, ctx, url, env);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Durable Object: Sync Lock ────────────────────────
      // POST /api/sync/lock — acquire a lock on an entity
      // ✅ (2026-12-19) قفل المزامنة وحالة المؤشرات: مدير/مشرف فقط —
      // أي مصادَق كان يقفل المزامنة على الجميع. خدمة الأجهزة مدير.
      if (
        (path === '/api/sync/lock' || path === '/api/sync/unlock' ||
          path === '/api/sync/locks' || path === '/api/realtime/status') &&
        !canUsePrivilegedEndpoint(ctx.role)
      ) {
        logRequest(method, path, 403, Date.now() - startTime, clientIp, requestId);
        return json({ error: 'Manager or admin role required' }, 403, env);
      }
      if (path === '/api/sync/lock' && method === 'POST') {
        const lockId = env.SYNC_LOCK.idFromName('global');
        const stub = env.SYNC_LOCK.get(lockId);
        const doRequest = new Request('https://do.internal/lock', { method: 'POST', headers: request.headers, body: await request.text() });
        const response = await stub.fetch(doRequest);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // POST /api/sync/unlock — release a lock
      if (path === '/api/sync/unlock' && method === 'POST') {
        const lockId = env.SYNC_LOCK.idFromName('global');
        const stub = env.SYNC_LOCK.get(lockId);
        const doRequest = new Request('https://do.internal/unlock', { method: 'POST', headers: request.headers, body: await request.text() });
        const response = await stub.fetch(doRequest);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // GET /api/sync/locks — list active locks
      if (path === '/api/sync/locks' && method === 'GET') {
        const lockId = env.SYNC_LOCK.idFromName('global');
        const stub = env.SYNC_LOCK.get(lockId);
        const doRequest = new Request('https://do.internal/status', { method: 'GET', headers: request.headers });
        const response = await stub.fetch(doRequest);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── Durable Object: Realtime WebSocket Hub ───────────────
      // GET /api/realtime/status — ops/live-verify view of the hub
      // (hibernated session count, per-entity breakdown, device ids).
      if (path === '/api/realtime/status' && method === 'GET') {
        const hubId = env.REALTIME_HUB.idFromName('global');
        const stub = env.REALTIME_HUB.get(hubId);
        const response = await stub.fetch(
          new Request('https://do.internal/status', { method: 'GET', headers: request.headers })
        );
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // GET /api/realtime — WebSocket upgrade for realtime sync
      // (Hibernation API — sessions survive worker deploys/DO evictions)
      if (path === '/api/realtime' && method === 'GET') {
        const upgradeHeader = request.headers.get('Upgrade');
        if (upgradeHeader !== 'websocket') {
          return json({ error: 'WebSocket upgrade required' }, 400, env);
        }
        const hubId = env.REALTIME_HUB.idFromName('global');
        const stub = env.REALTIME_HUB.get(hubId);
        const response = await stub.fetch(request);
        logRequest(method, path, response.status, Date.now() - startTime, clientIp, requestId);
        return response;
      }

      // ─── 404 ─────────────────────────────────────────────
      logRequest(method, path, 404, Date.now() - startTime, clientIp, requestId);
      return json({ error: 'Not found', path }, 404, env);
    }

    // ─── 404 for non-API routes ───────────────────────────────
    logRequest(method, path, 404, Date.now() - startTime, clientIp, requestId);
    return json({ error: 'Not found', path }, 404, env);
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    // ✅ Top-level safety net: any unhandled exception used to escape the
    // worker and surface as a plaintext Cloudflare 500 WITHOUT CORS headers,
    // which the Flutter client cannot parse. Return structured JSON instead.
    const requestId = resolveRequestId(request);
    try {
      return decorateResponse(await handleRequest(request, env, requestId), requestId);
    } catch (err) {
      // ✅ (2026-12-25) منظم بحقل event كي يُعدّ ويُنبَّه عليه في
      // Workers Logs بدل نص حر لا يُبحث عنه بدقة.
      // ✅ (2026-12-26) + request_id/method لربطه بسطر الطلب وردّه.
      console.error(
        JSON.stringify({
          event: 'unhandled_error',
          request_id: requestId,
          method: request.method,
          path: new URL(request.url).pathname,
          error: err instanceof Error ? err.message : String(err),
        })
      );
      const headers = new Headers({ 'Content-Type': 'application/json' });
      const cors = corsHeaders(env.CORS_ORIGIN);
      cors.forEach((val, key) => headers.set(key, val));
      return decorateResponse(
        new Response(JSON.stringify({ error: 'Internal server error' }), {
          status: 500,
          headers,
        }),
        requestId
      );
    }
  },

  // ✅ (2026-09-24) cron يومي (wrangler.toml [triggers] 03:17 UTC):
  // تنظيف idempotency_log الأقدم من نافذة الاحتفاظ — يغلق ملاحظة
  // «الجدول ينمو بلا حد». المنطق كله في maintenance.ts (مُختبر مباشرة)،
  // والفشل هنا يُسجّل فقط: cron فاشل لا يعطل أي مسار خدمة، والتشغيل
  // القادم (بعد 24 ساعة) يكمل الحذف — الحذف رتيب ومتكرر الأمان.
  async scheduled(controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    // ✅ (2026-12-23) سجل منظم JSON (كـ logRequest) حتى يُعدّ نجاح/فشل
    // cron ويُبحث عنه في Workers Logs بحقل event — قبلها كان نصاً حراً
    // لا يُعدّ. السلوك نفسه: الفشل يُسجّل فقط ولا يعطل أي مسار خدمة.
    ctx.waitUntil(
      handleScheduledCleanup(env)
        .then((r) =>
          console.log(
            JSON.stringify({
              event: 'maintenance_cleanup_ok',
              cron: controller.cron,
              deleted: r.deleted,
              chunks: r.chunks,
              cutoff: r.cutoff,
              retention_days: r.retentionDays,
              batch_size: r.batchSize,
            })
          )
        )
        .catch((err) =>
          console.error(
            JSON.stringify({
              event: 'maintenance_cleanup_failed',
              cron: controller.cron,
              error: err instanceof Error ? err.message : String(err),
            })
          )
        )
    );
  },
};
