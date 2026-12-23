// ═══════════════════════════════════════════════════════════════
//  health.d1.test.ts — ✅ (2026-09-17)
//  GET /api/health/d1: فحص المسار الكامل للبيانات (شبكة → worker →
//  مصادقة → D1) الذي يستدعيه التطبيق تلقائياً عند الفتح.
//  العقد: 401 بلا توكن / 200 + d1:'ok' + latency_ms مع توكن صالح /
//  استعلام SELECT 1 حقيقي يمر عبر D1 فعلاً.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import worker, { resetHealthD1CacheForTests, type Env } from '../src/index';
import { adminAuthHeader, resetDb } from './helpers';

beforeEach(async () => {
  await resetDb();
});

describe('GET /api/health/d1', () => {
  it('rejects unauthenticated requests with 401 (auth gate intact)', async () => {
    const res = await SELF.fetch('https://example.com/api/health/d1');
    expect(res.status).toBe(401);
    const body = (await res.json()) as { error: string };
    expect(body.error).toBe('Missing or invalid Authorization header');
  });

  it('rejects an invalid bearer token with 401', async () => {
    const res = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: 'Bearer not-a-real-jwt' },
    });
    expect(res.status).toBe(401);
  });

  it('returns 200 + d1 ok + latency for an authenticated admin', async () => {
    const auth = await adminAuthHeader();
    const res = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: auth },
    });
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      status: string;
      d1: string;
      expense_kind: boolean;
      latency_ms: number;
      server_time: number;
      timestamp: number;
    };
    expect(body.status).toBe('ok');
    expect(body.d1).toBe('ok');
    // عقد قدرة expense_kind: schema.sql تحمل العمود، فيجب أن يعلن
    // Worker القدرة وإلا حبس العميل كل دفعة فيها مصروف مصنّف.
    expect(body.expense_kind).toBe(true);
    // SELECT 1 عبر miniflare/D1 الحقيقي — زمن غير سالب وصغير.
    expect(body.latency_ms).toBeGreaterThanOrEqual(0);
    expect(body.latency_ms).toBeLessThan(5000);
    // ثواني/ميلي ثانية متسقة (نفس اللحظة).
    expect(body.timestamp).toBeGreaterThanOrEqual(body.server_time * 1000);
  });

  it('reports expense_kind false when migration 0015 column is absent', async () => {
    const auth = await adminAuthHeader();
    // قاعدة ما قبل 0015: جدول expenses بلا العمود.
    await env.DB.prepare('DROP TABLE expenses').run();
    await env.DB.prepare('CREATE TABLE expenses (id INTEGER PRIMARY KEY)').run();
    const res = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: auth },
    });
    expect(res.status).toBe(200);
    const body = (await res.json()) as { d1: string; expense_kind: boolean };
    expect(body.d1).toBe('ok');
    expect(body.expense_kind).toBe(false);
  });
});


// ✅ (2026-12-23) /health لم يعد سطحياً: يفحص D1 فعلياً (مخزّناً
// 10 ثوانٍ) ويضيف d1/d1_latency_ms مع بقاء الحقول القديمة.
describe('GET /health (unauthenticated, includes D1)', () => {
  it('returns 200 + status ok + d1 ok without auth', async () => {
    const res = await SELF.fetch('https://example.com/health');
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      status: string;
      d1: string;
      d1_latency_ms: number;
      timestamp: number;
      version: string;
    };
    expect(body.status).toBe('ok');
    expect(body.d1).toBe('ok');
    expect(body.d1_latency_ms).toBeGreaterThanOrEqual(0);
    expect(body.version).toBe('1.0.0');
    expect(body.timestamp).toBeGreaterThan(0);
    expect(body).not.toHaveProperty('detail');
  });
});

// ✅ (2026-12-23) مسار التدهور لم يكن مختبراً: D1 مقطوعة يجب أن تعطي
// 503 degraded بلا detail خام، ثم يسترد الفحص 200 عند عودة D1.
// الاستدعاء مباشرة على worker.fetch بـ env مكسور الـDB لأن SELF
// مربوط بـ D1 الحقيقي دائماً؛ وتصفير الكاش يلغي نافذة الـ10 ثوانٍ.
describe('GET /health degraded path (D1 unreachable)', () => {
  it('returns 503 degraded without detail, then recovers to 200', async () => {
    const brokenDb = {
      prepare: () => {
        throw new Error('D1 unavailable (test)');
      },
    } as unknown as Env['DB'];

    resetHealthD1CacheForTests();
    const degraded = await worker.fetch(new Request('https://example.com/health'), {
      ...env,
      DB: brokenDb,
    } as Env);
    expect(degraded.status).toBe(503);
    const degradedBody = (await degraded.json()) as {
      status: string;
      d1: string;
      d1_latency_ms: number;
      version: string;
    };
    expect(degradedBody.status).toBe('degraded');
    expect(degradedBody.d1).toBe('unreachable');
    expect(degradedBody.d1_latency_ms).toBeGreaterThanOrEqual(0);
    expect(degradedBody.version).toBe('1.0.0');
    expect(degradedBody).not.toHaveProperty('detail');

    // الاسترداد: نفس المسار بـ D1 سليم بعد تصفير الكاش → 200 ok.
    resetHealthD1CacheForTests();
    const recovered = await worker.fetch(
      new Request('https://example.com/health'),
      env as Env
    );
    expect(recovered.status).toBe(200);
    const recoveredBody = (await recovered.json()) as { status: string; d1: string };
    expect(recoveredBody.status).toBe('ok');
    expect(recoveredBody.d1).toBe('ok');
    resetHealthD1CacheForTests();
  });
});
