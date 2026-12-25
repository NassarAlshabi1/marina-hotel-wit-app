/// عقد بحث المصروفات الموحّد — مصدر حقيقة واحد لقائمة المصروفات
/// وتقرير المصروفات حتى لا ينحرف البحث بين الشاشتين.
///
/// العقد: كلمات متعددة بمنطق AND (بحد أقصى 8 كلمات)، تطبيع عربي
/// للنص («احمد» تجد «أحمد»، ة/ه، ى/ي…)، وكل كلمة تطابق أيًّا من:
/// النص (الوصف + النوع + ما يضيفه المستدعي كاسم الموظف)، أو التاريخ
/// (أرقام عربية تُحوَّل للاتينية)، أو المبلغ (قراءة رقمية تدعم
/// الفواصل والأرقام العربية، بتسامح أقل من نصف ريال).
library;

import 'arabic_query.dart';

/// استعلام بحث مصروفات مُحلَّل مرة واحدة ثم يُطابَق على صفوف كثيرة.
class ExpenseSearchQuery {
  ExpenseSearchQuery._(this.tokens);

  factory ExpenseSearchQuery.parse(String? query) =>
      ExpenseSearchQuery._(tokenizeQuery(query ?? '', maxWords: 8));

  /// الكلمات المطبَّعة (AND بينها). فارغة = لا بحث، الكل يطابق.
  final List<String> tokens;

  bool get isEmpty => tokens.isEmpty;
  bool get isNotEmpty => tokens.isNotEmpty;

  /// هل يطابق صفٌّ هذا الاستعلام؟
  ///
  /// [text] النص القابل للبحث قبل التطبيع (وصف/نوع/اسم موظف…).
  /// [dateText] التاريخ كنص (yyyy-MM-dd وما يتبعه) لمطابقة كلمات التاريخ.
  /// [amount] مبلغ الصف لمطابقة كلمات المبلغ.
  bool matches({
    required String text,
    required String dateText,
    required double amount,
  }) {
    if (tokens.isEmpty) return true;
    final normalizedText = normalizeArabicForSearch(text);
    return tokens.every((token) {
      final parsedAmount = tryParseAmount(token);
      return normalizedText.contains(token) ||
          dateText.contains(_latinDigits(token)) ||
          (parsedAmount != null && (amount - parsedAmount).abs() < 0.5);
    });
  }

  /// ترشيح قائمة صفوف بهذا الاستعلام مع الحفاظ على ترتيبها.
  List<T> filter<T>(
    Iterable<T> rows, {
    required String Function(T row) textOf,
    required String Function(T row) dateTextOf,
    required double Function(T row) amountOf,
  }) {
    if (tokens.isEmpty) return rows.toList();
    return rows
        .where(
          (row) => matches(
            text: textOf(row),
            dateText: dateTextOf(row),
            amount: amountOf(row),
          ),
        )
        .toList();
  }

  static String _latinDigits(String token) => token.replaceAllMapped(
    RegExp('[٠-٩]'),
    (m) => '${'٠١٢٣٤٥٦٧٨٩'.indexOf(m[0]!)}',
  );
}
