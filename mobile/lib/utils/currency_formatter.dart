import 'package:intl/intl.dart';

/// دوال تنسيق الأرقام المالية (بدون رموز عملة)
class CurrencyFormatter {
  static final NumberFormat _intFormatter = NumberFormat('#,##0', 'en_US');
  static final NumberFormat _decimalFormatter = NumberFormat(
    '#,##0.00',
    'en_US',
  );

  /// معالجة المبلغ المالي: **اقتطاع الكسور (بدون تقريب)**.
  ///
  /// سياسة الفندق: لا نتعامل بالكسور العشرية إطلاقاً، ولا نُقرّب لأعلى.
  /// نُقتطع الكسور نحو الصفر (truncation towards zero):
  ///   - الموجب: floor  →  1000.99 → 1000، 1000.5 → 1000
  ///   - السالب: ceil   →  -500.5  → -500
  /// هذا يضمن عدم إضافة أي مبلغ على فاتورة النزيل نتيجة التقريب.
  static int _roundAmount(double amount) {
    // NaN/Infinity من بيانات قديمة أو لصق طويل: floor/ceil
    // يرميان UnsupportedError — العرض صفر لا انهيار شاشة.
    if (!amount.isFinite) return 0;
    if (amount >= 0) {
      return amount.floor();
    }
    return amount.ceil();
  }

  /// قيمة مالية آمنة: غير المنتهية (NaN/Infinity من بيانات قديمة
  /// أو قسمة على صفر أو لصق طويل) تصبح صفراً بدل انهيار
  /// round/truncate/toInt بـ UnsupportedError في أي مسار مال.
  /// المبالغ الصحيحة تمرّ كما هي حرفياً.
  static double finiteOrZero(num amount) =>
      amount.isFinite ? amount.toDouble() : 0;

  /// اقتطاع آمن إلى int نحو الصفر — بديل `.truncate()`/`.toInt()`
  /// المباشرين على مبالغ قد تكون غير منتهية.
  static int truncateToInt(num amount) =>
      amount.isFinite ? amount.truncate() : 0;

  /// تقريب آمن إلى int — بديل `.round()` المباشر على مبالغ قد
  /// تكون غير منتهية. المبالغ الصحيحة تُقرَّب كما كانت تماماً.
  static int roundToInt(num amount) => amount.isFinite ? amount.round() : 0;

  /// اقتطاع مبلغ إلى ريالات صحيحة نحو الصفر — السياسة الموحدة لكل
  /// التقارير والرواتب والديون (لا تقريب لأعلى أبداً).
  static double truncateAmount(num amount) =>
      amount.isFinite ? amount.truncateToDouble() : 0;

  /// نسبة مئوية صحيحة بالاقتطاع نحو الصفر، بلا كسور.
  static int truncatePercent(num percent) =>
      percent.isFinite ? percent.truncate() : 0;

  /// نسبة مئوية صحيحة بالتقريب لأقرب عدد — مطابقة Kotlin
  /// `CurrencyFormatter.formatPercent` (%.0f): 99.6 ← «100%» لا
  /// اقتطاع 99، وبلا كسور عشرية ولا «-0%».
  static String formatPercent(num percent) =>
      '${percent.isFinite ? percent.round() : 0}%';

  /// [part] كنسبة صحيحة مقربة من [whole]؛ «0%» عند whole <= 0
  /// (مطابقة Kotlin `formatPercentOf`).
  static String formatPercentOf(num part, num whole) =>
      whole > 0 ? formatPercent(part / whole * 100) : '0%';

  /// نسبة/معدل صحيح مقرب بلا علامة % (Kotlin `formatRatio`).
  static String formatRatio(num ratio) =>
      '${ratio.isFinite ? ratio.round() : 0}';

  /// تنسيق المبلغ بالفواصل فقط (5,000)، وفق سياسة الفندق بدون كسور.
  ///
  /// `showDecimals` متروك للتوافق مع الاستدعاءات القديمة، لكنه لا يغيّر
  /// النتيجة؛ المبالغ تعرض دائماً كأعداد صحيحة.
  static String formatCurrency(double amount, {bool showDecimals = false}) {
    return _intFormatter.format(_roundAmount(amount));
  }

  /// تنسيق المبلغ بالفواصل — مرادف لـ formatCurrency (للحفاظ على التوافق)
  static String formatAmount(double amount, {bool showDecimals = false}) =>
      formatCurrency(amount, showDecimals: showDecimals);

  /// تنسيق المبلغ بالفواصل — مرادف لـ formatCurrency (للحفاظ على التوافق)
  static String formatCurrencyEnglish(
    double amount, {
    bool showDecimals = false,
  }) => formatCurrency(amount, showDecimals: showDecimals);

  /// تنسيق المبلغ للعرض — مرادف لـ formatCurrency
  static String formatForDisplay(double amount, {bool showDecimals = false}) =>
      formatCurrency(amount, showDecimals: showDecimals);

  /// تنسيق المبلغ للرسائل — مرادف لـ formatCurrency
  static String formatForMessage(double amount, {bool showDecimals = false}) =>
      formatCurrency(amount, showDecimals: showDecimals);

  /// تحويل المبلغ من النص إلى رقم.
  ///
  /// نُطبِّق نفس سياسة الاقتطاع للمبالغ المالية (بدون كسور عشرية):
  /// `parseAmount('1000.5')` يُرجع 1000 و `parseAmount('1999.99')` يُرجع 1999.
  /// هذا يضمن تطابق القيمة المُدخلة مع القيمة المعروضة في [formatAmount].
  /// نقاط متعددة بصيغة آلاف صحيحة (1.000.000) فاصلة آلاف لا
  /// عشرية. نقطة واحدة تبقى عشرية تُقتطع (100.5 ← 100 و
  /// 42.900 ← 42) التزاماً بسياسة الريالات الصحيحة، ومتعددة
  /// بصيغة غير صحيحة (1.00.000) ليست آلافاً فتُعامل بالأولى.
  static final RegExp thousandsDotsPattern = RegExp(
    r'^-?\d{1,3}(\.\d{3}){2,}$',
  );

  static double? parseAmount(String text) {
    var cleanText = text.trim();

    cleanText = cleanText
        .replaceAll('٬', '')
        .replaceAll('،', '')
        .replaceAll(',', '')
        .replaceAll('٫', '.');

    const digitMap = {
      '٠': '0',
      '١': '1',
      '٢': '2',
      '٣': '3',
      '٤': '4',
      '٥': '5',
      '٦': '6',
      '٧': '7',
      '٨': '8',
      '٩': '9',
      '۰': '0',
      '۱': '1',
      '۲': '2',
      '۳': '3',
      '۴': '4',
      '۵': '5',
      '۶': '6',
      '۷': '7',
      '۸': '8',
      '۹': '9',
    };

    cleanText = cleanText.split('').map((ch) => digitMap[ch] ?? ch).join();

    // 1.000.000 ← 1000000 (آلاف)، بعد تحويل الأرقام العربية
    // وقبل double.tryParse الذي يرفض النقاط المتعددة أصلاً.
    if (thousandsDotsPattern.hasMatch(cleanText)) {
      cleanText = cleanText.replaceAll('.', '');
    }

    final parsed = double.tryParse(cleanText);
    // 'NaN'/'Infinity'/'1e999' ولصق مئات الأرقام تُقرأ غير
    // منتهية — ليست مبلغاً، فتُرفض null لا تنهار بالاقتطاع.
    if (parsed == null || !parsed.isFinite) {
      return null;
    }
    // اقتطاع الكسور — لا نتعامل بالكسور العشرية (مثال: 1000.5 → 1000، 1999.99 → 1999).
    return _roundAmount(parsed).toDouble();
  }

  /// إنشاء NumberFormat للاستخدام المتكرر.
  static NumberFormat get defaultFormatter => _intFormatter;

  /// متاح للتوافق مع الإصدارات السابقة، ولا ينبغي استخدامه لعرض مبالغ الفندق.
  static NumberFormat get decimalFormatter => _decimalFormatter;
}
