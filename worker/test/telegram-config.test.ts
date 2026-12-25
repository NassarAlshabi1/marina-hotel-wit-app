// ═══════════════════════════════════════════════════════════════
//  telegram-config.test.ts — إعداد Telegram المركزي (2026-12-25)
//
//  العقد: GET لكل مصادَق (admin/manager/staff) ليُسحب مرة واحدة
//  على كل الأجهزة، وPUT/DELETE لمدير/مشرف فقط (staff → 403،
//  بلا مصادقة → 401). التخزين مشفَّر AES-GCM في D1 — لا نص صريح،
//  ولا دخول في المزامنة العامة/pull، وغياب سر التشفير fail-closed
//  (503 بلا تخزين). كل القيم هنا وهمية للاختبار فقط.
// ═══════════════════════════════════════════════════════════════

import { env, SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import {
  handleTelegramConfigRequest,
  TELEGRAM_CONFIG_SECRET_NAME,
} from '../src/telegram-config';
import { adminAuthHeader, resetDb, uniqueUuid } from './helpers';

const URL_ = 'https://example.com/api/telegram-config';
// توكن وهمي بشكل Telegram الصحيح — ليس قيمة حقيقية.
const FAKE_TOKEN = '123456789:AAEtest-only-fake-token-value-0123456789ab';
const FAKE_CHAT_ID = '-1001234567890';

beforeEach(async () => {
  await resetDb();
});

async function roleAuthHeader(role: 'manager' | 'staff'): Promise<string> {
  const auth = await adminAuthHeader();
  const res = await SELF.fetch('https://example.com/api/auth/register', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: auth },
    body: JSON.stringify({
      username: `${role}-${uniqueUuid('u')}`,
      password: 'role-pw-123456',
      role,
    }),
  });
  expect(res.status).toBe(201);
  return `Bearer ${((await res.json()) as { token: string }).token}`;
}

function putConfig(
  auth: string,
  body: unknown
): Promise<Response> {
  return SELF.fetch(URL_, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json', Authorization: auth },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });
}

function getConfig(auth: string): Promise<Response> {
  return SELF.fetch(URL_, { headers: { Authorization: auth } });
}

async function storedRow(): Promise<Record<string, unknown> | null> {
  return env.DB.prepare('SELECT * FROM telegram_config WHERE id = 1')
    .first<Record<string, unknown>>();
}

describe('telegram-config: الصلاحيات', () => {
  it('بلا مصادقة: GET وPUT وDELETE كلها 401', async () => {
    expect((await SELF.fetch(URL_)).status).toBe(401);
    const put = await SELF.fetch(URL_, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID }),
    });
    expect(put.status).toBe(401);
    expect(
      (await SELF.fetch(URL_, { method: 'DELETE' })).status
    ).toBe(401);
    expect(await storedRow()).toBeNull();
  });

  it('غير مُهيأ: GET يرد configured:false لكل الأدوار بلا قيم', async () => {
    for (const auth of [
      await adminAuthHeader(),
      await roleAuthHeader('manager'),
      await roleAuthHeader('staff'),
    ]) {
      const res = await getConfig(auth);
      expect(res.status).toBe(200);
      expect(res.headers.get('Cache-Control')).toContain('no-store');
      const body = (await res.json()) as Record<string, unknown>;
      expect(body.configured).toBe(false);
      expect(body.botToken).toBeUndefined();
      expect(body.chatId).toBeUndefined();
    }
  });

  it('staff يجلب ولا يعدّل: PUT وDELETE مرفوضان 403 ولا يُخزَّن شيء', async () => {
    const staff = await roleAuthHeader('staff');
    const put = await putConfig(staff, {
      botToken: FAKE_TOKEN,
      chatId: FAKE_CHAT_ID,
    });
    expect(put.status).toBe(403);
    expect(await put.text()).not.toContain(FAKE_TOKEN);

    const del = await SELF.fetch(URL_, {
      method: 'DELETE',
      headers: { Authorization: staff },
    });
    expect(del.status).toBe(403);
    expect(await storedRow()).toBeNull();
  });
});

describe('telegram-config: الحفظ والجلب والتشفير', () => {
  it('مدير يحفظ، وكل مصادَق (منه staff) يجلب القيم نفسها', async () => {
    const manager = await roleAuthHeader('manager');
    const put = await putConfig(manager, {
      botToken: FAKE_TOKEN,
      chatId: FAKE_CHAT_ID,
    });
    expect(put.status).toBe(200);
    const putBody = await put.text();
    // رد الكتابة لا يصدي التوكن أبداً.
    expect(putBody).not.toContain(FAKE_TOKEN);
    expect(JSON.parse(putBody).configured).toBe(true);

    for (const auth of [
      await adminAuthHeader(),
      manager,
      await roleAuthHeader('staff'),
    ]) {
      const res = await getConfig(auth);
      expect(res.status).toBe(200);
      const body = (await res.json()) as Record<string, unknown>;
      expect(body.configured).toBe(true);
      expect(body.botToken).toBe(FAKE_TOKEN);
      expect(body.chatId).toBe(FAKE_CHAT_ID);
    }
  });

  it('النص المخزَّن في D1 والتدقيق لا يحتويان التوكن ولا Chat ID', async () => {
    const manager = await roleAuthHeader('manager');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });

    const row = await storedRow();
    expect(row).not.toBeNull();
    const rowText = JSON.stringify(row);
    expect(rowText).not.toContain(FAKE_TOKEN);
    expect(rowText).not.toContain(FAKE_CHAT_ID);
    expect(String(row!.ciphertext).length).toBeGreaterThan(0);
    expect(String(row!.iv).length).toBeGreaterThan(0);

    const audit = await env.DB.prepare(
      'SELECT * FROM telegram_config_audit'
    ).all<Record<string, unknown>>();
    expect(audit.results).toHaveLength(1);
    expect(audit.results[0]!.action).toBe('put');
    const auditText = JSON.stringify(audit.results);
    expect(auditText).not.toContain(FAKE_TOKEN);
    expect(auditText).not.toContain(FAKE_CHAT_ID);
  });

  it('لا يدخل المزامنة العامة: pull المدير بلا التوكن ولا الكيان', async () => {
    const manager = await roleAuthHeader('manager');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });

    const pull = await SELF.fetch(
      'https://example.com/api/sync/pull?full=1',
      { headers: { Authorization: await adminAuthHeader() } }
    );
    expect(pull.status).toBe(200);
    const pullText = await pull.text();
    expect(pullText).not.toContain(FAKE_TOKEN);
    expect(pullText).not.toContain(FAKE_CHAT_ID);
    expect(pullText).not.toContain('telegram_config');
  });

  it('تحديث المدير يستبدل القيم وIV جديد، وchatId الرقمي يُطبَّع نصاً', async () => {
    const manager = await roleAuthHeader('manager');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });
    const firstIv = String((await storedRow())!.iv);

    const put = await putConfig(manager, {
      botToken: FAKE_TOKEN,
      chatId: 987654321,
    });
    expect(put.status).toBe(200);
    const body = (await (await getConfig(manager)).json()) as Record<
      string,
      unknown
    >;
    expect(body.chatId).toBe('987654321');
    expect(String((await storedRow())!.iv)).not.toBe(firstIv);
  });

  it('حذف المدير يفرّغ الإعداد ويدقَّق بلا قيم؛ staff بعده يرى غير مُهيأ', async () => {
    const manager = await roleAuthHeader('manager');
    const staff = await roleAuthHeader('staff');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });

    const del = await SELF.fetch(URL_, {
      method: 'DELETE',
      headers: { Authorization: manager },
    });
    expect(del.status).toBe(200);
    expect(((await del.json()) as Record<string, unknown>).configured).toBe(
      false
    );
    expect(await storedRow()).toBeNull();

    const body = (await (await getConfig(staff)).json()) as Record<
      string,
      unknown
    >;
    expect(body.configured).toBe(false);

    const audit = await env.DB.prepare(
      'SELECT action FROM telegram_config_audit ORDER BY id'
    ).all<{ action: string }>();
    expect(audit.results.map((r) => r.action)).toEqual(['put', 'delete']);
  });
});

describe('telegram-config: التحقق الشكلي والحدود', () => {
  it('توكن أو Chat ID فاسد الشكل → 400 بلا صدى للقيمة', async () => {
    const manager = await roleAuthHeader('manager');
    for (const body of [
      { botToken: 'not-a-token', chatId: FAKE_CHAT_ID },
      { botToken: FAKE_TOKEN, chatId: 'chat id!' },
      { botToken: '', chatId: FAKE_CHAT_ID },
      { chatId: FAKE_CHAT_ID },
      { botToken: FAKE_TOKEN },
    ]) {
      const res = await putConfig(manager, body);
      expect(res.status).toBe(400);
      expect(await res.text()).not.toContain(FAKE_TOKEN);
    }
    expect(await storedRow()).toBeNull();
  });

  it('جسم ضخم → 413 وJSON فاسد → 400', async () => {
    const manager = await roleAuthHeader('manager');
    const huge = await putConfig(manager, {
      botToken: FAKE_TOKEN,
      chatId: FAKE_CHAT_ID,
      padding: 'x'.repeat(8192),
    });
    expect(huge.status).toBe(413);
    const broken = await putConfig(manager, '{"botToken":');
    expect(broken.status).toBe(400);
    expect(await storedRow()).toBeNull();
  });
});

describe('telegram-config: غياب السر fail-closed', () => {
  const managerCtx = {
    userId: 'mgr-1',
    username: 'manager-direct',
    role: 'manager',
    deviceId: '',
  };
  const staffCtx = { ...managerCtx, userId: 'st-1', role: 'staff' };

  function directRequest(method: string, body?: unknown): Request {
    return new Request(URL_, {
      method,
      headers: { 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  }

  it('PUT بلا سر (أو بسر قصير) → 503 باسم السر المطلوب وبلا تخزين', async () => {
    for (const secret of [undefined, 'too-short']) {
      const res = await handleTelegramConfigRequest(
        directRequest('PUT', { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID }),
        { DB: env.DB, CORS_ORIGIN: '*', TELEGRAM_CONFIG_ENCRYPTION_SECRET: secret },
        managerCtx
      );
      expect(res.status).toBe(503);
      const text = await res.text();
      expect(text).toContain(TELEGRAM_CONFIG_SECRET_NAME);
      expect(text).not.toContain(FAKE_TOKEN);
      expect(await storedRow()).toBeNull();
    }
  });

  it('GET على إعداد مخزَّن بلا سر أو بسر مدوَّر → 503 بلا قيم؛ وبلا إعداد → configured:false', async () => {
    const manager = await roleAuthHeader('manager');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });

    for (const secret of [
      undefined,
      'rotated-wrong-secret-value-0123456789abcdef',
    ]) {
      const res = await handleTelegramConfigRequest(
        directRequest('GET'),
        { DB: env.DB, CORS_ORIGIN: '*', TELEGRAM_CONFIG_ENCRYPTION_SECRET: secret },
        staffCtx
      );
      expect(res.status).toBe(503);
      const text = await res.text();
      expect(text).not.toContain(FAKE_TOKEN);
      expect(text).not.toContain(FAKE_CHAT_ID);
    }

    await env.DB.prepare('DELETE FROM telegram_config').run();
    const empty = await handleTelegramConfigRequest(
      directRequest('GET'),
      { DB: env.DB, CORS_ORIGIN: '*' },
      staffCtx
    );
    expect(empty.status).toBe(200);
    expect(
      ((await empty.json()) as Record<string, unknown>).configured
    ).toBe(false);
  });

  it('الحذف لا يحتاج السر: مدير يحذف نصاً مشفراً حتى عند فقدانه', async () => {
    const manager = await roleAuthHeader('manager');
    await putConfig(manager, { botToken: FAKE_TOKEN, chatId: FAKE_CHAT_ID });
    const res = await handleTelegramConfigRequest(
      directRequest('DELETE'),
      { DB: env.DB, CORS_ORIGIN: '*' },
      managerCtx
    );
    expect(res.status).toBe(200);
    expect(await storedRow()).toBeNull();
  });
});
