// استعادة SQLite مباشرة: إثبات فعلي بعد إعادة الفتح،
// وتراجع كامل للأصلي عند فشل الإثبات دون حذف أي ملف.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/sqlite_backup_restore.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  sqflite.databaseFactory = databaseFactoryFfi;

  late Directory tempDir;
  late String dstPath;

  Future<void> makeDb(String path, String marker, {bool marina = true}) async {
    final db = await sqflite.openDatabase(path, singleInstance: false);
    try {
      if (marina) {
        await db.execute(
          'CREATE TABLE rooms (id INTEGER PRIMARY KEY, marker TEXT)',
        );
        await db.execute('CREATE TABLE bookings (id INTEGER PRIMARY KEY)');
        await db.insert('rooms', {'marker': marker});
      } else {
        await db.execute('CREATE TABLE other (id INTEGER PRIMARY KEY)');
      }
    } finally {
      await db.close();
    }
  }

  Future<String?> readMarker(String path) async {
    final db = await sqflite.openDatabase(
      path,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final rows = await db.query('rooms');
      return rows.isEmpty ? null : rows.first['marker'] as String?;
    } finally {
      await db.close();
    }
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('marina_restore_proof_');
    await databaseFactoryFfi.setDatabasesPath(tempDir.path);
    dstPath = p.join(tempDir.path, SqliteBackupRestore.kDefaultDbFileName);
    await makeDb(dstPath, 'original');
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('استعادة سليمة تُثبت وتُثبّت، والأصلي محفوظ pre_restore', () async {
    final source = p.join(tempDir.path, 'source.db');
    await makeDb(source, 'restored');
    var reopens = 0;
    await SqliteBackupRestore.restoreDatabase(
      source,
      reopenCallback: () async => reopens++,
    );
    expect(reopens, 1);
    expect(await readMarker(dstPath), 'restored');
    expect(await readMarker('$dstPath.pre_restore'), 'original');
  });

  test('ملف غريب سليم SQLite يفشل الإثبات ويرجع الأصلي كاملاً', () async {
    final source = p.join(tempDir.path, 'foreign.db');
    await makeDb(source, 'foreign', marina: false);
    var reopens = 0;
    await expectLater(
      SqliteBackupRestore.restoreDatabase(
        source,
        reopenCallback: () async => reopens++,
      ),
      throwsA(isA<StateError>()),
    );
    // إعادة فتح للمستعادة ثم للأصلي بعد التراجع.
    expect(reopens, 2);
    expect(await readMarker(dstPath), 'original');
    // الفاشلة محفوظة جانباً لا محذوفة، والمصدر لم يُمسّ.
    final failed = tempDir
        .listSync()
        .where((e) => e.path.contains('failed_restore'))
        .toList();
    expect(failed, isNotEmpty);
    expect(File(source).existsSync(), isTrue);
  });
}
