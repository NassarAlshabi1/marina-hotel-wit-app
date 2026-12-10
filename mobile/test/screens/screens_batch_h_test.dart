// اختبارات widget مجمّعة — دفعة H.
//
// تغطي أربع شاشات لم تكن مغطاة إطلاقاً في قياس التغطية السابق:
// - WhatsAppDailyReportScreen: حالة التعطيل الافتراضية، التفعيل عبر
//   المفتاح فظهور أقسام (إعداد واتساب/الإشعارات الفورية/التقرير اليومي/
//   إجراءات) وزر اختبار الاتصال، ومسح رسالة الحالة بعد 3 ثوانٍ.
// - TelegramSettingsScreen: العرض الافتراضي مع بطاقتي الحصول على التوكن
//   ومعرّف الدردشة وحقول الإعداد.
// - InformationScreen: جدول سجلات المعلومية مرتباً تصاعدياً حسب رقم
//   الغرفة (أرقام أولاً ثم أبجدياً — نفس دالة الفرز المشتركة مع تصدير PDF).
// - FinanceScreen: بطاقة اليوم الفندقي وحالة الصندوق بإجمالي دخل ومصروف
//   اليوم الفندقي الحالي (استعلامات SQL على مستوى القاعدة مع تجاوز
//   hotelDayTickerProvider الذي يحمل Timer.periodic معلّقاً للاختبارات).
//
// القواعد (نمط دفعة A/B):
// - قاعدة بيانات drift في الذاكرة فقط، بلا أي شبكة.
// - مؤقتات debounce تُستبدل بتيارات ثابتة أو تُدفع بزمن وهمي كافٍ.
// - SharedPreferences محاكاة بقيم فارغة (تهيئة مزوّدي واتساب/Telegram).
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/finance/finance_screen.dart';
import 'package:marina_hotel_mobile/screens/information/information_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/telegram_settings_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/whatsapp_daily_report_screen.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';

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

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-h-${_seq++}';

String _hotelDayToday() => HotelTimeEngine.getHotelDayKey();

List<Override> _baseOverrides(AppDatabase db) {
  return [
    authProvider.overrideWith((ref) => _AdminAuthNotifier()),
    databaseProvider.overrideWithValue(db),
    // مؤقتات الـ debounce تُستبدل بتيارات ثابتة
    syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
    // AppScaffold يراقب عدّاد الملاحظات عبر debounceStream (Timer 150ms
    // معلّق يفشل الاختبار) — نستبدله بقيمة ثابتة
    simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  ];
}

/// تفريغ مؤقتات debounce المتبقية في المزوّدين بعد انتهاء الاختبار
/// (نمط شاشة الموظفين: إزالة الشجرة ثم دفع زمن وهمي يفوق فترة 150ms).
Future<void> _flushDebounceTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

/// الانتقال التدريجي في القائمة الكسولة حتى يُبنى العنصر المستهدف ويصبح
/// مرئياً — سحبات صغيرة من أسفل النافذة على أول Scrollable للشاشة.
Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  var guard = 0;
  while (finder.evaluate().isEmpty && guard < 12) {
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -300));
    await tester.pump(const Duration(milliseconds: 100));
    guard++;
  }
  await tester.pump(const Duration(milliseconds: 100));
}

/// العودة إلى أعلى القائمة الكسولة بسحبات صغيرة صاعدة.
Future<void> _scrollBackToTop(WidgetTester tester) async {
  var guard = 0;
  while (guard < 12) {
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 400));
    await tester.pump(const Duration(milliseconds: 100));
    guard++;
  }
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WhatsAppDailyReportScreen', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض الحالة المفعّلة افتراضياً ثم يخفي الأقسام عند التعطيل', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const WhatsAppDailyReportScreen()),
      );
      // الشاشة تنتظر 500ms في _loadSettings قبل إخفاء مؤشر التحميل.
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 100));

      // عنوان الشاشة وبطاقة التفعيل بحالة التفعيل الافتراضية
      // (WhatsAppDailyReportState isEnabled=true وتهيئة المزوّد ?? true).
      expect(find.text('واتساب — الإشعارات والتقارير'), findsWidgets);
      expect(
        find.text('مفعّل — الإشعارات الفورية والتقارير نشطة'),
        findsOneWidget,
      );
      // القائمة كسولّة (ListView) — العناوين تُبنى عند ظهورها وتُتلف عند
      // خروجها من النافذة، فننتقل إلى كل عنصر قبل التحقق منه.
      expect(find.text('إعداد واتساب'), findsOneWidget);
      expect(find.textContaining('كيف تعمل خدمة CallMeBot'), findsOneWidget);

      await _scrollTo(tester, find.text('الإشعارات الفورية'));
      // العنوان قد يتكرر (عنوان القسم + سطر داخل البطاقة).
      expect(find.text('الإشعارات الفورية'), findsWidgets);
      expect(
        find.text('يتم إرسال إشعارات عبر واتساب عند الأحداث'),
        findsOneWidget,
      );

      await _scrollTo(tester, find.text('التقرير اليومي التلقائي'));
      expect(find.text('التقرير اليومي التلقائي'), findsWidgets);

      await _scrollTo(tester, find.text('إجراءات'));
      expect(find.text('إجراءات'), findsWidgets);
      await _scrollTo(tester, find.text('اختبار الاتصال بواتساب'));
      expect(find.text('اختبار الاتصال بواتساب'), findsWidgets);
      await _scrollTo(tester, find.text('إرسال تقرير تجريبي الآن'));
      expect(find.text('إرسال تقرير تجريبي الآن'), findsWidgets);
      // (توصيف محتوى التقرير يظهر في حوار منفصل يُفتح بزراً — ليس في
      // الشاشة الرئيسية، انظر سطر 884 في الشاشة.)

      // العودة إلى أعلى القائمة لضبط المفتاح الرئيسي.
      await _scrollBackToTop(tester);

      // تعطيل واتساب عبر المفتاح الرئيسي.
      await tester.tap(find.byType(Switch).first);
      // رسالة الحالة تظهر ثم تُمسح تلقائياً بعد 3 ثوانٍ — ندفع الزمن
      // الوهمي فوقه حتى لا يبقى مؤقت معلّق في نهاية الاختبار.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 3200));

      // حالة «معطّل»: الأقسام تختفي وتظهر لافتة التنبيه البرتقالية.
      expect(find.text('معطّل — لن يتم إرسال أي شيء'), findsOneWidget);
      expect(find.text('إعداد واتساب'), findsNothing);
      expect(find.text('اختبار الاتصال بواتساب'), findsNothing);
      expect(
        find.text(
          'فعّل واتساب لإرسال إشعارات فورية (حجز، دخول، خروج، دفعة) وتقارير يومية تلقائية عبر واتساب',
        ),
        findsOneWidget,
      );

      await _flushDebounceTimers(tester);
    });
  });

  group('TelegramSettingsScreen', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض شاشة إعدادات Telegram Bot مع بطاقات الإعداد', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const TelegramSettingsScreen()),
      );
      // الشاشة تنتظر 500ms في _loadSettings قبل عرض الحقول.
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('إعدادات Telegram Bot'), findsWidgets);
      // إرشادا الحصول على التوكن ومعرّف الدردشة.
      expect(find.text('من @BotFather في Telegram'), findsOneWidget);
      expect(find.text('من @userinfobot في Telegram'), findsOneWidget);

      await _flushDebounceTimers(tester);
    });
  });

  group('InformationScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> seedGuestInfo(
      AppDatabase db, {
      required String room,
      required String name,
    }) async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await db
          .into(db.guestInfos)
          .insert(
            GuestInfosCompanion.insert(
              localUuid: _uid(),
              createdAt: nowMs,
              updatedAt: nowMs,
              lastModified: nowMs,
              roomNumber: room,
              guestName: name,
              nationality: 'يمني',
              idNumber: '1234567$room',
            ),
          );
    }

    testWidgets('يعرض جدول السجلات مرتباً تصاعدياً حسب رقم الغرفة', (
      tester,
    ) async {
      // تُزرع الأرقام بعكس الترتيب للتأكد من فرز الشاشة الفعلي
      // (أرقام الغرف تُقارن رقمياً لا نصياً: 52 قبل 104).
      await seedGuestInfo(db, room: '104', name: 'ضيف الغرفة 104');
      await seedGuestInfo(db, room: '52', name: 'ضيف الغرفة 52');

      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const InformationScreen()),
      );
      // guestInfoListProvider يعبر debounceStream (150ms).
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('سجل المعلومية'), findsWidgets);
      // أعمدة الجدول الأساسية.
      expect(find.text('الغرفة'), findsOneWidget);
      expect(find.text('اسم النزيل'), findsOneWidget);
      expect(find.text('الجنسية'), findsOneWidget);
      expect(find.text('رقم الهوية'), findsOneWidget);
      expect(find.text('نوع الهوية'), findsOneWidget);
      // اللافتة الفارغة لا تظهر مع وجود سجلات.
      expect(find.text('لا توجد سجلات للمعلومية'), findsNothing);

      // الفرز الرقمي: خلية الغرفة 52 تسبق خلية الغرفة 104 في الجدول.
      final rect52 = tester.getRect(find.text('52'));
      final rect104 = tester.getRect(find.text('104'));
      expect(
        rect52.top < rect104.top ||
            (rect52.top == rect104.top && rect52.left < rect104.left),
        isTrue,
        reason: 'الغرفة 52 يجب أن تظهر قبل 104 بعد الفرز الرقمي التصاعدي',
      );

      await _flushDebounceTimers(tester);
    });
  });

  group('FinanceScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض بطاقة اليوم الفندقي وحالة الصندوق بإجماليات اليوم', (
      tester,
    ) async {
      final today = _hotelDayToday();
      final nowMs = DateTime.now().millisecondsSinceEpoch;

      // دفعة اليوم الفندقي الحالي (دخل 25,000).
      await db
          .into(db.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: _uid(),
              createdAt: nowMs,
              updatedAt: nowMs,
              lastModified: nowMs,
              amount: 25000,
              paymentDate: '$today 12:00:00',
              paymentMethod: 'نقدي',
              revenueType: 'room',
              notes: const d.Value('دفعة ضيف الصندوق'),
              hotelDayKey: d.Value(today),
            ),
          );

      // مصروف اليوم الفندقي الحالي (مصروفات 5,000).
      await db
          .into(db.expenses)
          .insert(
            ExpensesCompanion.insert(
              localUuid: _uid(),
              createdAt: nowMs,
              updatedAt: nowMs,
              lastModified: nowMs,
              expenseType: 'صيانة',
              description: 'مصروف يوم الصندوق',
              amount: 5000,
              date: '$today 10:00:00',
              hotelDayKey: d.Value(today),
            ),
          );

      // hotelDayTickerProvider يحمل Timer.periodic(30s) معلّقاً يمنع
      // اكتمال الاختبار — نستبدله بتيار ثابت بقيمة اليوم الفندقي الحالي.
      final overrides = [
        ..._baseOverrides(db),
        hotelDayTickerProvider.overrideWith(
          (ref) => Stream.value(_hotelDayToday()),
        ),
      ];

      await tester.pumpWidget(_wrap(overrides, const FinanceScreen()));
      // مزوّدات اليوم الفندقي وStreamToValueNotifier (debounce 150ms).
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('الصندوق والمالية'), findsOneWidget);
      expect(find.text('اليوم الفندقي'), findsOneWidget);
      // مفتاح اليوم الفندقي المعروض في البطاقة يساوي اليوم الحالي.
      expect(find.text(today), findsOneWidget);
      // شارة حدود اليوم الفندقي (أي الحالتين حسب ساعة التشغيل).
      final cutoff = HotelTimeEngine.isAfterCutoff(DateTime.now());
      expect(find.text(cutoff ? 'من 14:01' : 'قبل 14:01'), findsOneWidget);

      expect(find.text('حالة الصندوق'), findsOneWidget);
      // إجمالي الدخل والمصروفات بصيغة الأرقام المجمّعة — يظهر الرقم أكثر
      // من مرة (بطاقة الصندوق + صفوف الدفعات/الحجوزات) فنطلب وجوداً واحداً
      // على الأقل.
      expect(find.text('25,000'), findsWidgets);
      expect(find.text('5,000'), findsWidgets);

      await _flushDebounceTimers(tester);
    });
  });
}
