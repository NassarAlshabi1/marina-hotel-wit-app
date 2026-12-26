// إصلاح قفل قاعدة البيانات عند COMMIT صفحة السحب (2026-12-26):
// تصنيف خطأ القفل، إعادة الصفحة كاملة بسقف، تراجع المصارف قبل
// الإعادة، وعدم إعادة أخطاء غير القفل أو ابتلاع الاستنفاد.
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/sync/pull_transaction_retry.dart';

void main() {
  group('isSqliteLockError', () {
    test('يصنّف خطأ الجهاز المُبلَّغ حرفياً', () {
      const deviceError =
          'SqliteException(5): while executing, cannot commit '
          'transaction - SQL statements in progress, '
          'database is locked (code 5)\n'
          '  Causing statement: COMMIT TRANSACTION, parameters: ';
      expect(isSqliteLockError(deviceError), isTrue);
    });

    test('يصنّف BUSY_SNAPSHOT 517 ولا يصنّف أخطاء أخرى', () {
      expect(isSqliteLockError('SqliteException(517): busy'), isTrue);
      expect(isSqliteLockError('UNIQUE constraint failed'), isFalse);
      expect(isSqliteLockError('no such column: x'), isFalse);
    });
  });

  group('retryPullPageOnLock', () {
    test('قفل عابر ثم نجاح: إعادة واحدة وتراجع مصارف قبلها', () async {
      final sink = <String>['قبل'];
      var attempts = 0;
      var rollbacks = 0;
      final waits = <Duration>[];
      final result = await retryPullPageOnLock<int>(
        () async {
          attempts++;
          sink.add('صف$attempts');
          if (attempts == 1) {
            throw Exception('database is locked (code 5)');
          }
          return attempts;
        },
        rollbackSinks: () {
          rollbacks++;
          sink.length = 1;
        },
        wait: (d) async => waits.add(d),
      );
      expect(result, 2);
      expect(attempts, 2);
      expect(rollbacks, 1);
      // صف المحاولة الفاشلة أُرجع فلا يتكرر في المصرف.
      expect(sink, ['قبل', 'صف2']);
      expect(waits, [pullPageRetryDelay(1)]);
    });

    test('خطأ غير قفل يُرمى فوراً بلا إعادة', () async {
      var attempts = 0;
      await expectLater(
        retryPullPageOnLock<int>(
          () async {
            attempts++;
            throw Exception('UNIQUE constraint failed');
          },
          rollbackSinks: () {},
          wait: (_) async {},
        ),
        throwsA(predicate((e) => '$e'.contains('UNIQUE'))),
      );
      expect(attempts, 1);
    });

    test('استنفاد المحاولات يرمي آخر خطأ قفل بلا ابتلاع', () async {
      var attempts = 0;
      await expectLater(
        retryPullPageOnLock<int>(
          () async {
            attempts++;
            throw Exception('database is locked (code 5)');
          },
          rollbackSinks: () {},
          wait: (_) async {},
        ),
        throwsA(predicate((e) => '$e'.contains('locked'))),
      );
      expect(attempts, pullPageMaxAttempts);
    });
  });
}
