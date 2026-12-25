// ✅ (2026-12-24) بوابة no-floating-promises بلا تبعيات جديدة:
// لا eslint في المشروع، وtypescript موجود أصلاً كـdevDependency،
// فهذا الفحص يستخدم محلّل الأنواع نفسه. وعد عائم قد تُنهي بيئة
// Workers عزلته قبل اكتماله فيضيع أثره ويُبتلع خطؤه — وvoid لا
// تُغلقه. يعمل ضمن npm run typecheck، ويقبل مجلداً بديلاً وسيطاً
// لاختباره الذاتي (scripts/check-floating-promises.selftest.mjs).
//
// ما يُرصد:
//  - استدعاء يعيد Promise/PromiseLike كعبارة، مباشرة أو داخل
//    تعبير مركّب: cond && work()، ثلاثي، [work()]، فاصلة، void.
//  - إسناد وعد لمتغير ثم void/عبارة عارية/لا استعمال معالِج
//    (await/return/تمرير/waitUntil/Promise.*/.then/.catch).
//  - callback async (أو يعيد وعداً) إلى forEach، وإلى map/flatMap
//    بعبارة مهملة بلا Promise.all/await.
//  - waitUntil بلا معالج خطأ (.catch أو .then بمعالجين) — خطؤه
//    يُبتلع ولو اكتمل العمل.
//  - ملفات src كلها تكرارياً لا العلوية فقط.
import ts from 'typescript';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const targetDir = process.argv[2]
  ? path.resolve(process.argv[2])
  : path.join(root, 'src');

function collectTsFiles(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...collectTsFiles(full));
    else if (entry.isFile() && entry.name.endsWith('.ts')) out.push(full);
  }
  return out.sort();
}

const files = collectTsFiles(targetDir);

const program = ts.createProgram(files, {
  target: ts.ScriptTarget.ES2022,
  module: ts.ModuleKind.ESNext,
  moduleResolution: ts.ModuleResolutionKind.Bundler,
  strict: true,
  skipLibCheck: true,
  types: ['@cloudflare/workers-types'],
});
const checker = program.getTypeChecker();

function isPromiseType(type) {
  if (!type) return false;
  if (type.isUnion() || type.isIntersection()) {
    return type.types.some(isPromiseType);
  }
  const symbol = type.getSymbol() ?? type.aliasSymbol;
  const name = symbol?.getName();
  if (name === 'Promise' || name === 'PromiseLike') return true;
  return /^(Promise|PromiseLike)<.*>$/.test(checker.typeToString(type));
}

function isPromiseNode(node) {
  return isPromiseType(checker.getTypeAtLocation(node));
}

const violations = [];
let waitUntilCount = 0;

for (const sourceFile of program.getSourceFiles()) {
  if (!sourceFile.fileName.startsWith(targetDir)) continue;
  const rel = path.relative(root, sourceFile.fileName);
  const report = (node, what) => {
    const { line, character } = sourceFile.getLineAndCharacterOfPosition(
      node.getStart()
    );
    violations.push(
      `${rel}:${line + 1}:${character + 1} ${what}: ${node
        .getText()
        .slice(0, 140)
        .replace(/\s+/g, ' ')}`
    );
  };

  // متغيرات تحمل وعداً: إعلان/إسناد بقيمة Promise — تُحسم بعد
  // مسح الملف بحسب استعمالاتها المعالِجة.
  const promiseVars = new Map(); // name -> declaration node
  const registerPromiseVar = (name, node) => {
    if (!promiseVars.has(name)) promiseVars.set(name, node);
  };

  const isWaitUntilCall = (node) =>
    ts.isCallExpression(node) &&
    ts.isPropertyAccessExpression(node.expression) &&
    node.expression.name.text === 'waitUntil';

  const isPromiseCombinator = (node) =>
    ts.isCallExpression(node) &&
    ts.isPropertyAccessExpression(node.expression) &&
    ts.isIdentifier(node.expression.expression) &&
    node.expression.expression.text === 'Promise' &&
    ['all', 'allSettled', 'race', 'any'].includes(node.expression.name.text);

  /** سلسلة .then/.catch/.finally تحمل معالج خطأ؟ */
  function hasErrorHandler(expr) {
    let node = expr;
    while (ts.isParenthesizedExpression(node)) node = node.expression;
    if (!ts.isCallExpression(node)) return false;
    if (!ts.isPropertyAccessExpression(node.expression)) return false;
    const method = node.expression.name.text;
    if (method === 'catch') return true;
    if (method === 'then' && node.arguments.length >= 2) return true;
    if (method === 'then' || method === 'finally') {
      return hasErrorHandler(node.expression.expression);
    }
    return false;
  }

  /**
   * مسح تعبير عبارة: handled = الوعد مُسلَّم لمن ينتظره/يعالجه
   * (await، وسيط waitUntil/مجمّع Promise، وسيط استدعاء آخر).
   */
  function scanExpression(node, handled) {
    if (ts.isParenthesizedExpression(node)) {
      scanExpression(node.expression, handled);
      return;
    }
    if (ts.isVoidExpression(node)) {
      if (isPromiseNode(node.expression)) {
        report(node, 'void floating promise');
      }
      return;
    }
    if (ts.isAwaitExpression(node)) {
      scanExpression(node.expression, true);
      return;
    }
    if (
      ts.isBinaryExpression(node) &&
      (node.operatorToken.kind === ts.SyntaxKind.AmpersandAmpersandToken ||
        node.operatorToken.kind === ts.SyntaxKind.BarBarToken ||
        node.operatorToken.kind === ts.SyntaxKind.QuestionQuestionToken ||
        node.operatorToken.kind === ts.SyntaxKind.CommaToken)
    ) {
      scanExpression(node.left, handled);
      scanExpression(node.right, handled);
      return;
    }
    if (ts.isConditionalExpression(node)) {
      scanExpression(node.condition, handled);
      scanExpression(node.whenTrue, handled);
      scanExpression(node.whenFalse, handled);
      return;
    }
    if (ts.isArrayLiteralExpression(node)) {
      for (const el of node.elements) scanExpression(el, handled);
      return;
    }
    if (
      ts.isBinaryExpression(node) &&
      node.operatorToken.kind === ts.SyntaxKind.EqualsToken
    ) {
      if (ts.isIdentifier(node.left) && isPromiseNode(node.right)) {
        registerPromiseVar(node.left.text, node);
        scanExpression(node.right, true);
        return;
      }
      scanExpression(node.right, handled);
      return;
    }
    if (ts.isCallExpression(node) || ts.isTaggedTemplateExpression(node)) {
      if (isWaitUntilCall(node)) {
        // الوسيط مُسلَّم لـwaitUntil؛ معالج الخطأ يُفحص في الزيارة العامة.
        for (const arg of node.arguments) scanExpression(arg, true);
        return;
      }
      if (isPromiseCombinator(node)) {
        if (!handled) report(node, 'floating promise');
        for (const arg of node.arguments) scanExpression(arg, true);
        return;
      }
      if (isPromiseNode(node)) {
        if (!handled) report(node, 'floating promise');
        // وسائط الاستدعاء مُسلَّمة له؛ جذر سلسلة .then/.catch هو
        // الاستدعاء الخارجي نفسه فلا تقرير مزدوج.
        return;
      }
      // استدعاء متزامن: وسائطه قد تحمل وعوداً عائمة ([work()] إلخ)
      // إلا إن كان هو نفسه مُسلَّماً لمعالِج.
      if (ts.isCallExpression(node)) {
        for (const arg of node.arguments) scanExpression(arg, handled);
      }
      return;
    }
    if (ts.isIdentifier(node)) {
      if (!handled && isPromiseNode(node)) {
        report(node, 'floating promise');
      }
      return;
    }
    // بقية التعبيرات: انزل لأبنائها بنفس حالة التسليم.
    node.forEachChild((child) => {
      if (ts.isExpression(child)) scanExpression(child, handled);
    });
  }

  const visit = (node) => {
    if (isWaitUntilCall(node)) {
      waitUntilCount += 1;
      const arg = node.arguments[0];
      if (!arg || !isPromiseNode(arg)) {
        report(node, 'waitUntil without a promise');
      } else if (!hasErrorHandler(arg)) {
        report(node, 'waitUntil without error handler');
      }
    }
    if (ts.isExpressionStatement(node)) {
      scanExpression(node.expression, false);
    }
    if (
      ts.isVariableDeclaration(node) &&
      ts.isIdentifier(node.name) &&
      node.initializer &&
      isPromiseNode(node.initializer)
    ) {
      registerPromiseVar(node.name.text, node);
    }
    // async callback إلى forEach: الوعود تُنشأ وتُهمل حتماً.
    // وإلى map/flatMap بعبارة مهملة: مصفوفة وعود لا ينتظرها أحد.
    if (
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      ['forEach', 'map', 'flatMap'].includes(node.expression.name.text)
    ) {
      const method = node.expression.name.text;
      for (const arg of node.arguments) {
        if (!ts.isArrowFunction(arg) && !ts.isFunctionExpression(arg)) {
          continue;
        }
        const returnsPromise =
          arg.modifiers?.some((m) => m.kind === ts.SyntaxKind.AsyncKeyword) ||
          isPromiseType(
            checker.getTypeAtLocation(arg).getCallSignatures()[0]?.getReturnType()
          );
        if (!returnsPromise) continue;
        if (method === 'forEach') {
          report(node, 'async forEach callback');
        } else if (
          node.parent &&
          ts.isExpressionStatement(node.parent)
        ) {
          report(node, `floating promise array from ${method}`);
        }
      }
    }
    ts.forEachChild(node, visit);
  };
  visit(sourceFile);

  // حسم متغيرات الوعود: استعمال معالِج واحد يكفي (await/return/
  // تمرير وسيطاً/إسناداً/سلسلة then-catch-finally). void والعبارة
  // العارية أُبلغا أصلاً فلا تقرير مزدوج؛ وغياب أي استعمال إهمال.
  if (promiseVars.size > 0) {
    const handledNames = new Set();
    const voidedNames = new Set();
    const scanUsages = (node, parent) => {
      if (
        ts.isIdentifier(node) &&
        promiseVars.has(node.text) &&
        parent &&
        !ts.isVariableDeclaration(parent) &&
        !(
          ts.isPropertyAccessExpression(parent) &&
          parent.name === node
        ) &&
        !(
          ts.isBinaryExpression(parent) &&
          parent.operatorToken.kind === ts.SyntaxKind.EqualsToken &&
          parent.left === node
        )
      ) {
        if (ts.isVoidExpression(parent)) {
          voidedNames.add(node.text);
        } else if (!ts.isExpressionStatement(parent)) {
          handledNames.add(node.text);
        }
      }
      node.forEachChild((child) => scanUsages(child, node));
    };
    scanUsages(sourceFile, null);
    for (const [name, decl] of promiseVars) {
      if (!handledNames.has(name) && !voidedNames.has(name)) {
        report(decl, 'promise assigned but never handled');
      }
    }
  }
}

console.log(
  `floating-promises: scanned ${files.length} files under ${path.relative(root, targetDir) || '.'}, waitUntil sites: ${waitUntilCount}`
);
if (violations.length > 0) {
  console.error('Floating promises found (await, return, or waitUntil them):');
  for (const v of violations) console.error(`  ${v}`);
  process.exit(1);
}
console.log('floating-promises: OK — none found');
