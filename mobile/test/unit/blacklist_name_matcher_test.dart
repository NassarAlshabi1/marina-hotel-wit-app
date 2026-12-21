import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/blacklist_name_matcher.dart';

/// عقد محرك Blacklist النهائي الموحّد حرفيًا مع Kotlin — أمثلة
/// المالك حرفيًا أولًا، ثم الفعّال/الندرة/الأوزان/التقريب.
void main() {
  BlacklistMatchResult match(
    String blacklist,
    String booking, {
    String? blacklistNationalId,
    String? bookingNationalId,
    String? blacklistPhone,
    String? bookingPhone,
    bool additionalInfoMatch = false,
  }) => BlacklistNameMatcher.match(
    blacklistName: blacklist,
    bookingName: booking,
    blacklistNationalId: blacklistNationalId,
    bookingNationalId: bookingNationalId,
    blacklistPhone: blacklistPhone,
    bookingPhone: bookingPhone,
    additionalInfoMatch: additionalInfoMatch,
  );

  group('أمثلة المالك الثلاثة حرفيًا', () {
    test('أول+ثانٍ = تنبيه مراجعة', () {
      final r = match('محمد أحمد صالح القحطاني', 'محمد أحمد علي العريقي');
      expect(r.matchedCount, 2);
      expect(r.level, BlacklistMatchLevel.review);
      expect(r.shouldAlert, isTrue);
      expect(
        r.matchedParts.map((c) => c.part).toSet(),
        {BlacklistNamePart.first, BlacklistNamePart.second},
      );
      expect(
        r.differingParts.map((c) => c.part).toSet(),
        {BlacklistNamePart.third, BlacklistNamePart.surname},
      );
      // أوزان موحّدة: محمد أول فائق الشيوع 1.0×0.6 + أحمد ثانٍ 1.2×0.6.
      expect(r.score, closeTo(1.32, 1e-9));
      expect(r.effectiveCount, 2.0);
    });

    test('ثانٍ+لقب = تنبيه مراجعة (لا يرتفع رغم وزن اللقب)', () {
      final r = match(
        'علي عبدالله محمد القحطاني',
        'خالد عبدالله صالح القحطاني',
      );
      expect(r.matchedCount, 2);
      expect(r.level, BlacklistMatchLevel.review);
      expect(
        r.matchedParts.map((c) => c.part).toSet(),
        {BlacklistNamePart.second, BlacklistNamePart.surname},
      );
      // عبدالله ثانٍ فائق الشيوع 1.2×0.6 + لقب 2.0 — أعلى من مثال
      // الأول+الثاني رغم تساوي المستوى (ترتيب الندرة).
      expect(r.score, closeTo(2.72, 1e-9));
    });

    test('ثلاثة أجزاء = مرتفع', () {
      final r = match('أحمد سالم محمد العريقي', 'أحمد خالد محمد العريقي');
      expect(r.matchedCount, 3);
      expect(r.level, BlacklistMatchLevel.high);
    });
  });

  group('التصنيف الأساسي', () {
    test('أربعة أجزاء = مرتفع جدًا', () {
      final r = match('محمد أحمد صالح القحطاني', 'محمد احمد صالح القحطاني');
      expect(r.matchedCount, 4);
      expect(r.level, BlacklistMatchLevel.veryHigh);
      expect(r.differingParts, isEmpty);
    });

    test('أول+لقب يكفي للمراجعة', () {
      final r = match('محمد أحمد صالح القحطاني', 'محمد خالد علي القحطاني');
      expect(r.matchedCount, 2);
      expect(r.level, BlacklistMatchLevel.review);
      expect(r.shouldAlert, isTrue);
    });

    test('ثالث+لقب موضعيًا = مراجعة بوزن ندرة أعلى (الفعّال يحسم)', () {
      final r = match('محمد أحمد صالح القحطاني', 'خالد سالم صالح القحطاني');
      expect(r.matchedCount, 2);
      // صالح ثالث فائق الشيوع 1.5×0.6 + لقب 2.0.
      expect(r.score, closeTo(2.9, 1e-9));
      expect(r.level, BlacklistMatchLevel.review);
    });

    test('جزء واحد مؤشر ضعيف لا تنبيه إلا بمعلومة إضافية', () {
      final weak = match('محمد أحمد صالح القحطاني', 'محمد خالد علي العريقي');
      expect(weak.matchedCount, 1);
      expect(weak.level, BlacklistMatchLevel.weak);
      expect(weak.shouldAlert, isFalse);
      final boosted = match(
        'محمد أحمد صالح القحطاني',
        'محمد خالد علي العريقي',
        additionalInfoMatch: true,
      );
      // معلومة إضافية تُعامل كهاتف: جزء+هاتف = مرتفع مفسَّر.
      expect(boosted.level, BlacklistMatchLevel.high);
      expect(boosted.shouldAlert, isTrue);
      expect(boosted.reasons, contains('جزء اسم واحد + هاتف مطابق'));
    });

    test('لا تطابق', () {
      final r = match('محمد أحمد صالح القحطاني', 'خالد سالم علي العريقي');
      expect(r.matchedCount, 0);
      expect(r.level, BlacklistMatchLevel.none);
      expect(r.shouldAlert, isFalse);
    });

    test('التكرار لا يُحتسب مرتين', () {
      final r = match('محمد محمد محمد القحطاني', 'محمد خالد علي العريقي');
      expect(r.matchedCount, 1);
      expect(r.shouldAlert, isFalse);
    });

    test('الملخص يعرض المتطابق والمختلف وإخلاء المسؤولية', () {
      final r = match('محمد أحمد صالح القحطاني', 'محمد أحمد علي العريقي');
      expect(r.summary(), contains('تنبيه للمراجعة'));
      expect(r.summary(), contains('الاسم الأول'));
      expect(r.summary(), contains('اللقب'));
      expect(r.summary(), contains('ليس إثباتًا للهوية'));
    });
  });

  group('التطبيع العربي', () {
    test('همزات وتاء مربوطة وألف مقصورة وتشكيل', () {
      final r = match('أحمد فاطمة موسىٰ الحداد', 'احمد فاطمه موسي الحداد');
      expect(r.matchedCount, 4);
    });

    test('عبد الله / عبدالله وعبد الرحمن', () {
      expect(
        match(
          'علي عبد الله محمد القحطاني',
          'علي عبدالله صالح القحطاني',
        ).matchedCount,
        3,
      );
      expect(
        match(
          'عبد الرحمن محمد سالم الحداد',
          'عبدالرحمن محمد خالد الحداد',
        ).matchedCount,
        3,
      );
    });

    test('أبو بكر مركّبًا ومفصولًا', () {
      final r = match('أبو بكر محمد سالم الحداد', 'ابوبكر محمد خالد الحداد');
      expect(r.matchedCount, 3);
    });

    test('نور الدين مركّبًا ومفصولًا', () {
      final r = match(
        'نور الدين محمد سالم الحداد',
        'نورالدين محمد خالد الحداد',
      );
      expect(r.matchedCount, 3);
      expect(r.level, BlacklistMatchLevel.high);
    });

    test('حذف بن/ابن', () {
      final r = match('محمد بن عبدالله القحطاني', 'محمد عبدالله صالح القحطاني');
      expect(r.matchedCount, 3);
      expect(
        BlacklistNameMatcher.tokens('محمد ابن عبدالله'),
        ['محمد', 'عبدالله'],
      );
    });

    test('إسقاط ال من اللقب فقط', () {
      final surname = match(
        'محمد أحمد صالح القحطاني',
        'محمد أحمد علي قحطاني',
      );
      expect(surname.matchedCount, 3);
      // العلي اسمًا أول لا يُجرَّد فيقابل علي.
      final first = match('العلي محمد سالم الحداد', 'علي محمد خالد الحداد');
      expect(first.matchedCount, 2);
      expect(
        first.matchedParts.map((c) => c.part),
        isNot(contains(BlacklistNamePart.first)),
      );
    });

    test('إلياس استثناء: لا يُجرَّد إلى ياس', () {
      final r = match('محمد سالم خالد إلياس', 'محمد سالم علي ياس');
      expect(r.matchedCount, 2);
      expect(
        r.differingParts.map((c) => c.part),
        contains(BlacklistNamePart.surname),
      );
      final same = match('إلياس محمد سالم الحداد', 'الياس محمد خالد الحداد');
      expect(same.matchedCount, 3);
    });
  });

  group('مسافة تحرير مقيدة — أزواج سلبية', () {
    // الاسم الأول مختلف في كل زوج وبقية الأجزاء متطابقة: العدد 3 لا 4.
    const negatives = <(String, String)>[
      ('محمد أحمد صالح القحطاني', 'محمود أحمد صالح القحطاني'),
      ('أحمد سالم محمد العريقي', 'محمد سالم محمد العريقي'),
      ('حسن علي محمد القحطاني', 'حسين علي محمد القحطاني'),
      ('عمر خالد سالم العريقي', 'عمرو خالد سالم العريقي'),
      ('خالد سالم محمد العريقي', 'خالدة سالم محمد العريقي'),
    ];
    for (final (blacklist, booking) in negatives) {
      test('$blacklist × $booking', () {
        final r = match(blacklist, booking);
        expect(r.matchedCount, 3);
        expect(
          r.differingParts.map((c) => c.part),
          contains(BlacklistNamePart.first),
        );
      });
    }

    test('سالم/سليم لا يُقرَّبان (طول قصير)', () {
      final r = match('خالد سالم محمد العريقي', 'خالد سليم محمد العريقي');
      expect(r.matchedCount, 3);
    });

    test('اختلاف إملائي بسيط حقيقي يُقرَّب في الثالث واللقب فقط', () {
      final surname = match(
        'محمد أحمد صالح القحطاني',
        'محمد أحمد صالح القحطانيي',
      );
      expect(surname.matchedCount, 4);
      expect(surname.matchedParts.any((c) => c.fuzzy), isTrue);
      expect(
        match('محمد أحمد ناصر الحداد', 'محمد أحمد ناصير الحداد').matchedCount,
        4,
      );
      // الأول تام فقط: ناصر/ناصير أولًا لا يُقرَّب.
      final first = match('ناصر أحمد سالم الحداد', 'ناصير أحمد سالم الحداد');
      expect(first.matchedCount, 3);
      expect(
        first.differingParts.map((c) => c.part),
        contains(BlacklistNamePart.first),
      );
      // الثاني تام فقط أيضًا.
      final second = match('محمد ناصر سالم الحداد', 'محمد ناصير سالم الحداد');
      expect(second.matchedCount, 3);
      expect(
        second.differingParts.map((c) => c.part),
        contains(BlacklistNamePart.second),
      );
    });

    test('منع تغيير الحرف الأول', () {
      expect(
        BlacklistNameMatcher.similarParts(
          'احمد',
          BlacklistNamePart.first,
          'محمد',
          BlacklistNamePart.first,
        ),
        isFalse,
      );
    });
  });

  group('أسماء 2/3/5 أجزاء — نسبة المتاح', () {
    test('جزآن (أول+لقب) ضد رباعي = مراجعة', () {
      final r = match('علي القحطاني', 'علي محمد صالح القحطاني');
      expect(r.matchedCount, 2);
      expect(r.availableCount, 2);
      expect(r.level, BlacklistMatchLevel.review);
    });

    test('2/2 كامل موضعي = مرتفع (اكتمال الاسم)', () {
      final r = match('علي القحطاني', 'علي القحطاني');
      expect(r.matchedCount, 2);
      expect(r.level, BlacklistMatchLevel.high);
    });

    test('2/2 معكوس الترتيب = مراجعة', () {
      final r = match('أحمد محمد', 'محمد أحمد');
      expect(r.matchedCount, 2);
      expect(r.crossPositionCount, 2);
      expect(r.level, BlacklistMatchLevel.review);
    });

    test('ثنائي بثانٍ معروف ضد رباعي = مراجعة موضعية', () {
      final r = match('محمد أحمد', 'محمد أحمد صالح القحطاني');
      expect(r.matchedCount, 2);
      expect(r.crossPositionCount, 0);
      expect(r.level, BlacklistMatchLevel.review);
      expect(
        BlacklistNameMatcher.rolesForTokens(['محمد', 'احمد']),
        [BlacklistNamePart.first, BlacklistNamePart.second],
      );
      expect(
        BlacklistNameMatcher.rolesForTokens(['محمد', 'القحطاني']),
        [BlacklistNamePart.first, BlacklistNamePart.surname],
      );
    });

    test('ثلاثي كامل التطابق = مرتفع جدًا', () {
      final r = match('أحمد محمد العريقي', 'أحمد محمد العريقي');
      expect(r.matchedCount, 3);
      expect(r.level, BlacklistMatchLevel.veryHigh);
    });

    test('3 مقابل 4 بثالث موضعي = مرتفع', () {
      final r = match('أحمد محمد صالح', 'أحمد محمد صالح القحطاني');
      expect(r.matchedCount, 3);
      expect(r.crossPositionCount, 0);
      expect(r.level, BlacklistMatchLevel.high);
    });

    test('ثلاثي ضد رباعي بجزء عبر المواضع ينزل لمراجعة (فعّال 2.5)', () {
      final r = match('أحمد محمد العريقي', 'أحمد خالد محمد العريقي');
      expect(r.matchedCount, 3);
      expect(r.crossPositionCount, 1);
      expect(r.effectiveCount, 2.5);
      expect(r.level, BlacklistMatchLevel.review);
    });

    test('خماسي كامل = مرتفع جدًا، وباختلاف واحد يبقى مرتفعًا جدًا', () {
      expect(
        match(
          'محمد أحمد صالح سالم القحطاني',
          'محمد أحمد صالح سالم القحطاني',
        ).level,
        BlacklistMatchLevel.veryHigh,
      );
      final r = match(
        'محمد أحمد صالح سالم القحطاني',
        'محمد أحمد صالح خالد القحطاني',
      );
      expect(r.matchedCount, 4);
      expect(r.availableCount, 5);
      expect(r.level, BlacklistMatchLevel.veryHigh);
    });

    test('اسم من جزء واحد = مؤشر ضعيف فقط', () {
      final r = match('قحطاني', 'محمد أحمد صالح القحطاني');
      expect(r.matchedCount, 1);
      expect(r.level, BlacklistMatchLevel.weak);
      expect(r.shouldAlert, isFalse);
    });
  });

  group('عبر المواضع مخفّضة مع عرض الموضعين', () {
    test('جزآن عبر المواضع وحدهما = ضعيف لا تنبيه (فعّال 1)', () {
      final r = match('محمد أحمد صالح القحطاني', 'أحمد محمد علي العريقي');
      expect(r.matchedCount, 2);
      expect(r.crossPositionCount, 2);
      expect(r.effectiveCount, 1.0);
      expect(r.level, BlacklistMatchLevel.weak);
      expect(r.shouldAlert, isFalse);
      // كلٌّ: أقصى وزن دور 1.2 × فائق شيوع 0.6 × عبر مواضع 0.7.
      expect(r.score, closeTo(1.008, 1e-9));
      expect(r.matchedParts.every((c) => c.crossPosition), isTrue);
      final first = r.matchedParts.firstWhere(
        (c) => c.part == BlacklistNamePart.first,
      );
      expect(first.bookingPartRole, BlacklistNamePart.second);
    });

    test('خلط كامل للاسم الرباعي = ضعيف (3 عبر المواضع، فعّال 1.5)', () {
      // القحطاني أولًا لا تُسقط منه «ال» فلا يقابل اللقب قحطاني.
      final r = match('محمد أحمد صالح القحطاني', 'القحطاني صالح أحمد محمد');
      expect(r.matchedCount, 3);
      expect(r.crossPositionCount, 3);
      expect(r.effectiveCount, 1.5);
      expect(r.level, BlacklistMatchLevel.weak);
      expect(r.shouldAlert, isFalse);
      expect(r.summary(), contains('تطابق عبر المواضع'));
    });

    test('تبديل الأول والثاني مع بقاء الثالث واللقب = مرتفع (فعّال 3)', () {
      final r = match('محمد أحمد صالح القحطاني', 'أحمد محمد صالح القحطاني');
      expect(r.matchedCount, 4);
      expect(r.crossPositionCount, 2);
      expect(r.level, BlacklistMatchLevel.high);
    });
  });

  group('هوية وهاتف مستقلان', () {
    test('هوية مطابقة وحدها = مرتفع جدًا بسبب صريح', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistNationalId: '123456789',
        bookingNationalId: '123 456 789',
      );
      expect(r.matchedCount, 0);
      expect(r.identityMatch, isTrue);
      expect(r.level, BlacklistMatchLevel.veryHigh);
      expect(r.shouldAlert, isTrue);
      expect(r.reasons, contains('رقم هوية مطابق'));
    });

    test('هوية بأرقام مشرقية وفواصل', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistNationalId: '١٢٣٤٥٦٧٨٩',
        bookingNationalId: '123-456-789',
      );
      expect(r.identityMatch, isTrue);
    });

    test('هوية قصيرة جدًا ليست دليلًا (العتبة ≥4)', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistNationalId: '123',
        bookingNationalId: '123',
      );
      expect(r.identityMatch, isFalse);
      expect(r.shouldAlert, isFalse);
      final four = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistNationalId: '12-34',
        bookingNationalId: '١٢٣٤',
      );
      expect(four.identityMatch, isTrue);
      expect(four.level, BlacklistMatchLevel.veryHigh);
    });

    test('هاتف مطابق وحده = مرتفع بسبب صريح', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistPhone: '+967 777 123 456',
        bookingPhone: '0777123456',
      );
      expect(r.phoneMatch, isTrue);
      expect(r.level, BlacklistMatchLevel.high);
      expect(r.reasons, contains('هاتف مطابق'));
    });

    test('صيغ الهاتف: 00967 وأرقام مشرقية وبدون مقدمة', () {
      for (final variant in [
        '00967777123456',
        '967777123456',
        '777123456',
        '٧٧٧١٢٣٤٥٦',
        '+٩٦٧ ٧٧٧ ١٢٣ ٤٥٦',
      ]) {
        expect(
          BlacklistNameMatcher.normalizePhone(variant),
          '967777123456',
          reason: variant,
        );
      }
    });

    test('هاتف مختلف لا يرفع المستوى', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'محمد خالد علي العريقي',
        blacklistPhone: '777123456',
        bookingPhone: '777999888',
      );
      expect(r.phoneMatch, isFalse);
      expect(r.level, BlacklistMatchLevel.weak);
      expect(r.shouldAlert, isFalse);
    });

    test('هاتف قصير لا يطابق أبدًا (العتبة ≥9 بعد التطبيع)', () {
      expect(BlacklistNameMatcher.normalizePhone('12345'), isNull);
      expect(BlacklistNameMatcher.normalizePhone('77123456'), isNull);
      final r = match(
        'محمد أحمد صالح القحطاني',
        'خالد سالم علي العريقي',
        blacklistPhone: '12345',
        bookingPhone: '12345',
      );
      expect(r.phoneMatch, isFalse);
      expect(r.shouldAlert, isFalse);
    });

    test('جزآن فأكثر + هاتف يرفع درجة', () {
      final two = match(
        'محمد أحمد صالح القحطاني',
        'محمد أحمد علي العريقي',
        blacklistPhone: '777123456',
        bookingPhone: '0777123456',
      );
      expect(two.nameLevel, BlacklistMatchLevel.review);
      expect(two.level, BlacklistMatchLevel.high);
      final three = match(
        'أحمد سالم محمد العريقي',
        'أحمد خالد محمد العريقي',
        blacklistPhone: '777123456',
        bookingPhone: '+967777123456',
      );
      expect(three.nameLevel, BlacklistMatchLevel.high);
      expect(three.level, BlacklistMatchLevel.veryHigh);
    });

    test('جزء واحد + هاتف = مرتفع مفسَّر لا ضعيف غامض', () {
      final r = match(
        'محمد أحمد صالح القحطاني',
        'محمد خالد علي العريقي',
        blacklistPhone: '777123456',
        bookingPhone: '777123456',
      );
      expect(r.matchedCount, 1);
      expect(r.level, BlacklistMatchLevel.high);
      expect(r.reasons, contains('جزء اسم واحد + هاتف مطابق'));
    });
  });

  group('لاتيني ونقحرة', () {
    test('Mohamed/Mohammed/محمد تتطابق عبر النقحرة', () {
      final r = match(
        'Mohammed Ahmed Saleh Qahtani',
        'Mohamed Ahmed Khaled Qahtani',
      );
      expect(r.matchedCount, 3);
      expect(r.level, BlacklistMatchLevel.high);
    });

    test('لاتيني ضد عربي: القاموس المحدود يكمل الأربعة', () {
      final r = match(
        'Mohammed Ahmed Saleh Alqahtani',
        'محمد أحمد صالح القحطاني',
      );
      expect(r.matchedCount, 4);
      expect(r.level, BlacklistMatchLevel.veryHigh);
      final muhammad = match('Muhammad Abdullah', 'محمد عبدالله');
      expect(muhammad.matchedCount, 2);
      // النقحرة لا تقرّب محمد من محمود.
      final notMahmoud = match(
        'Mohammed سالم علي القحطاني',
        'محمود سالم علي القحطاني',
      );
      expect(notMahmoud.matchedCount, 3);
    });

    test('لقب لاتيني معروف بالقاموس (Alqahtani = Qahtani)', () {
      final r = match(
        'Mohamed Ahmed Saleh Alqahtani',
        'Mohamed Ahmed Khaled Qahtani',
      );
      expect(r.matchedCount, 3);
      expect(
        r.matchedParts.map((c) => c.part),
        contains(BlacklistNamePart.surname),
      );
    });

    test('Ahmed/Mohamed زوج سلبي عبر النقحرة أيضًا', () {
      final r = match(
        'Ahmed Salem Mohamed Alariqi',
        'محمد سالم محمد العريقي',
      );
      expect(r.matchedCount, 3);
      expect(
        r.differingParts.map((c) => c.part),
        contains(BlacklistNamePart.first),
      );
    });
  });

  group('توحيد Kotlin — ندرة وتقريب و«ال»', () {
    test('جزآن فائقا الشيوع ثانٍ+ثالث وحدهما ينزلان لضعيف', () {
      final r = match('خالد محمد أحمد العريقي', 'سالم محمد أحمد القحطاني');
      expect(r.matchedCount, 2);
      expect(r.level, BlacklistMatchLevel.weak);
      expect(r.shouldAlert, isFalse);
    });

    test('أول+ثانٍ موضعيان فائقا الشيوع يبقيان مراجعة (مثال المالك)', () {
      final r = match('محمد أحمد صالح القحطاني', 'محمد أحمد علي العريقي');
      expect(r.level, BlacklistMatchLevel.review);
    });

    test('أزواج معروفة لا تُقرَّب في الثالث أيضًا', () {
      final r = match('خالد سالم محمد العريقي', 'خالد سالم محمود العريقي');
      expect(r.matchedCount, 3);
      expect(
        r.differingParts.map((c) => c.blacklistPart),
        contains('محمد'),
      );
      final salem = match('خالد علي سالم العريقي', 'خالد علي سليم العريقي');
      expect(salem.matchedCount, 3);
    });

    test('تقريب لقب محروس بعلامة fuzzy ووزن ×0.8', () {
      final r = match('خالد سالم علي الشمري', 'خالد سالم علي الشميري');
      expect(r.matchedCount, 4);
      final surname = r.matchedParts.firstWhere(
        (c) => c.part == BlacklistNamePart.surname,
      );
      expect(surname.fuzzy, isTrue);
      // خالد 0.6 + سالم ثانٍ 1.2×0.6 + علي ثالث 1.5×0.6 + لقب 2.0×0.8.
      expect(r.score, closeTo(0.6 + 0.72 + 0.9 + 1.6, 1e-9));
    });

    test('مسافة 2 مسموحة عند طول أقصر ≥8 في اللقب فقط', () {
      final r = match(
        'محمد أحمد صالح الحضرماوتي',
        'محمد أحمد صالح الحضرماوتييي',
      );
      expect(r.matchedCount, 4);
      expect(r.matchedParts.any((c) => c.fuzzy), isTrue);
    });

    test('«ال» لا تُسقط إن بقي أقل من 3 أحرف ولا من الأول', () {
      final surname = match('محمد أحمد صالح البر', 'محمد أحمد خالد بر');
      expect(
        surname.differingParts.map((c) => c.part),
        contains(BlacklistNamePart.surname),
      );
      final first = match('الحسن محمد صالح القحطاني', 'حسن محمد صالح القحطاني');
      expect(first.matchedCount, 3);
      expect(
        first.matchedParts.map((c) => c.part),
        isNot(contains(BlacklistNamePart.first)),
      );
    });

    test('ترتيب الأوزان: لقب+ثانٍ أعلى من أول+ثانٍ فائقي الشيوع', () {
      final common = match('محمد أحمد صالح القحطاني', 'محمد أحمد علي العريقي');
      final surname = match(
        'علي عبدالله محمد القحطاني',
        'خالد عبدالله صالح القحطاني',
      );
      expect(surname.score, greaterThan(common.score));
    });
  });

  group('أدوات العرض ومنع التكرار', () {
    test('مفتاح منع التكرار بالUUID', () {
      expect(
        BlacklistNameMatcher.dedupeKey('booking-uuid', 'blacklist-uuid'),
        'blacklist-alert:booking-uuid:blacklist-uuid',
      );
    });

    test('بصمة الاسم ثابتة وتتغير بتغير الاسم لا بصيغته', () {
      expect(
        BlacklistNameMatcher.nameFingerprint('محمد أحمد القحطاني'),
        BlacklistNameMatcher.nameFingerprint('محمد احمد قحطاني'),
      );
      expect(
        BlacklistNameMatcher.nameFingerprint('محمد أحمد القحطاني'),
        isNot(BlacklistNameMatcher.nameFingerprint('خالد أحمد القحطاني')),
      );
    });

    test('إخفاء جزئي عن غير المدير/المشرف', () {
      expect(
        BlacklistNameMatcher.maskSensitive(
          '123456789',
          canViewFull: false,
        ),
        '•••789',
      );
      expect(
        BlacklistNameMatcher.maskSensitive('123456789', canViewFull: true),
        '123456789',
      );
      expect(
        BlacklistNameMatcher.maskReason('مطلوب أمني', canViewFull: false),
        isNot(contains('مطلوب')),
      );
      expect(
        BlacklistNameMatcher.maskReason('مطلوب أمني', canViewFull: true),
        'مطلوب أمني',
      );
    });
  });
}
