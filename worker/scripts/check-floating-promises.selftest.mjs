// اختبار ذاتي لبوابة floating promises: أنماط مهملة يجب أن
// تُرصد كلها في ملف واحد، وأنماط معالَجة يجب أن تمر. يعمل ضمن
// npm run typecheck قبل فحص src نفسه.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const checker = path.join(
  path.dirname(fileURLToPath(import.meta.url)),
  'check-floating-promises.mjs'
);

const PRELUDE = `
declare function work(): Promise<void>;
declare function like(): PromiseLike<void>;
declare const cond: boolean;
declare const ctx: { waitUntil(p: Promise<unknown>): void };
declare const items: number[];
`;

function runCase(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'floating-check-'));
  try {
    for (const [rel, body] of Object.entries(files)) {
      const full = path.join(dir, rel);
      fs.mkdirSync(path.dirname(full), { recursive: true });
      fs.writeFileSync(full, PRELUDE + body);
    }
    try {
      const out = execFileSync('node', [checker, dir], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      return { ok: true, out };
    } catch (err) {
      return { ok: false, out: `${err.stdout ?? ''}${err.stderr ?? ''}` };
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

let failures = 0;

const bad = runCase({
  'bad.ts': `
    export function f1(): void { work(); }
    export function f2(): void { void work(); }
    export function f3(): void { const a = work(); void a; }
    export function f4(): void { const b = work(); }
    export function f5(): void { cond && work(); }
    export function f6(): void { cond ? work() : undefined; }
    export function f7(): void { [work()]; }
    export function f8(): void { like(); }
    export function f9(): void { work().then(() => undefined); }
    export function f10(): void { items.forEach(async () => undefined); }
    export function f11(): void { items.map(async () => 1); }
    export function f12(): void { ctx.waitUntil(work()); }
    export function f13(): void { ctx.waitUntil(work().finally(() => undefined)); }
  `,
  'sub/nested.ts': 'export function f14(): void { work(); }',
});
const expectedMarkers = [
  'floating promise',
  'void floating promise',
  'never handled',
  'async forEach',
  'floating promise array',
  'waitUntil without error handler',
  'nested.ts',
];
if (bad.ok) {
  failures += 1;
  console.error(`FAIL bad patterns: expected violations\n${bad.out}`);
} else {
  for (const marker of expectedMarkers) {
    if (!bad.out.includes(marker)) {
      failures += 1;
      console.error(`FAIL bad patterns: missing "${marker}"\n${bad.out}`);
    }
  }
  // كل نمط من الأربعة عشر يُرصد: عدد أسطر الانتهاك لا يقل عنها.
  const violationLines = bad.out
    .split('\n')
    .filter((line) => line.includes('floating-check-')).length;
  if (violationLines < 14) {
    failures += 1;
    console.error(
      `FAIL bad patterns: expected >=14 violations, got ${violationLines}\n${bad.out}`
    );
  }
}

const good = runCase({
  'ok.ts': `
    export async function f(): Promise<void> {
      await work();
      const pendingWork = work();
      await pendingWork;
      await Promise.all(items.map(async () => 1));
      ctx.waitUntil(work().catch(() => undefined));
      ctx.waitUntil(work().then(() => undefined, () => undefined));
    }
    export function g(): Promise<void> {
      return work();
    }
  `,
});
if (!good.ok) {
  failures += 1;
  console.error(`FAIL handled patterns: expected clean\n${good.out}`);
}

if (failures > 0) {
  console.error(`floating-promises self-test: ${failures} failure(s)`);
  process.exit(1);
}
console.log('floating-promises self-test: OK');
