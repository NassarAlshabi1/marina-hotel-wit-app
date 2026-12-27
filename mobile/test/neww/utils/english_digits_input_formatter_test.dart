import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/utils/english_digits_input_formatter.dart';

void main() {
  const formatter = EnglishDigitsInputFormatter();

  test('يحوّل الأرقام العربية والفارسية إلى أرقام إنجليزية', () {
    final result = formatter.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: '١٢۳٤'),
    );

    expect(result.text, '1234');
  });

  test('يحذف الحروف والفواصل من حقول الأعداد الصحيحة', () {
    final result = formatter.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: '12 ريالabc,٣'),
    );

    expect(result.text, '123');
  });

  test('لصق مبلغ كسري يُقتطع كسره لا يُلصق بالصحيح: 100.5 ← 100', () {
    for (final pasted in ['100.5', '100٫5', '١٠٠.٥', '1999.99']) {
      final result = formatter.formatEditUpdate(
        TextEditingValue.empty,
        TextEditingValue(text: pasted),
      );
      expect(result.text, pasted.startsWith('1999') ? '1999' : '100');
    }
  });

  test('كسر بلا صحيح يعطي فارغاً لا رقم الكسر', () {
    final result = formatter.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: '.5'),
    );

    expect(result.text, '');
  });

  test('لصق النقاط: واحدة عشرية تُقتطع ومتعددة آلاف تُجمع', () {
    String paste(String text) => formatter
        .formatEditUpdate(TextEditingValue.empty, TextEditingValue(text: text))
        .text;
    // الحالات الثلاث بقرار هندسي صريح:
    expect(paste('100.5'), '100');
    expect(paste('42.900'), '42');
    expect(paste('1.000.000'), '1000000');
    expect(paste('12.345.678'), '12345678');
    expect(paste('١.٠٠٠.٠٠٠'), '1000000');
    // متعددة بصيغة غير صحيحة: الأولى عشرية تُقتطع عندها.
    expect(paste('1.00.000'), '1');
  });

  test('يحافظ على الأرقام الإنجليزية الصالحة كما هي', () {
    final result = formatter.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: '42,900'),
    );

    expect(result.text, '42900');
  });
}
