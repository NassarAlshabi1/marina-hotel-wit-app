// pull_transaction_retry.dart
//
// ✅ إصلاح «database is locked» عند COMMIT معاملة صفحة السحب
// (تقرير جهاز 2026-12-26: SqliteException(5) cannot commit
// transaction - SQL statements in progress):
//
// معاملة Drift مؤجلة (BEGIN عادي): أول قراءة تثبّت لقطة قراءة،
// فإذا كتب كاتب آخر (حفظ واجهة/ليالٍ تلقائية/سجل مزامنة عبر اتصال
// آخر) والتزم أثناء تطبيق الصفحة، يفشل ترقية اللقطة إلى كتابة أو
// الـCOMMIT نفسه بـSQLITE_BUSY — وbusy_timeout لا يعالج لقطة قديمة
// (SQLITE_BUSY_SNAPSHOT). المعالجة طبقتان:
// 1) لمسة كتابة بلا صفوف أول ما داخل المعاملة (في مدير المزامنة)
//    تحجز قفل الكتابة قبل أي قراءة فلا تتقادم اللقطة.
// 2) إعادة محاولة الصفحة كاملة هنا عند قفل عابر رغم ذلك: تطبيق
//    الصفحة idempotent (LWW/dedup/upsert)، ومصارف
//    التأجيل/التعارض/الفشل تُرجَع لأطوالها قبل كل إعادة حتى لا
//    تتكرر صفوفها.

/// تصنيف أخطاء قفل SQLite العابرة القابلة لإعادة المحاولة.
bool isSqliteLockError(Object error) {
  final message = error.toString().toLowerCase();
  return message.contains('database is locked') ||
      message.contains('sqlite_busy') ||
      message.contains('sql statements in progress') ||
      RegExp(r'sqliteexception\((?:5|517)\)').hasMatch(message) ||
      RegExp(r'\bcode\s*:?[\s(]*(?:5|517)\b').hasMatch(message);
}

/// أقصى محاولات لمعاملة صفحة سحب واحدة (الأولى + إعادات).
const int pullPageMaxAttempts = 5;

/// تأخير قبل إعادة المحاولة رقم [attempt] (1 = بعد فشل الأولى).
Duration pullPageRetryDelay(int attempt) {
  if (attempt < 1 || attempt >= pullPageMaxAttempts) {
    throw RangeError.range(attempt, 1, pullPageMaxAttempts - 1, 'attempt');
  }
  return Duration(milliseconds: 120 * (1 << (attempt - 1)));
}

/// يشغّل [attempt] (معاملة صفحة كاملة) ويعيدها عند قفل عابر فقط.
/// [rollbackSinks] يُستدعى قبل كل إعادة لإرجاع مصارف الصفحة إلى
/// أطوالها قبل المحاولة الفاشلة. خطأ غير القفل يُرمى فوراً،
/// واستنفاد المحاولات يرمي آخر خطأ قفل كما هو (لا ابتلاع صامت).
Future<T> retryPullPageOnLock<T>(
  Future<T> Function() attempt, {
  required void Function() rollbackSinks,
  Future<void> Function(Duration)? wait,
}) async {
  final waitFor = wait ?? Future<void>.delayed;
  for (var i = 1; i <= pullPageMaxAttempts; i++) {
    try {
      return await attempt();
    } catch (error) {
      if (!isSqliteLockError(error) || i == pullPageMaxAttempts) {
        rethrow;
      }
      rollbackSinks();
      await waitFor(pullPageRetryDelay(i));
    }
  }
  throw StateError('pull page retry exhausted');
}
