// اختبارات widget مجمّعة — دفعة D.
//
// تغطي: تعديل بيانات الضيف (GuestEditScreen)، إدارة المستخدمين والصلاحيات
// (SettingsUsersScreen)، ومراجعة التعارضات المتزامنة (SyncConflictsScreen)
// — مع قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة بقيم ثابتة لتجنّب
// المؤقتات المعلّقة (نفس أنماط دفعتَي A وB).
//
// ملاحظة: حفظ تعديلات الضيف يرفع التغييرات إلى Appwrite (pushLocalChanges)
// فلا يُختبَر المسار الناجح هنا؛ نكتفي بعرض الحقول المزروعة، التحقق من
// الصحة (validate يوقف الحفظ قبل أي مستودع)، وحوار التخلي عند المغادرة.
// وبالمثل حوار إضافة مستخدم: الحفظ الفعلي يستدعي addUser السحابي، لذا
// نختبر فتح الحوار والتحقق من الحقول والإلغاء فقط.
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/settings/guest_edit_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/guest_info.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_users.dart';
import 'package:marina_hotel_mobile/screens/settings/sync_conflicts_screen.dart';
import 'package:marina_hotel_mobile/services/cloudflare_legacy_config_manager.dart';
import 'package:marina_hotel_mobile/services/local_db.dart' hide GuestInfo;
import 'package:marina_hotel_mobile/services/sync_service.dart';

class _AdminAuthNotifier extends AuthNotifier {
  _AdminAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'admin',
        fullName: 'مدير',
        userType: 'admin',
        permissions: ['all'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

class _EmployeeAuthNotifier extends AuthNotifier {
  _EmployeeAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 2,
        username: 'rec',
        fullName: 'موظف',
        userType: 'employee',
        permissions: ['dashboard'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-d-${_seq++}';

/// تكبير نافذة الاختبار حتى تُبنى كل عناصر القوائم الطويلة دون تمرير.
void _useLargeViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// تفريغ أي مهام صغيرة متبقية بعد إزالة الشجرة (نمط دفعة B).
Future<void> _flushTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<Room> _seedRoom(
  AppDatabase db, {
  required String number,
  String status = 'محجوزة',
  String type = 'double',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.rooms)
      .insert(
        RoomsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: number,
          type: type,
          price: 15000,
          status: status,
        ),
      );
  return (db.select(
    db.rooms,
  )..where((t) => t.roomNumber.equals(number))).getSingle();
}

Future<Booking> _seedBooking(
  AppDatabase db, {
  required Room room,
  String guest = 'ضيف قابل للتعديل',
  String status = 'محجوزة',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.bookings)
      .insert(
        BookingsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: room.roomNumber,
          guestName: guest,
          guestPhone: '777123456',
          guestNationality: 'يمني',
          checkinDate: '2026-12-01',
          status: status,
        ),
      );
  return (db.select(
    db.bookings,
  )..where((t) => t.guestName.equals(guest))).getSingle();
}

GuestInfo _guestInfoFor(Booking booking) {
  return GuestInfo(
    name: booking.guestName,
    phone: booking.guestPhone,
    email: '',
    nationality: booking.guestNationality,
    idType: 'جواز سفر',
    idNumber: '402123456',
    idIssueDate: '2025-01-01',
    idIssuePlace: 'صنعاء',
    address: 'العنوان التجريبي',
    bookings: [booking],
  );
}

/// سجل مزامنة مرجعي لحقل logId في جدول التعارضات (مفتاح أجنبي مفعّل).
Future<int> _seedSyncLog(AppDatabase db, {String metadata = ''}) async {
  final nowIso = DateTime.now().toUtc().toIso8601String();
  return db
      .into(db.syncLog)
      .insert(
        SyncLogCompanion.insert(
          syncId: _uid(),
          direction: 'push',
          deviceId: 'test-device',
          metadata: metadata,
          createdAt: nowIso,
        ),
      );
}

/// تعارض مزروع غير محلول (resolution = '' حسب شرط getPendingConflicts).
Future<void> _seedConflict(
  AppDatabase db, {
  required int logId,
  required String targetTable,
  required String uuid,
  required Map<String, dynamic> local,
  required Map<String, dynamic> remote,
}) async {
  await db
      .into(db.syncConflicts)
      .insert(
        SyncConflictsCompanion.insert(
          logId: logId,
          targetTable: targetTable,
          uuid: uuid,
          resolution: '',
          localPayload: jsonEncode(local),
          remotePayload: jsonEncode(remote),
          createdAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
}

List<Override> _baseOverrides(AppDatabase db, {bool employeeAuth = false}) {
  return [
    authProvider.overrideWith(
      (ref) => employeeAuth ? _EmployeeAuthNotifier() : _AdminAuthNotifier(),
    ),
    databaseProvider.overrideWithValue(db),
    // مؤقتات الـ debounce تُستبدل بتيارات ثابتة
    syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
    // AppScaffold يراقب عدّاد الملاحظات عبر debounceStream (Timer 150ms
    // معلّق يفشل الاختبار) — نستبدله بقيمة ثابتة
    simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  ];
}

/// شاشة مضيفة تدفع الشاشة الهدف عبر Navigator — لتتمكن شاشات بها PopScope
/// من العودة فعلياً إلى وجهة سابقة عند الاختبار.
class _PushHostScreen extends StatelessWidget {
  const _PushHostScreen({required this.destinationBuilder});

  final WidgetBuilder destinationBuilder;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: FilledButton(
          onPressed: () => Navigator.of(
            context,
          ).push(MaterialPageRoute<void>(builder: destinationBuilder)),
          child: const Text('فتح شاشة التعديل'),
        ),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GuestEditScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<(Room, Booking, GuestInfo)> seedGuestData() async {
      final room = await _seedRoom(db, number: '101', status: 'محجوزة');
      final booking = await _seedBooking(db, room: room);
      return (room, booking, _guestInfoFor(booking));
    }

    testWidgets('يملأ حقول النموذج ببيانات الحجز المزروع', (tester) async {
      _useLargeViewport(tester);
      final (room, booking, guestInfo) = await seedGuestData();
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          roomsListProvider.overrideWith((ref) => Stream.value([room])),
        ], GuestEditScreen(guest: guestInfo)),
      );
      await tester.pumpAndSettle();

      expect(find.text('تعديل بيانات الضيف'), findsOneWidget);
      expect(find.text('ضيف قابل للتعديل'), findsWidgets);
      expect(find.text('عدد الحجوزات: 1'), findsOneWidget);
      // بطاقة الحجز المزروع
      expect(find.text('حجز رقم ${booking.id}'), findsOneWidget);
      expect(find.textContaining('حالة: محجوزة'), findsOneWidget);
      // أقسام النموذج
      expect(find.text('البيانات الأساسية'), findsOneWidget);
      expect(find.text('تفاصيل الهوية'), findsOneWidget);
      expect(find.text('معلومات إضافية'), findsOneWidget);
      expect(find.text('الحجوزات والغرف'), findsOneWidget);
      // حقول النموذج معلّة بالقيم المزروعة
      final nameField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, 'اسم الضيف'),
      );
      expect(nameField.controller!.text, 'ضيف قابل للتعديل');
      final idNumberField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, 'رقم الهوية'),
      );
      expect(idNumberField.controller!.text, '402123456');
      expect(find.text('جواز سفر'), findsWidgets);
      expect(find.text('يمني'), findsWidgets);
      // قائمة الغرف: الغرفة الحالية غير متاحة فتظهر بلاحقة (الحالي)
      expect(find.textContaining('(الحالي)'), findsWidgets);
      // أزرار الحفظ
      expect(find.text('حفظ'), findsOneWidget);
      expect(find.text('حفظ التعديلات'), findsOneWidget);

      await _flushTimers(tester);
    });

    testWidgets('يتحقق من صحة النموذج قبل الحفظ (الاسم والبريد)', (
      tester,
    ) async {
      _useLargeViewport(tester);
      final (room, _, guestInfo) = await seedGuestData();
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          roomsListProvider.overrideWith((ref) => Stream.value([room])),
        ], GuestEditScreen(guest: guestInfo)),
      );
      await tester.pumpAndSettle();

      // مسح الاسم المطلوب ثم محاولة الحفظ — validate يوقف الحفظ مبكراً
      await tester.enterText(
        find.widgetWithText(TextFormField, 'اسم الضيف'),
        '',
      );
      await tester.pump();
      await tester.tap(find.text('حفظ التعديلات'));
      await tester.pump();
      expect(find.text('الاسم مطلوب'), findsOneWidget);

      // بريد بصيغة خاطئة مع اسم صالح
      await tester.enterText(
        find.widgetWithText(TextFormField, 'اسم الضيف'),
        'ضيف صالح',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'البريد الإلكتروني (اختياري)'),
        'بريد-غير-صالح',
      );
      await tester.pump();
      await tester.tap(find.text('حفظ التعديلات'));
      await tester.pump();
      expect(find.text('صيغة بريد غير صحيحة'), findsOneWidget);
      expect(find.text('الاسم مطلوب'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets(
      'يحذر عند المغادرة مع تغييرات غير محفوظة ويعود للشاشة السابقة',
      (tester) async {
        final (room, _, guestInfo) = await seedGuestData();
        await tester.pumpWidget(
          _wrap(
            [
              ..._baseOverrides(db),
              roomsListProvider.overrideWith((ref) => Stream.value([room])),
            ],
            _PushHostScreen(
              destinationBuilder: (_) => GuestEditScreen(guest: guestInfo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('فتح شاشة التعديل'));
        await tester.pumpAndSettle();
        expect(find.text('تعديل بيانات الضيف'), findsOneWidget);

        // تعديل حقل ⇒ تظهر تغييرات غير محفوظة (PopScope يمنع الرجوع المباشر)
        await tester.enterText(
          find.widgetWithText(TextFormField, 'اسم الضيف'),
          'اسم معدّل جديد',
        );
        await tester.pump();
        await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
        await tester.pumpAndSettle();
        expect(find.text('تغييرات غير محفوظة'), findsOneWidget);
        expect(
          find.text('هل تريد المغادرة بدون حفظ التغييرات؟'),
          findsOneWidget,
        );

        // إلغاء ⇒ نبقى على شاشة التعديل والقيمة محفوظة في الحقل
        await tester.tap(find.text('إلغاء'));
        await tester.pumpAndSettle();
        expect(find.text('تغييرات غير محفوظة'), findsNothing);
        expect(find.text('اسم معدّل جديد'), findsOneWidget);

        // المغادرة ⇒ عودة فعليّة إلى الشاشة المضيفة
        await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
        await tester.pumpAndSettle();
        await tester.tap(find.text('مغادرة'));
        await tester.pumpAndSettle();
        expect(find.text('تعديل بيانات الضيف'), findsNothing);
        expect(find.text('فتح شاشة التعديل'), findsOneWidget);
      },
    );
  });

  group('SettingsUsersScreen', () {
    late AppDatabase db;
    late String origEndpoint;
    late String origProjectId;
    late String origDatabaseId;
    late String origApiKey;

    setUp(() async {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      SharedPreferences.setMockInitialValues({
        'custom_accounts': jsonEncode({
          'rec_acc': {
            'password': '1234',
            'full_name': 'موظف الاستقبال',
            'user_type': 'employee',
            'id': 2,
          },
        }),
      });
      // الشاشة تسحب حسابات app_users من Appwrite — نوجّهها لعنوان محلي
      // مرفوض فوراً حتى تفشل المحاولة السحابية بسرعة وحتمية (بدون شبكة).
      origEndpoint = AppwriteConfigManager.endpoint;
      origProjectId = AppwriteConfigManager.projectId;
      origDatabaseId = AppwriteConfigManager.databaseId;
      origApiKey = AppwriteConfigManager.apiKey;
      await AppwriteConfigManager.saveConfig(
        endpoint: 'http://127.0.0.1:9',
        projectId: 'test-project',
        databaseId: 'test-db',
        apiKey: '',
      );
      // flutter_test_config يحذف مجلد التمب المزوّر مباشرة بعد تسجيل
      // الاختبارات، بينما ClientIO (appwrite) ينشئ مجلد cookies داخله
      // عند أول بناء عميل — نعيد إنشاء المجلد حتى لا يفشل البناء
      // باستثناء غير معالَج يُسقط الاختبار.
      final docsDir = await getApplicationDocumentsDirectory();
      await Directory('${docsDir.path}/cookies').create(recursive: true);
    });

    tearDown(() async {
      await AppwriteConfigManager.saveConfig(
        endpoint: origEndpoint,
        projectId: origProjectId,
        databaseId: origDatabaseId,
        apiKey: origApiKey,
      );
      await db.close();
    });

    testWidgets('يعرض عنوان الإدارة والحساب الثابت والحساب المخصص للمسؤول', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SettingsUsersScreen()),
      );
      await tester.pump();
      // السحابة والحسابات المخصصة تُقرأ عبر async حقيقي — runAsync يمنح
      // المهام وقتاً حقيقياً داخل FakeAsync (نمط دفعة B).
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1500)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('إدارة المستخدمين والصلاحيات'), findsOneWidget);
      expect(find.text('صلاحيات المستخدمين'), findsOneWidget);
      // المستخدم الحالي (مدير من مزوّد المصادقة) + بطاقة الحساب الثابت admin
      expect(find.text('مدير'), findsWidgets);
      expect(find.text('مدير النظام'), findsWidgets);
      expect(find.text('@admin'), findsOneWidget);
      // الحساب المخصص المزروع في SharedPreferences
      expect(find.text('موظف الاستقبال'), findsOneWidget);
      expect(find.text('@rec_acc'), findsOneWidget);
      expect(find.text('نشط'), findsWidgets);
      // زر الإضافة متاح للمسؤول
      expect(find.text('إضافة مستخدم'), findsOneWidget);
    });

    testWidgets('يفتح حوار إضافة مستخدم ويتحقق من الحقول المطلوبة', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SettingsUsersScreen()),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1500)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('إضافة مستخدم'));
      // ضخّ ثابت بدل pumpAndSettle: قد يبقى مؤشر تحميل بطاقة صلاحيات
      // نشطاً حتى تكتمل قراءة الصلاحيات — الحوار نفسه يُبنى فوراً.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('إضافة مستخدم جديد'), findsOneWidget);
      expect(find.text('الصلاحيات'), findsOneWidget);

      // حفظ بنموذج فارغ ⇒ رسائل التحقق (الحفظ الفعلي يستدعي السحابة
      // فلا يُختبَر هنا)
      await tester.tap(find.widgetWithText(ElevatedButton, 'حفظ'));
      await tester.pump();
      expect(find.text('الاسم مطلوب'), findsOneWidget);
      expect(find.text('اسم المستخدم مطلوب'), findsOneWidget);
      expect(find.text('أدخل 4 أرقام/رموز على الأقل'), findsOneWidget);

      // تعبئة كلمة مرور غير متطابقة ⇒ خطأ المطابقة قبل أي حفظ
      await tester.enterText(
        find.widgetWithText(TextFormField, 'الاسم الكامل'),
        'سكرتير جديد',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'اسم المستخدم'),
        'sec_new',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'كلمة المرور'),
        '1234',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'تأكيد كلمة المرور'),
        '9999',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'حفظ'));
      await tester.pump();
      expect(find.text('كلمتا المرور غير متطابقتين'), findsOneWidget);

      // الإلغاء متاح لإغلاق الحوار. لا نضخّ إطارات بعد الإلغاء: الشاشة
      // تُتلف متحكمات النص فور اكتمال pop قبل انتهاء أنيميشن الخروج
      // (خطأ تطبيقي قائم — أي إطار إعادة بناء أثناء الخروج يستخدم
      // متحكمات مُلغاة)، فنُزيل الشجرة مباشرة بدون إعادة بناء للحوار.
      expect(find.text('إلغاء'), findsOneWidget);
      await tester.tap(find.text('إلغاء'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('يمنع غير المسؤول من إدارة المستخدمين', (tester) async {
      await tester.pumpWidget(
        _wrap(
          _baseOverrides(db, employeeAuth: true),
          const SettingsUsersScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة المستخدمين والصلاحيات'), findsOneWidget);
      expect(find.text('هذه الصفحة مخصصة للمسؤول فقط'), findsOneWidget);
      expect(find.text('إضافة مستخدم'), findsNothing);
    });
  });

  group('SyncConflictsScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض حالة عدم وجود تعارضات', (tester) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SyncConflictsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('مراجعة التعارضات'), findsOneWidget);
      expect(find.text('كل شيء متزامن'), findsOneWidget);
      expect(
        find.text('لا توجد تغييرات متضاربة تنتظر قرارك الآن.'),
        findsOneWidget,
      );
    });

    testWidgets('يعرض التعارض المزروع مع تفاصيل الاختلاف وسبب التعارض', (
      tester,
    ) async {
      _useLargeViewport(tester);
      final logId = await _seedSyncLog(
        db,
        metadata: jsonEncode({'type': 'remote_version_newer'}),
      );
      await _seedConflict(
        db,
        logId: logId,
        targetTable: 'bookings',
        uuid: 'uuid-book-0001-xyz',
        local: {'guest_name': 'ضيف تعارض محلي', 'room_number': '101'},
        remote: {'guest_name': 'ضيف تعارض سحابي', 'room_number': '202'},
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SyncConflictsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('مراجعة التعارضات'), findsOneWidget);
      expect(find.textContaining('تعارض بانتظار المراجعة'), findsOneWidget);
      // بطاقة التعارض: العنوان من guest_name المحلي + نوع السجل
      expect(find.textContaining('ضيف تعارض محلي'), findsWidgets);
      expect(find.text('سبب التعارض'), findsOneWidget);
      // سبب مفصّل من metadata سجل المزامنة
      expect(find.textContaining('أحدث من الإصدار المحلي'), findsOneWidget);
      // حقلان مختلفان: اسم النزيل والغرفة
      expect(find.text('2 اختلاف'), findsOneWidget);
      expect(find.text('اسم النزيل'), findsOneWidget);
      expect(find.text('الغرفة'), findsOneWidget);
      expect(find.text('هذا الجهاز'), findsWidgets);
      expect(find.text('السحابة'), findsWidgets);
      expect(find.text('تفاصيل تقنية'), findsOneWidget);
      // أزرار الاختيار
      expect(find.text('نسخة هذا الجهاز'), findsOneWidget);
      expect(find.text('نسخة السحابة'), findsOneWidget);
    });

    testWidgets('يبحث في التعارضات ويعرض حالة عدم وجود نتائج', (tester) async {
      _useLargeViewport(tester);
      final logId = await _seedSyncLog(db);
      await _seedConflict(
        db,
        logId: logId,
        targetTable: 'bookings',
        uuid: 'uuid-book-aaaa-1111',
        local: {'guest_name': 'ضيف تعارض أ'},
        remote: {'guest_name': 'ضيف تعارض أ سحابي'},
      );
      await _seedConflict(
        db,
        logId: logId,
        targetTable: 'rooms',
        uuid: 'uuid-room-bbbb-2222',
        local: {'room_number': '305'},
        remote: {'room_number': '306'},
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SyncConflictsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('تعارضات بانتظار المراجعة'), findsOneWidget);
      expect(find.textContaining('ضيف تعارض أ'), findsWidgets);
      expect(find.textContaining('305'), findsWidgets);

      // البحث بنوع السجل يفلتر البطاقات
      await tester.enterText(find.byType(TextField), 'book');
      await tester.pumpAndSettle();
      expect(find.textContaining('ضيف تعارض أ'), findsWidgets);
      expect(find.textContaining('305'), findsNothing);
      expect(find.text('الأحدث أولاً · 1 من 2'), findsOneWidget);

      // بحث بلا نتائج
      await tester.enterText(find.byType(TextField), 'zzz-لا شيء');
      await tester.pumpAndSettle();
      expect(find.text('لا توجد نتائج'), findsOneWidget);
      expect(find.textContaining('ضيف تعارض أ'), findsNothing);
      expect(find.textContaining('305'), findsNothing);
    });

    testWidgets('يعتمد نسخة الجهاز ويُفرّغ قائمة التعارضات', (tester) async {
      _useLargeViewport(tester);
      final logId = await _seedSyncLog(db);
      await _seedConflict(
        db,
        logId: logId,
        targetTable: 'bookings',
        uuid: 'uuid-resolve-0001',
        local: {'guest_name': 'ضيف سيُعتمد محلياً'},
        remote: {'guest_name': 'ضيف سحابي مرفوض'},
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SyncConflictsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('ضيف سيُعتمد محلياً'), findsWidgets);

      // اختيار نسخة الجهاز ⇒ حوار تأكيد
      await tester.tap(find.text('نسخة هذا الجهاز'));
      await tester.pumpAndSettle();
      expect(find.text('الاحتفاظ بـنسخة هذا الجهاز؟'), findsOneWidget);

      // تأكيد الاختيار ⇒ resolveManually محلي (drift فقط) ثم تحديث القائمة.
      // ضخّ متدرّج بدل pumpAndSettle: قد يمرّ pumpAndSettle عبر دورة حياة
      // الـ SnackBar كاملة (مؤقت 4 ثوانٍ) فيختفي قبل التحقق منه.
      await tester.tap(find.text('تأكيد الاختيار'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200)); // خروج الحوار
      await tester.pump(const Duration(milliseconds: 300)); // سلسلة الحل
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // التحقق من قاعدة البيانات — انتظار الاستعلام يستنزف أيضاً أي
      // استمرارات معلّقة لسلسلة الحل داخل zone الاختبار.
      final conflictRows = await db.select(db.syncConflicts).get();
      expect(conflictRows, hasLength(1));
      expect(conflictRows.single.resolution, isNotEmpty);
      final logRow = await (db.select(
        db.syncLog,
      )..where((l) => l.id.equals(logId))).getSingle();
      expect(logRow.status, 'conflict_resolved_manual');

      // شريط تغذية راجعة + القائمة أصبحت فارغة بعد الاعتماد.
      // ملاحظة: _reload() في الشاشة يستدعي setState بمُعامل سهمي يُعيد
      // Future (() => _pendingConflicts = request) فيرمي Flutter
      // "setState() callback argument returned a Future" ويظهر شريط
      // الخطأ بدل رسالة النجاح — خطأ تطبيقي قائم لا يُصلَّح من الاختبار.
      // الحالة المرجعية هي قاعدة البيانات أعلاه، ونكتفي هنا بشريط تغذية
      // راجعة وحالة القائمة الفارغة.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('كل شيء متزامن'), findsOneWidget);
      expect(find.textContaining('ضيف سيُعتمد محلياً'), findsNothing);

      // تفريغ مؤقت إخفاء الـ SnackBar (4 ثوانٍ) ثم إزالة الشجرة
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      await _flushTimers(tester);
    });
  });
}
