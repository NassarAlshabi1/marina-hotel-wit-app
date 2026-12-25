import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/safe_file_name.dart';
import 'package:path/path.dart' as p;

void main() {
  group('safeFileName — تجاوز المسار', () {
    test('يأخذ آخر مقطع فقط من مسارات Unix وWindows', () {
      expect(safeFileName('../../evil.json.gz'), 'evil.json.gz');
      expect(safeFileName(r'..\..\evil.json'), 'evil.json');
      expect(safeFileName('/etc/passwd'), 'passwd');
      expect(safeFileName(r'C:\Windows\evil.dll'), 'evil.dll');
    });

    test('لا اسم مخفي ولا .. ولا رموز محظورة', () {
      expect(safeFileName('.backup.json'), 'backup.json');
      expect(safeFileName('../..', fallback: 'imported'), 'imported');
      expect(safeFileName('a:b*c?d"e<f>g|h.pdf'), 'a_b_c_d_e_f_g_h.pdf');
      expect(safeFileName('name.pdf '), 'name.pdf');
      expect(safeFileName('name...'), 'name');
    });

    test('أسماء أجهزة Windows المحجوزة تُسبق بشرطة سفلية', () {
      expect(safeFileName('CON.pdf'), '_CON.pdf');
      expect(safeFileName('nul'), '_nul');
    });

    test('الاسم العربي السليم يبقى كما هو', () {
      expect(
        safeFileName('كشف_حساب_محمد علي_101.pdf'),
        'كشف_حساب_محمد علي_101.pdf',
      );
    });
  });

  group('الاحتواء القانوني عند مصرف الكتابة', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('safe_name_');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('اسم مصنّع يكتب داخل المجلد فقط ولا يهرب لأبيه', () async {
      final imports = Directory(p.join(tempDir.path, 'imports'));
      imports.createSync();
      final target = fileWithinDirectory(imports, '../../evil.json');
      expect(p.dirname(target.path), imports.resolveSymbolicLinksSync());
      target.writeAsStringSync('x');
      expect(File(p.join(tempDir.path, 'evil.json')).existsSync(), isFalse);
      expect(target.existsSync(), isTrue);
    });

    test('رابط رمزي مزروع داخل المجلد يُرفض', () {
      final outside = File(p.join(tempDir.path, 'outside.json'))
        ..writeAsStringSync('secret');
      final imports = Directory(p.join(tempDir.path, 'imports'))..createSync();
      Link(p.join(imports.path, 'evil.json')).createSync(outside.path);
      expect(
        () => fileWithinDirectory(imports, 'evil.json'),
        throwsStateError,
      );
    });

    test('اسم مجلد أرشيف مصنّع يبقى داخل مجلد التصدير', () {
      final archive = directoryWithinDirectory(tempDir, r'..\..\outside');
      expect(p.dirname(archive.path), tempDir.resolveSymbolicLinksSync());
      expect(p.basename(archive.path), 'outside');
    });
  });
}
