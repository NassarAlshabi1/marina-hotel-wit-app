// ═══════════════════════════════════════════════════════════════
//  migrate-sql.ts — مُصادِق ترحيل بنيوي (allowlist grammar)
//
//  /api/sync/migrate ينفّذ SQL خام يرسله العميل على D1. الفحص القديم
//  كان قائمة ممنوعات كلمات مفتاحية تُطبَّق بعد نزع 'النصوص' — والنازع
//  لم يكن يعرف التعليقات، فيكفي تعليق يحتوي apostrophe (`-- it's`) ليخرج
//  من التزامن ويبتلع اقتباس فتح القيمة التالية، فيختفي `SELECT`
//  استعلام فرعي داخل «نص» وهمي وينفَّذ على D1:
//
//    INSERT INTO booking_notes (local_uuid, note) -- can't
//    VALUES ('u1', (SELECT password_hash FROM users));
//
//  الإصلاح الجذري: لا مزيد من التخمين حول ما هو «نص». العبارة تُقرأ
//  حرفاً بحرف بقواعد صريحة للصيغة الوحيدة التي يرسلها عميل الترحيل:
//
//    INSERT [OR IGNORE] INTO <table> ( <col> [, <col>]* )
//      VALUES ( <literal> [, <literal>]* ) [, ( ... )]* [;]
//    literal := 'string' (بـ'' كEscape) | number | NULL | TRUE | FALSE | X'hex'
//
//  كل ما عدا ذلك — تعليق، معرّف مقتبس، استعلام فرعي، دالة
//  (randomblob/printf…)، ON CONFLICT، RETURNING، WITH — ليس في
//  القواعد فيُرفض. لا يعتمد على قائمة كلمات يمكن أن تنسى صيغة.
//  الموجب الوحيد: العبارة تُحلَّل بالكامل حتى آخر محرف.
// ═══════════════════════════════════════════════════════════════

export interface ParsedMigrateInsert {
  table: string;
}

const IDENT_RE = /^[A-Za-z_][A-Za-z0-9_]*$/;
const NUMBER_RE = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;
const HEX_BLOB_RE = /^[0-9A-Fa-f]*$/;

class ParseError extends Error {}

class Cursor {
  pos = 0;
  constructor(private readonly src: string) {}

  /** تخطي المسافات/الأسطر فقط — التعليقات ليست مسافات هنا بل خطأ. */
  skipWhitespace(): void {
    while (this.pos < this.src.length && /\s/.test(this.src[this.pos]!)) this.pos++;
  }

  eof(): boolean {
    return this.pos >= this.src.length;
  }

  peek(): string {
    return this.src[this.pos] ?? '';
  }

  /** يستهلك كلمة مفتاحية (غير حساسة لحالة الأحرف) متبوعة بحدّ كلمة. */
  keyword(word: string): boolean {
    this.skipWhitespace();
    const slice = this.src.slice(this.pos, this.pos + word.length);
    if (slice.toUpperCase() !== word) return false;
    const after = this.src[this.pos + word.length] ?? '';
    if (/[A-Za-z0-9_]/.test(after)) return false;
    this.pos += word.length;
    return true;
  }

  expectKeyword(word: string): void {
    if (!this.keyword(word)) throw new ParseError(`expected ${word}`);
  }

  expect(ch: string): void {
    this.skipWhitespace();
    if (this.peek() !== ch) throw new ParseError(`expected ${ch}`);
    this.pos++;
  }

  /** معرّف SQL عادي غير مقتبس. */
  ident(): string {
    this.skipWhitespace();
    const start = this.pos;
    while (this.pos < this.src.length && /[A-Za-z0-9_$]/.test(this.src[this.pos]!)) this.pos++;
    const value = this.src.slice(start, this.pos);
    if (!IDENT_RE.test(value)) throw new ParseError('expected identifier');
    return value;
  }

  /** نص SQL بين اقتباسين أحاديين و'' كـescape؛ الأسطر الجديدة داخله
   *  بيانات كما في SQLite (عميل الترحيل قد يرسلها في الملاحظات). */
  stringLiteral(): void {
    // المؤشر على ' الافتتاحي.
    this.pos++;
    for (;;) {
      if (this.eof()) throw new ParseError('unterminated string');
      const ch = this.src[this.pos]!;
      this.pos++;
      if (ch !== "'") continue;
      if (this.peek() === "'") {
        this.pos++; // '' → اقتباس واحد داخل النص
        continue;
      }
      return;
    }
  }

  /** عدد SQL أو X'hex' أو NULL/TRUE/FALSE أو نص. */
  literal(): void {
    this.skipWhitespace();
    const ch = this.peek();
    if (ch === "'") {
      this.stringLiteral();
      return;
    }
    if (ch === 'X' || ch === 'x') {
      const next = this.src[this.pos + 1] ?? '';
      if (next === "'") {
        this.pos += 2;
        const start = this.pos;
        while (!this.eof() && this.peek() !== "'") this.pos++;
        if (this.eof()) throw new ParseError('unterminated blob');
        const hex = this.src.slice(start, this.pos);
        if (!HEX_BLOB_RE.test(hex)) throw new ParseError('invalid blob literal');
        this.pos++;
        return;
      }
      // X متبوع بشيء آخر = معرّف (دالة/عمود) — غير مسموح هنا.
      throw new ParseError('unexpected token');
    }
    if (/[+.\-\d]/.test(ch)) {
      const start = this.pos;
      while (!this.eof() && /[+.\-\deE]/.test(this.peek())) this.pos++;
      const token = this.src.slice(start, this.pos);
      if (!NUMBER_RE.test(token)) throw new ParseError('invalid number');
      return;
    }
    if (this.keyword('NULL') || this.keyword('TRUE') || this.keyword('FALSE')) return;
    throw new ParseError('unsupported literal');
  }

  /** ( literal [, literal]* ) */
  row(): void {
    this.expect('(');
    this.literal();
    this.skipWhitespace();
    while (this.peek() === ',') {
      this.pos++;
      this.literal();
      this.skipWhitespace();
    }
    this.expect(')');
  }
}

/**
 * يتحقق أن العبارة صيغة INSERT حرفية فقط إلى جدول من الأهداف، ويعيد
 * اسم الجدول، أو null عند أي انحراف. لا يرمي أبداً بإدخال العميل.
 */
export function parseMigrateInsert(
  stmt: string,
  validTargets: ReadonlySet<string>
): ParsedMigrateInsert | null {
  try {
    const c = new Cursor(stmt);
    c.expectKeyword('INSERT');
    // `OR IGNORE` وحده مسموح: `OR REPLACE` (أو أي OR آخر) يفشل هنا.
    if (c.keyword('OR')) c.expectKeyword('IGNORE');
    c.expectKeyword('INTO');
    const table = c.ident();
    if (!validTargets.has(table)) return null;
    c.expect('(');
    c.ident();
    c.skipWhitespace();
    while (c.peek() === ',') {
      c.pos++;
      c.ident();
      c.skipWhitespace();
    }
    c.expect(')');
    c.expectKeyword('VALUES');
    c.row();
    c.skipWhitespace();
    while (c.peek() === ',') {
      c.pos++;
      c.row();
      c.skipWhitespace();
    }
    // فاصلة منقوطة ختامية واحدة اختيارية — ثم لا شيء غير مسافات.
    if (c.peek() === ';') {
      c.pos++;
      c.skipWhitespace();
    }
    if (!c.eof()) return null;
    return { table };
  } catch {
    return null;
  }
}
