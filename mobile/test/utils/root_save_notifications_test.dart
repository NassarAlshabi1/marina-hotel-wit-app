import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/root_save_notifications.dart';

void main() {
  group('RootSaveNotifications', () {
    testWidgets('shows one event once by identity, even after dismissal', (
      tester,
    ) async {
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      final notifications = RootSaveNotifications(messengerKey: messengerKey);
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: messengerKey,
          home: const Scaffold(body: SizedBox()),
        ),
      );

      final eventId = notifications.newEventId('test_save');
      expect(
        notifications.showMessageOnce(
          eventId: eventId,
          message: 'تم الحفظ',
          backgroundColor: Colors.green,
        ),
        isTrue,
      );
      // إعادة عرض محاولة الحفظ نفسها لا تكرر الرسالة.
      expect(
        notifications.showMessageOnce(
          eventId: eventId,
          message: 'تم الحفظ',
          backgroundColor: Colors.green,
        ),
        isFalse,
      );
      await tester.pump();
      expect(find.text('تم الحفظ'), findsOneWidget);

      messengerKey.currentState!.hideCurrentSnackBar();
      await tester.pumpAndSettle();
      expect(find.text('تم الحفظ'), findsNothing);

      // الهوية نفسها تبقى مستهلكة بعد إغلاق الرسالة.
      expect(
        notifications.showMessageOnce(eventId: eventId, message: 'تم الحفظ'),
        isFalse,
      );
      await tester.pump();
      expect(find.text('تم الحفظ'), findsNothing);

      // محاولة حفظ جديدة بهوية جديدة تُعرض ولو تطابق النص.
      expect(
        notifications.showMessageOnce(
          eventId: notifications.newEventId('test_save'),
          message: 'تم الحفظ',
        ),
        isTrue,
      );
      await tester.pump();
      expect(find.text('تم الحفظ'), findsOneWidget);
    });

    testWidgets('queues until the root messenger attaches, then flushes', (
      tester,
    ) async {
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      final notifications = RootSaveNotifications(messengerKey: messengerKey);
      final eventId = notifications.newEventId('test_pending');

      // وصلت النتيجة قبل ارتباط الجذر: لا تضيع ولا تتكرر.
      expect(
        notifications.showMessageOnce(eventId: eventId, message: 'تم الحفظ'),
        isTrue,
      );
      expect(
        notifications.showMessageOnce(eventId: eventId, message: 'تم الحفظ'),
        isFalse,
      );
      expect(notifications.pendingCount, 1);
      expect(notifications.flushPending(), 0);

      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: messengerKey,
          // نفس ربط main.dart: تفريغ الانتظار من builder الجذر.
          builder: (context, child) {
            notifications.scheduleFlush();
            return child ?? const SizedBox.shrink();
          },
          home: const Scaffold(body: SizedBox()),
        ),
      );
      await tester.pump();

      expect(find.text('تم الحفظ'), findsOneWidget);
      expect(notifications.pendingCount, 0);
      expect(notifications.flushPending(), 0);
    });

    testWidgets('success signal survives disposing the saving screen', (
      tester,
    ) async {
      final messengerKey = GlobalKey<ScaffoldMessengerState>();
      final notifications = RootSaveNotifications(messengerKey: messengerKey);
      final saveCompleter = Completer<void>();
      String? capturedEventId;

      Widget app(Widget home) => MaterialApp(
        scaffoldMessengerKey: messengerKey,
        home: home,
      );

      await tester.pumpWidget(
        app(
          _SavingScreen(
            onSave: () async {
              // نمط الشاشات المعدّلة: الهوية قبل await، والعرض جذرياً.
              capturedEventId = notifications.newEventId('test_dispose');
              await saveCompleter.future;
              notifications.showMessageOnce(
                eventId: capturedEventId!,
                message: 'تم حفظ الدفعة بنجاح',
                backgroundColor: Colors.green,
              );
            },
          ),
        ),
      );

      await tester.tap(find.text('حفظ'));
      await tester.pump();

      // فكّ شاشة الحفظ أثناء await (استبدال الجذر الفرعي).
      await tester.pumpWidget(
        app(const Scaffold(body: Center(child: Text('شاشة أخرى')))),
      );
      expect(find.text('شاشة أخرى'), findsOneWidget);

      saveCompleter.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('تم حفظ الدفعة بنجاح'), findsOneWidget);
      expect(notifications.hasAccepted(capturedEventId!), isTrue);
      // وإعادة الإشارة نفسها لا تكررها.
      expect(
        notifications.showMessageOnce(
          eventId: capturedEventId!,
          message: 'تم حفظ الدفعة بنجاح',
        ),
        isFalse,
      );
    });
  });

  group('SaveRouteCapture', () {
    testWidgets('pops only while the captured route is current', (
      tester,
    ) async {
      final navigatorKey = GlobalKey<NavigatorState>();
      SaveRouteCapture? homeCapture;
      SaveRouteCapture? pushedCapture;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () {
                  homeCapture = SaveRouteCapture.of(context);
                  unawaited(
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (pushedContext) => Scaffold(
                          body: TextButton(
                            onPressed: () => pushedCapture =
                                SaveRouteCapture.of(pushedContext),
                            child: const Text('التقط المسار المدفوع'),
                          ),
                        ),
                      ),
                    ),
                  );
                },
                child: const Text('ادفع مساراً'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('ادفع مساراً'));
      await tester.pumpAndSettle();
      expect(find.text('التقط المسار المدفوع'), findsOneWidget);

      // مسار الشاشة الأصلية لم يعد الحالي: لا يُغلق المسار الخطأ.
      expect(homeCapture!.popIfCurrent(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text('التقط المسار المدفوع'), findsOneWidget);

      await tester.tap(find.text('التقط المسار المدفوع'));
      await tester.pump();
      expect(pushedCapture!.popIfCurrent(), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('ادفع مساراً'), findsOneWidget);
    });
  });
}

class _SavingScreen extends StatefulWidget {
  const _SavingScreen({required this.onSave});

  final Future<void> Function() onSave;

  @override
  State<_SavingScreen> createState() => _SavingScreenState();
}

class _SavingScreenState extends State<_SavingScreen> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => unawaited(widget.onSave()),
          child: const Text('حفظ'),
        ),
      ),
    );
  }
}
