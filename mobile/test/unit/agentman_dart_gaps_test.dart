// ثغرات Dart من تحقق Agentman: إحياء dead-letter من الواجهة،
// قناة إشعارات الجذر، قراءات safe_prefs الحرجة، فلترة backoff
// قبل LIMIT وعزل الصف السام، وticker/ألوان الغرف.
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart'
    show databaseProvider, hotelDayTickerProvider;
import 'package:marina_hotel_mobile/providers/room_payment_status_provider.dart';
import 'package:marina_hotel_mobile/screens/settings/sync_conflicts_screen.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync/payload_normalizer.dart';
import 'package:marina_hotel_mobile/services/sync/sync_closure_policy.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/root_save_notifications.dart';
import 'package:marina_hotel_mobile/utils/safe_prefs.dart';
import 'package:marina_hotel_mobile/utils/theme.dart' show AppColors;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const now = 1700000000;

  late AppDatabase db;
  late OutboxDao dao;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    dao = OutboxDao(db);
  });
  tearDown(() => db.close());

  Future<int> insertOutbox({
    required String localUuid,
    String status = 'pending',
    int attempts = 0,
    int clientTs = now,
    int? processingStartedAt,
    String payload = '{"price":100}',
    String? lastError,
  }) {
    return db
        .into(db.outbox)
        .insert(
          OutboxCompanion.insert(
            entity: 'rooms',
            op: 'update',
            localUuid: localUuid,
            payload: payload,
            clientTs: clientTs,
            attempts: Value(attempts),
            processingStatus: Value(status),
            processingStartedAt: Value(processingStartedAt),
            lastError: Value(lastError),
            idempotencyKey: Value('rooms:update:$localUuid:$clientTs'),
          ),
        );
  }

  group('اختيار الرفع: فلترة backoff قبل LIMIT', () {
    test('أكثر من 500 failed داخل تهدئته لا يحجب pending مؤهلاً', () async {
      await db.transaction(() async {
        for (var i = 0; i < 501; i++) {
          await insertOutbox(
            localUuid: 'failed-$i',
            status: 'failed',
            attempts: 3,
            clientTs: now - 10000 + i,
            processingStartedAt: now, // تهدئة 120ث لم تنقضِ
          );
        }
      });
      final pendingId = await insertOutbox(localUuid: 'eligible');

      final selected = await dao.selectPushCandidates(
        limit: 10,
        nowEpochSec: now,
      );
      expect(selected.map((r) => r.id), [pendingId]);

      // اليدوي/عودة الاتصال يتجاوز backoff: الأقدم أولاً.
      final forced = await dao.selectPushCandidates(
        limit: 3,
        nowEpochSec: now,
        forceRetry: true,
      );
      expect(forced.map((r) => r.localUuid), [
        'failed-0',
        'failed-1',
        'failed-2',
      ]);

      // ما فُصل حاله في الاستدعاء الحالي لا يُعاد اختياره.
      final excluded = await dao.selectPushCandidates(
        limit: 10,
        nowEpochSec: now,
        excludeIds: {pendingId},
      );
      expect(excluded, isEmpty);
    });

    test('أهلية SQL مطابقة pushRetryEligible عند الحدود', () async {
      final expected = <String>{};
      for (var attempts = 0; attempts <= 8; attempts++) {
        final delay = pushBackoffDelay(attempts).inSeconds;
        for (final elapsed in [delay - 1, delay, delay + 1]) {
          final uuid = 'a$attempts-e$elapsed';
          await insertOutbox(
            localUuid: uuid,
            status: 'failed',
            attempts: attempts,
            clientTs: now - 100000 + attempts * 10,
            processingStartedAt: now - elapsed,
          );
          if (pushRetryEligible(
            attempts: attempts,
            lastFailureEpochSec: now - elapsed,
            nowEpochSec: now,
          )) {
            expected.add(uuid);
          }
        }
      }
      // بلا طابع فشل = مؤهل فوراً (صفوف إرثية).
      await insertOutbox(localUuid: 'no-stamp', status: 'failed', attempts: 9);
      expected.add('no-stamp');

      final selected = await dao.selectPushCandidates(
        limit: 100,
        nowEpochSec: now,
      );
      expect(selected.map((r) => r.localUuid).toSet(), expected);
    });
  });

  group('عزل الصف السام عند بناء عملية الرفع', () {
    OutboxData item(String payload) => OutboxData(
      id: 1,
      entity: 'rooms',
      op: 'update',
      localUuid: 'rm-1',
      payload: payload,
      clientTs: now,
      attempts: 0,
      processingStatus: 'pending',
      source: 'local',
      deliveredToPrimary: false,
      deliveredToSecondary: true,
      primaryProcessingStatus: 'pending',
      primaryAttempts: 0,
      secondaryProcessingStatus: 'pending',
      secondaryAttempts: 0,
      payloadVersion: 1,
      idempotencyKey: 'rooms:update:rm-1:$now',
    );

    test(
      'credentialsVersion غير رقمية: لا TypeError، عزل FormatException',
      () async {
        const corruptActor = {
          'appUserUuid': 'creator-uuid',
          'credentialsVersion': 'ليست-رقماً',
        };
        // القراءة المتسامحة (دمج محلي) لا ترمي ولا تخترع هوية.
        expect(PushActor.fromPayloadValue(corruptActor), isNull);
        expect(
          PushActor.fromSessionJson({
            'cloud_user_id': 'creator-uuid',
            'credentials_version': 'ليست-رقماً',
          }),
          isNull,
        );
        // حارس الرفع يعزل الصف بدل إسقاط الختم أو إفشال الدفعة.
        expect(
          () => PushActor.validatePayloadActor(corruptActor),
          throwsFormatException,
        );
        await expectLater(
          buildPushOperation(
            item(jsonEncode({'price': 100, actorPayloadKey: corruptActor})),
            resolveRowVectorClock: (_, __) async => null,
          ),
          throwsFormatException,
        );
      },
    );

    test('نسخة رقمية نصية تُقبل، وحمولة غير كائن تُعزل', () async {
      final op = await buildPushOperation(
        item(
          jsonEncode({
            'price': 100,
            actorPayloadKey: {
              'appUserUuid': 'creator-uuid',
              'credentialsVersion': '3',
            },
          }),
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op['actor'], {
        'appUserUuid': 'creator-uuid',
        'credentialsVersion': 3,
      });

      await expectLater(
        buildPushOperation(
          item('[1,2,3]'),
          resolveRowVectorClock: (_, __) async => null,
        ),
        throwsFormatException,
      );
      await expectLater(
        buildPushOperation(
          item('ليست JSON'),
          resolveRowVectorClock: (_, __) async => null,
        ),
        throwsFormatException,
      );
    });
  });

  group('إحياء dead-letter', () {
    test('reviveFromDead: dead فقط، ويعيد هل حدث', () async {
      final deadId = await insertOutbox(
        localUuid: 'dead-1',
        status: 'dead',
        attempts: 4,
        lastError: permissionRevokedPushMessage,
      );
      final pendingId = await insertOutbox(
        localUuid: 'live-1',
        attempts: 2,
        processingStartedAt: now,
      );

      expect(await dao.watchDead().first, hasLength(1));
      expect(await dao.reviveFromDead(deadId), isTrue);
      final revived = await (db.select(
        db.outbox,
      )..where((t) => t.id.equals(deadId))).getSingle();
      expect(revived.processingStatus, 'pending');
      expect(revived.attempts, 0);
      expect(revived.lastError, isNull);
      expect(await dao.watchDead().first, isEmpty);

      // إحياء ثانٍ/صف حيّ: لا مساس ولا تصفير محاولات.
      expect(await dao.reviveFromDead(deadId), isFalse);
      expect(await dao.reviveFromDead(pendingId), isFalse);
      final live = await (db.select(
        db.outbox,
      )..where((t) => t.id.equals(pendingId))).getSingle();
      expect(live.attempts, 2);
      expect(live.processingStatus, 'pending');
    });

    testWidgets('شاشة التعارضات تعرض المدفون وزر الإحياء يعمل', (
      tester,
    ) async {
      RootSaveNotifications.instance.resetForTesting();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      // قاعدة Drift الحقيقية خارج FakeAsync حتى لا تعلق انتظاراً.
      final deadId = await tester.runAsync(
        () => insertOutbox(
          localUuid: 'dead-ui',
          status: 'dead',
          attempts: 1,
          lastError: permissionRevokedPushMessage,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: MaterialApp(
            scaffoldMessengerKey: rootScaffoldMessengerKey,
            home: const SyncConflictsScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('عمليات مدفونة'), findsOneWidget);
      expect(find.text('إعادة المحاولة'), findsOneWidget);

      await tester.tap(find.text('إعادة المحاولة'));
      await tester.pumpAndSettle();
      // حوار التأكيد يشرح إعادة الختم والرفع عند الاتصال.
      expect(find.text('إعادة محاولة عملية مدفونة'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, 'إعادة المحاولة'),
        ),
      );
      // الإحياء يكتب في Drift الحقيقية: امنحها زمناً حقيقياً ثم إطاراً.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final row = await tester.runAsync(
        () => (db.select(
          db.outbox,
        )..where((t) => t.id.equals(deadId!))).getSingle(),
      );
      expect(row?.processingStatus, 'pending');
      expect(find.textContaining('عمليات مدفونة'), findsNothing);
      expect(find.textContaining('أُعيدت 1 عملية'), findsOneWidget);

      // فكّ الشاشة وبثوثها قبل إغلاق القاعدة في tearDown،
      // واستنفد مؤقّت SnackBar ومؤقّت إلغاء بث Drift الصفري.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.pump(Duration.zero);
    });
  });

  group('قناة الجذر وقراءات الإعدادات الحرجة', () {
    testWidgets('showMessage يعرض عبر الجذر ولو أُغلقت الشاشة', (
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
      expect(
        notifications.showMessage(
          scope: 'debt_settle',
          message: 'تم تسجيل السداد',
          backgroundColor: Colors.green,
          behavior: SnackBarBehavior.floating,
        ),
        isTrue,
      );
      await tester.pump();
      expect(find.text('تم تسجيل السداد'), findsOneWidget);
    });

    test('sync_enabled فاسد لا يُسكت المزامنة، والمؤشر الفاسد يصفّر', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'sync_enabled': 'نعم',
        'cf_last_pull_cursor': 'أمس',
        'appwrite_cache_ttl': 'ست',
      });
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.safeBool('sync_enabled', fallback: true), isTrue);
      expect(prefs.safeInt('cf_last_pull_cursor', fallback: 0, min: 0), 0);
      expect(prefs.safeInt('appwrite_cache_ttl', fallback: 6), 6);
    });
  });

  group('ticker وألوان الغرف', () {
    test('ticker يبث مفتاح اليوم الحالي فوراً', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final first = await container.read(hotelDayTickerProvider.future);
      expect(first, HotelTimeEngine.getHotelDayKey());
    });

    test('ألوان الحالة الست ثابتة والمزوّد موصول بالسجل', () async {
      expect(AppColors.roomVacant, const Color(0xFF43A047));
      expect(AppColors.roomOccupied, const Color(0xFFE53935));
      expect(AppColors.roomMaintenance, const Color(0xFFFB8C00));
      expect(AppColors.roomLate22, const Color(0xFFFF9800));
      expect(AppColors.roomOverdue, const Color(0xFFC62828));
      expect(AppColors.roomUnregistered, const Color(0xFFBDBDBD));

      Future<Room> room(String number, String status) async {
        await db
            .into(db.rooms)
            .insert(
              RoomsCompanion.insert(
                localUuid: 'room-$number',
                createdAt: now,
                updatedAt: now,
                lastModified: now,
                roomNumber: number,
                type: 'مزدوجة',
                price: 15000,
                status: status,
              ),
            );
        return (db.select(
          db.rooms,
        )..where((t) => t.roomNumber.equals(number))).getSingle();
      }

      final vacant = await room('101', 'شاغرة');
      final maintenance = await room('102', 'صيانة');
      expect(
        RoomWithPaymentStatus(
          room: vacant,
          isPaymentOverdue: false,
        ).roomColor,
        AppColors.roomVacant,
      );
      expect(
        RoomWithPaymentStatus(
          room: maintenance,
          isPaymentOverdue: false,
        ).roomColor,
        AppColors.roomMaintenance,
      );

      await db
          .into(db.bookings)
          .insert(
            BookingsCompanion.insert(
              localUuid: 'bk-101',
              createdAt: now,
              updatedAt: now,
              lastModified: now,
              roomNumber: '101',
              guestName: 'نزيل',
              guestPhone: '777000000',
              guestNationality: 'يمني',
              checkinDate: '2026-01-01',
              status: 'نشط',
            ),
          );
      final booking = await db.select(db.bookings).getSingle();
      expect(
        RoomWithPaymentStatus(
          room: vacant,
          isPaymentOverdue: false,
          activeBooking: booking,
        ).roomColor,
        AppColors.roomOccupied,
      );
    });
  });
}
