// ═══════════════════════════════════════════════════════════════
//  production-readiness.test.ts — ✅ (2026-12-26)
//  مراجعة جاهزية إنتاجية (observability/security) على نقطة الدخول:
//  * كل رد يحمل X-Request-Id + Cache-Control: no-store + nosniff
//    (قبلها: telegram-config وحده no-store، وبقية الردود الحساسة —
//    توكنات دخول/مزامنة/مالية/FCM — قابلة للتخزين نظرياً).
//  * معرّف الارتباط: cf-ray الآمن يُعاد كما هو ويسكن سطر السجل،
//    والقيمة غير الآمنة لا تُصدَّر (لا حقن سجلات/ترويسات).
//  * fail-open تحديد المعدل حدث منظم rate_limit_fail_open قابل
//    للعدّ والتنبيه، والسلوك نفسه: الطلب يمر.
//  لا تغيير في أجسام الردود ولا عقد المزامنة — ترويسات وسجلات فقط.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import worker, { type Env } from '../src/index';
import { adminAuthHeader, resetDb } from './helpers';

beforeEach(async () => {
  await resetDb();
});

function expectHardened(res: Response): string {
  const requestId = res.headers.get('X-Request-Id');
  expect(requestId).toBeTruthy();
  expect(res.headers.get('Cache-Control')).toContain('no-store');
  expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
  return requestId as string;
}

describe('response hardening headers (all routes)', () => {
  it('GET /health carries request id + no-store + nosniff', async () => {
    const res = await SELF.fetch('https://example.com/health');
    expect(res.status).toBe(200);
    expectHardened(res);
  });

  it('401 auth rejection is hardened too', async () => {
    const res = await SELF.fetch('https://example.com/api/health/d1');
    expect(res.status).toBe(401);
    expectHardened(res);
  });

  it('authenticated response is hardened and body contract unchanged', async () => {
    const auth = await adminAuthHeader();
    const res = await SELF.fetch('https://example.com/api/health/d1', {
      headers: { Authorization: auth },
    });
    expect(res.status).toBe(200);
    expectHardened(res);
    const body = (await res.json()) as { status: string; d1: string };
    expect(body.status).toBe('ok');
    expect(body.d1).toBe('ok');
  });

  it('CORS preflight is hardened and exposes X-Request-Id', async () => {
    const res = await SELF.fetch('https://example.com/api/sync/pull', {
      method: 'OPTIONS',
      headers: { Origin: 'https://example.com' },
    });
    expectHardened(res);
    expect(res.headers.get('Access-Control-Expose-Headers')).toContain(
      'X-Request-Id'
    );
  });

  it('404 keeps its body and gains the headers', async () => {
    const res = await SELF.fetch('https://example.com/no-such-route');
    expect(res.status).toBe(404);
    expectHardened(res);
    const body = (await res.json()) as { error: string; path: string };
    expect(body.error).toBe('Not found');
    expect(body.path).toBe('/no-such-route');
  });
});

describe('request correlation id', () => {
  it('echoes a safe cf-ray as X-Request-Id and logs the same id', async () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {});
    try {
      const res = await SELF.fetch('https://example.com/api/health/d1', {
        headers: { 'cf-ray': '8f00aabbccddeeff-AMS' },
      });
      expect(res.status).toBe(401);
      expect(res.headers.get('X-Request-Id')).toBe('8f00aabbccddeeff-AMS');
      const lines = log.mock.calls
        .map((c) => String(c[0]))
        .filter((l) => l.includes('"request_id"'));
      expect(lines.length).toBeGreaterThan(0);
      const parsed = JSON.parse(lines[lines.length - 1]) as {
        request_id: string;
        method: string;
        path: string;
        status: number;
      };
      expect(parsed.request_id).toBe('8f00aabbccddeeff-AMS');
      expect(parsed.method).toBe('GET');
      expect(parsed.path).toBe('/api/health/d1');
      expect(parsed.status).toBe(401);
    } finally {
      log.mockRestore();
    }
  });

  it('never echoes an unsafe cf-ray (log/header injection guard)', async () => {
    const res = await SELF.fetch('https://example.com/health', {
      headers: { 'cf-ray': 'bad id with spaces/and/slashes' },
    });
    expect(res.status).toBe(200);
    const requestId = expectHardened(res);
    expect(requestId).not.toContain('bad');
    expect(requestId).toMatch(/^[A-Za-z0-9-]{8,64}$/);
  });

  it('generates distinct ids when cf-ray is absent', async () => {
    const a = await SELF.fetch('https://example.com/health');
    const b = await SELF.fetch('https://example.com/health');
    expect(a.headers.get('X-Request-Id')).toBeTruthy();
    expect(a.headers.get('X-Request-Id')).not.toBe(
      b.headers.get('X-Request-Id')
    );
  });
});

describe('rate-limit fail-open is a structured, alertable event', () => {
  it('emits rate_limit_fail_open JSON and still serves the request', async () => {
    const brokenDb = {
      prepare: () => {
        throw new Error('D1 unavailable (test)');
      },
    } as unknown as Env['DB'];
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    try {
      // مسار غير API يمر بتحديد المعدل ثم 404 — بلا اعتماد آخر على D1.
      const res = await worker.fetch(
        new Request('https://example.com/no-such-route', {
          headers: { 'cf-ray': 'aabbccddeeff0011-FRA' },
        }),
        { ...env, DB: brokenDb } as Env
      );
      expect(res.status).toBe(404);
      expect(res.headers.get('X-Request-Id')).toBe('aabbccddeeff0011-FRA');
      const events = warn.mock.calls
        .map((c) => String(c[0]))
        .filter((l) => l.includes('rate_limit_fail_open'))
        .map(
          (l) =>
            JSON.parse(l) as { event: string; request_id: string; error: string }
        );
      expect(events.length).toBe(1);
      expect(events[0].event).toBe('rate_limit_fail_open');
      expect(events[0].request_id).toBe('aabbccddeeff0011-FRA');
      expect(events[0].error).toContain('D1 unavailable');
    } finally {
      warn.mockRestore();
    }
  });
});
