import '../src/pdf/report_templates/income_expense_report_pdf.dart';

/// بناء CSV تقرير الدخل/المصروفات — مطابقة Kotlin
/// `IncomeExpenseReportViewModel.buildCsv` حرفيًا:
///
/// - BOM واحد في أول الملف (لا سطر مستقل) حتى يقرأ Excel العربية.
/// - حقول نصية مقتبسة كلها مع مضاعفة علامات الاقتباس الداخلية،
///   فلا تكسر فاصلة/سطر جديد في الوصف أعمدة الملف.
/// - المبالغ ريالات صحيحة مقتطعة (`100` لا `100.0`) في الصفوف
///   والملخص معًا.
/// - النوع `دخل`/`مصروف` فقط، والتصنيف `دفعة` للدخل و`راتب`
///   لمصروف الراتب ونوع المصروف لغيره (الراتب ليس «نوعًا»).
/// - التاريخ مفتاح اليوم الفندقي المخزّن في القيد (yyyy-MM-dd).
String buildIncomeExpenseCsv({
  required List<IncomeExpenseIncomeEntry> incomeEntries,
  required List<IncomeExpenseExpenseEntry> expenseEntries,
  required double incomeTotal,
  required double expenseTotal,
  required double salaryTotal,
  required double net,
}) {
  String field(String value) => '"${value.replaceAll('"', '""')}"';
  String money(double value) =>
      (value.isFinite ? value.truncate() : 0).toString();
  String dayKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  final rows = <({DateTime date, String line})>[
    for (final e in incomeEntries)
      (
        date: e.date,
        line: [
          field('دخل'),
          field(dayKey(e.date)),
          field(e.description),
          money(e.amount),
          field('دفعة'),
        ].join(','),
      ),
    for (final e in expenseEntries)
      (
        date: e.date,
        line: [
          field('مصروف'),
          field(dayKey(e.date)),
          field(e.description.isNotEmpty ? e.description : e.type),
          money(e.amount),
          field(e.isSalary ? 'راتب' : e.type),
        ].join(','),
      ),
  ]..sort((a, b) => a.date.compareTo(b.date));

  final buffer = StringBuffer('\uFEFF')
    ..writeln('النوع,التاريخ,الوصف,المبلغ,التصنيف');
  for (final row in rows) {
    buffer.writeln(row.line);
  }
  buffer
    ..writeln()
    ..writeln('الملخص')
    ..writeln('${field('إجمالي الدخل')},${money(incomeTotal)}')
    ..writeln('${field('إجمالي المصروفات')},${money(expenseTotal)}')
    ..writeln('${field('مصروفات الرواتب')},${money(salaryTotal)}')
    ..writeln('${field('صافي الربح')},${money(net)}');
  return buffer.toString();
}
