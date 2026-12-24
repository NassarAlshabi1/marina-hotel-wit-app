// ✅ (2026-12-24) بوابة no-floating-promises بلا تبعيات جديدة:
// لا eslint في المشروع، وtypescript موجود أصلاً كـdevDependency،
// فهذا الفحص يستخدم محلّل الأنواع نفسه: أي عبارة تستدعي دالة
// تعيد Promise دون await/return/إسناد/تمرير (waitUntil مثلاً)
// وعد عائم قد تُنهي بيئة Workers عزلته قبل اكتماله فيضيع أثره
// ويُبتلع خطؤه — وvoid لا تُغلقه. كذلك callback async إلى
// forEach (نتيجته تُهمل دائماً). يعمل ضمن npm run typecheck.
import ts from 'typescript';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const srcDir = path.join(root, 'src');
const files = fs
  .readdirSync(srcDir)
  .filter((f) => f.endsWith('.ts'))
  .map((f) => path.join(srcDir, f));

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
  if (/^Promise</.test(checker.typeToString(type))) return true;
  if (type.isUnion()) return type.types.some(isPromiseType);
  const symbol = type.getSymbol();
  return symbol !== undefined && symbol.getName() === 'Promise';
}

const violations = [];
let waitUntilCount = 0;

for (const sourceFile of program.getSourceFiles()) {
  if (!sourceFile.fileName.startsWith(srcDir)) continue;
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
  const visit = (node) => {
    if (
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.name.text === 'waitUntil'
    ) {
      waitUntilCount += 1;
    }
    if (ts.isExpressionStatement(node)) {
      let expr = node.expression;
      while (ts.isParenthesizedExpression(expr)) expr = expr.expression;
      let voided = false;
      if (ts.isVoidExpression(expr)) {
        voided = true;
        expr = expr.expression;
        while (ts.isParenthesizedExpression(expr)) expr = expr.expression;
      }
      if (
        (ts.isCallExpression(expr) || ts.isTaggedTemplateExpression(expr)) &&
        isPromiseType(checker.getTypeAtLocation(expr))
      ) {
        report(node, voided ? 'void floating promise' : 'floating promise');
      }
    }
    // async callback إلى forEach: الوعود تُنشأ وتُهمل حتماً.
    if (
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.name.text === 'forEach'
    ) {
      for (const arg of node.arguments) {
        if (
          (ts.isArrowFunction(arg) || ts.isFunctionExpression(arg)) &&
          arg.modifiers?.some((m) => m.kind === ts.SyntaxKind.AsyncKeyword)
        ) {
          report(node, 'async forEach callback');
        }
      }
    }
    ts.forEachChild(node, visit);
  };
  visit(sourceFile);
}

console.log(
  `floating-promises: scanned ${files.length} src files, waitUntil sites: ${waitUntilCount}`
);
if (violations.length > 0) {
  console.error('Floating promises found (await, return, or waitUntil them):');
  for (const v of violations) console.error(`  ${v}`);
  process.exit(1);
}
console.log('floating-promises: OK — none found');
