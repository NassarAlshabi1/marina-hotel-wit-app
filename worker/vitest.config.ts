import { defineWorkersConfig } from '@cloudflare/vitest-pool-workers/config';

export default defineWorkersConfig({
  test: {
    // Serialize test files. Under singleWorker + isolatedStorage:false every
    // file's beforeEach resetDb() DROPs and recreates ALL D1 tables; with
    // vitest's default file parallelism, files interleave inside the shared
    // runtime and a neighbouring file's resetDb() can run mid-test — seen in
    // CI as transient 'no such table: rate_limits' (limiter fails open,
    // 429 never fires) and 'no such table: devices'. Sequential files make
    // the reset points strictly between files, eliminating the whole class
    // of cross-file races deterministically.
    fileParallelism: false,
    poolOptions: {
      workers: {
        // Single worker + non-isolated storage: each test resets the D1
        // schema explicitly via resetDb() (test/helpers.ts). This keeps
        // test isolation deterministic and independent of pool-level
        // storage semantics.
        singleWorker: true,
        isolatedStorage: false,
        wrangler: { configPath: './wrangler.toml' },
        // wrangler.toml declares an [ai] binding. vitest-pool-workers ≥0.12
        // opens a REMOTE proxy session for AI/Vectorize bindings by default,
        // which requires wrangler authentication — unavailable (and unwanted)
        // in CI. No production code path under test calls env.AI from the
        // suite's real runtime binding: ai.test.ts injects a hermetic mock
        // AI binding directly into handleAiRequest, so remote access is
        // never needed. Keep tests hermetic and credential-free.
        remoteBindings: false,
        miniflare: {
          // JWT_SECRET is a Cloudflare Secret in production (never in
          // wrangler.toml) — injected here for tests only.
          bindings: {
            JWT_SECRET: 'test-only-secret-0123456789abcdef',
            // ✅ (2026-09-28) سر جسر pages.dev للاختبارات فقط (الإنتاج =
            // Cloudflare Secret عبر wrangler secret put RELAY_SECRET).
            RELAY_SECRET: 'test-relay-secret-0123456789abcdef',
            // ✅ (2026-12-25) سر تشفير إعداد Telegram للاختبارات فقط
            // (الإنتاج = Cloudflare Secret عبر wrangler secret put
            // TELEGRAM_CONFIG_ENCRYPTION_SECRET). غيابه يُختبر باستدعاء
            // المعالج مباشرة ببيئة بلا السر — fail-closed 503.
            TELEGRAM_CONFIG_ENCRYPTION_SECRET:
              'test-only-telegram-config-secret-0123456789',
          },
        },
      },
    },
  },
});
