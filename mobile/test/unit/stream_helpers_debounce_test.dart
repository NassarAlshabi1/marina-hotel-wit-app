// debounceStream: أول إصدار فوري، لا تجويع تحت تدفق مستمر،
// وnull يمرّ كقيمة شرعية. FakeAsync يتحكم بالمؤقّتات حتمياً.
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/stream_helpers.dart';

void main() {
  const window = Duration(milliseconds: 150);

  test('أول قيمة تُصدر فوراً دون انتظار النافذة', () {
    fakeAsync((async) {
      final source = StreamController<int>();
      final seen = <int>[];
      final sub = debounceStream(source.stream, window).listen(seen.add);

      source.add(1);
      async.flushMicrotasks();
      expect(seen, [1], reason: 'لا تأخير لأول إصدار');

      unawaited(sub.cancel());
      unawaited(source.close());
    });
  });

  test('الدفعة داخل النافذة تُدمج ويُصدر أحدثها عند نهايتها', () {
    fakeAsync((async) {
      final source = StreamController<int>();
      final seen = <int>[];
      final sub = debounceStream(source.stream, window).listen(seen.add);

      source.add(1);
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 50));
      source.add(2);
      async.elapse(const Duration(milliseconds: 50));
      source.add(3);
      async.flushMicrotasks();
      expect(seen, [1], reason: 'ما زلنا داخل النافذة');

      async.elapse(const Duration(milliseconds: 50));
      expect(seen, [1, 3], reason: 'أحدث قيمة فقط عند نهاية النافذة');

      unawaited(sub.cancel());
      unawaited(source.close());
    });
  });

  test('لا تجويع: تدفق مستمر يُصدر كل نافذة رغم عدم السكون', () {
    fakeAsync((async) {
      final source = StreamController<int>();
      final seen = <int>[];
      final sub = debounceStream(source.stream, window).listen(seen.add);

      // قيمة كل 50ms لمدة ثانية كاملة — debounce كلاسيكي كان سيجوّع.
      for (var i = 1; i <= 20; i++) {
        source.add(i);
        async.elapse(const Duration(milliseconds: 50));
      }
      async.elapse(window);

      expect(seen.first, 1);
      expect(
        seen.length,
        greaterThanOrEqualTo(5),
        reason: 'إصدارات دورية أثناء التدفق لا انتظار سكونه',
      );
      expect(seen.last, 20, reason: 'آخر قيمة تصل حتماً');

      unawaited(sub.cancel());
      unawaited(source.close());
    });
  });

  test('null يمرّ كقيمة: أمامياً وخلفياً وعند الإغلاق', () async {
    // زمن حقيقي قصير: تسليم done بعد close لا يستقر في FakeAsync.
    const realWindow = Duration(milliseconds: 30);
    final source = StreamController<int?>();
    final seen = <int?>[];
    var done = false;
    final sub = debounceStream(source.stream, realWindow).listen(
      seen.add,
      onDone: () => done = true,
    );

    source.add(null); // حافة أمامية
    await Future<void>.delayed(Duration.zero);
    expect(seen, [null]);

    source.add(7);
    source.add(null); // معلّقة خلفية تطمس 7
    await Future<void>.delayed(realWindow * 2);
    expect(seen, [null, null]);

    await Future<void>.delayed(realWindow * 2); // سكون: النافذة تنغلق
    source.add(9);
    await Future<void>.delayed(Duration.zero);
    expect(seen, [null, null, 9]);

    source.add(null); // معلّقة تُفرَّغ عند إغلاق المصدر
    await source.close();
    await Future<void>.delayed(Duration.zero);
    expect(seen, [null, null, 9, null]);
    expect(done, isTrue);

    await sub.cancel();
  });

  test('الخطأ يمرّ فوراً ويسقط المعلّقة، وإلغاء الاشتراك يوقف المؤقّت', () {
    fakeAsync((async) {
      final source = StreamController<int>();
      final seen = <int>[];
      final errors = <Object>[];
      final sub = debounceStream(source.stream, window).listen(
        seen.add,
        onError: errors.add,
      );

      source.add(1);
      async.flushMicrotasks();
      source.add(2); // معلّقة داخل النافذة
      source.addError(StateError('boom'));
      async.flushMicrotasks();
      expect(errors, hasLength(1));
      async.elapse(window * 2);
      expect(seen, [1], reason: 'المعلّقة سقطت مع الخطأ لا تُصدر بعده');

      source.add(3); // بعد الخطأ: حافة أمامية جديدة
      async.flushMicrotasks();
      expect(seen, [1, 3]);
      source.add(4); // معلّقة
      unawaited(sub.cancel());
      async.elapse(window * 2);
      expect(seen, [1, 3], reason: 'لا إصدار بعد إلغاء الاشتراك');

      unawaited(source.close());
    });
  });
}
