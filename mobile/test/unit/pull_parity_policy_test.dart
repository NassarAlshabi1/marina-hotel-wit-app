// pull_parity_policy_test.dart — قرارات مطابقة سحب Dart مع Kotlin.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/sync/pull_parity_policy.dart';
import 'package:marina_hotel_mobile/services/sync/pull_quarantine.dart';

void main() {
  group('نطاق رؤية الأدوار', () {
    test('أدوار مميزة ومقيدة ومجهولة', () {
      expect(privilegedPullRole('manager'), isTrue);
      expect(privilegedPullRole(' Admin '), isTrue);
      expect(privilegedPullRole('supervisor'), isTrue);
      expect(privilegedPullRole('employee'), isFalse);
      expect(privilegedPullRole(null), isNull);
      expect(privilegedPullRole(''), isNull);
    });

    test('توسع مقيد إلى مميز يطلب replay، والتضييق لا يصفر', () {
      expect(
        pullRoleScopeAction(previousScope: 'restricted', privileged: true),
        PullRoleScopeAction.resetCursorForReplay,
      );
      expect(
        pullRoleScopeAction(previousScope: 'privileged', privileged: false),
        PullRoleScopeAction.recordOnly,
      );
      expect(
        pullRoleScopeAction(previousScope: null, privileged: true),
        PullRoleScopeAction.recordOnly,
      );
      expect(
        pullRoleScopeAction(previousScope: 'restricted', privileged: false),
        PullRoleScopeAction.none,
      );
      expect(
        pullRoleScopeAction(previousScope: 'restricted', privileged: null),
        PullRoleScopeAction.none,
      );
    });

    test('دور JWT يقرأ من الحمولة', () {
      String b64(Object value) =>
          base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
      final token = '${b64({'alg': 'none'})}.${b64({'role': 'manager'})}.x';
      expect(jwtRoleClaim(token), 'manager');
      expect(jwtRoleClaim('not-a-jwt'), isNull);
      expect(jwtRoleClaim(null), isNull);
    });
  });

  group('كامل وصفحات', () {
    test('كامل عند مؤشر صفر أو bootstrap ناقص، لا في دلتا صريحة', () {
      expect(
        isFullPullCycle(deltaOnly: false, fullSyncCompleted: true, cursor: 0),
        isTrue,
      );
      expect(
        isFullPullCycle(
          deltaOnly: false,
          fullSyncCompleted: false,
          cursor: 99,
        ),
        isTrue,
      );
      expect(
        isFullPullCycle(deltaOnly: true, fullSyncCompleted: false, cursor: 0),
        isFalse,
      );
      expect(
        isFullPullCycle(
          deltaOnly: false,
          fullSyncCompleted: true,
          cursor: 99,
        ),
        isFalse,
      );
    });

    test('صفحات 250 دلتا و500 كامل وشفاء 500', () {
      expect(pullPageSizeFor(fullPull: false), 250);
      expect(pullPageSizeFor(fullPull: true), 500);
      expect(pullQuarantineHealLimit, 500);
    });
  });

  group('عقد الصفحة الصارم', () {
    PullPageDecision validate(
      Map<String, dynamic> data, {
      int cursor = 100,
      int repairRetriesUsed = 0,
    }) => validatePullPage(
      data: data,
      cursor: cursor,
      repairRetriesUsed: repairRetriesUsed,
      pagesDone: 0,
      maxPagesPerCycle: 100,
    );

    test('صفحة سليمة تطبق', () {
      final d = validate({
        'changes': <dynamic>[],
        'cursor': '200',
        'has_more': false,
      });
      expect(d.verdict, PullPageVerdict.apply);
      expect(d.nextCursor, 200);
    });

    test('غياب مؤشر أو has_more يرفض', () {
      expect(
        validate({'changes': <dynamic>[], 'has_more': false}).verdict,
        PullPageVerdict.reject,
      );
      expect(
        validate({'changes': <dynamic>[], 'cursor': '200'}).verdict,
        PullPageVerdict.reject,
      );
      expect(
        validate({
          'changes': <dynamic>[],
          'cursor': 'x',
          'has_more': false,
        }).verdict,
        PullPageVerdict.reject,
      );
    });

    test('تراجع مؤشر وصفوف بلا تقدم وتوقف ترقيم ترفض', () {
      expect(
        validate({
          'changes': <dynamic>[],
          'cursor': '50',
          'has_more': false,
        }).verdict,
        PullPageVerdict.reject,
      );
      expect(
        validate({
          'changes': [
            {'local_uuid': 'a'},
          ],
          'cursor': '100',
          'has_more': false,
        }).verdict,
        PullPageVerdict.reject,
      );
      expect(
        validate({
          'changes': <dynamic>[],
          'cursor': '100',
          'has_more': true,
        }).verdict,
        PullPageVerdict.reject,
      );
    });

    test('أخطاء جداول ترفض قبل التطبيق', () {
      expect(
        validate({
          'changes': [
            {'local_uuid': 'a'},
          ],
          'cursor': '200',
          'has_more': false,
          'errors': [
            {'entity': 'rooms', 'error': 'boom'},
          ],
        }).verdict,
        PullPageVerdict.reject,
      );
    });

    test('repair_pending فارغ يعيد القراءة بسقف 3', () {
      final data = {
        'changes': <dynamic>[],
        'cursor': '100',
        'has_more': true,
        'repair_pending': true,
      };
      expect(validate(data).verdict, PullPageVerdict.retryRepairPending);
      expect(
        validate(data, repairRetriesUsed: 3).verdict,
        PullPageVerdict.reject,
      );
    });
  });

  group('LWW وحذفيات', () {
    bool wins({
      int localLm = 100,
      int remoteLm = 100,
      Object? localVc = '{}',
      Object? remoteVc = '{}',
      int localV = 1,
      int remoteV = 1,
    }) => remoteWinsLww(
      localLastModified: localLm,
      remoteLastModified: remoteLm,
      localVectorClock: localVc,
      remoteVectorClock: remoteVc,
      localVersion: localV,
      remoteVersion: remoteV,
    );

    test('last_modified أولاً والتعادل الكامل للمحلي', () {
      expect(wins(remoteLm: 101), isTrue);
      expect(wins(remoteLm: 99), isFalse);
      expect(wins(), isFalse);
    });

    test('تعادل: هيمنة متجه ثم version', () {
      expect(
        wins(localVc: '{"a":1}', remoteVc: '{"a":2}'),
        isTrue,
      );
      expect(
        wins(localVc: '{"a":2}', remoteVc: '{"a":1}', remoteV: 9),
        isFalse,
      );
      expect(wins(remoteV: 2), isTrue);
    });

    test('أقدم طابعاً يفوز بـversion أعلى فقط', () {
      expect(wins(remoteLm: 50, remoteV: 2), isTrue);
      expect(wins(remoteLm: 50), isFalse);
    });

    test('حذفية أقدم ترفض وأحدث تطبق', () {
      expect(
        isStaleRemoteTombstone(
          localDeletedAt: null,
          localLastModified: 200,
          localVersion: 2,
          remoteDeletedAt: 150,
          remoteVersion: 2,
        ),
        isTrue,
      );
      expect(
        isStaleRemoteTombstone(
          localDeletedAt: null,
          localLastModified: 200,
          localVersion: 2,
          remoteDeletedAt: 150,
          remoteVersion: 3,
        ),
        isFalse,
      );
      expect(
        isStaleRemoteTombstone(
          localDeletedAt: 300,
          localLastModified: 300,
          localVersion: 2,
          remoteDeletedAt: 250,
          remoteVersion: 9,
        ),
        isTrue,
      );
    });

    test('deleted_at صفر غياب وميلي يرد لثوان', () {
      expect(withoutZeroDeletedAt({'deleted_at': 0, 'a': 1}), {
        'deleted_at': null,
        'a': 1,
      });
      expect(withoutZeroDeletedAt({'deleted_at': 5}), {'deleted_at': 5});
      expect(epochSecondsOf(1700000000000), 1700000000);
      expect(epochSecondsOf('1700000000'), 1700000000);
      expect(epochSecondsOf(null), isNull);
    });

    test('ساعة مصفرة وتزامن ودمج', () {
      expect(isZeroedLocalClock('{"me":1}', '{"srv":5}'), isTrue);
      expect(isZeroedLocalClock('{"me":1}', '{"me":5}'), isFalse);
      expect(vectorClocksConcurrent('{"a":2}', '{"b":1}'), isTrue);
      expect(vectorClocksConcurrent('{}', '{"b":1}'), isFalse);
      expect(
        jsonDecode(mergedVectorClock('{"a":2}', '{"a":1,"b":3}')),
        {'a': 2, 'b': 3},
      );
    });
  });

  group('حجر بلا UUID وشفاء', () {
    test('هوية بصمة لا تتصادم بين مجهولين', () {
      final a = PullQuarantine.identityFor((
        entity: 'unknown',
        record: {'x': 1},
      ));
      final b = PullQuarantine.identityFor((
        entity: 'unknown',
        record: {'x': 2},
      ));
      expect(a, isNot(b));
      expect(a, startsWith('unknown/hash:'));
    });

    test('مرشحو الشفاء بسقف 500', () {
      final q = PullQuarantine();
      q.promote([
        for (var i = 0; i < 600; i++)
          (
            entity: 'rooms',
            record: {'local_uuid': 'u$i', 'room_number': '$i'},
          ),
      ], 1700000000);
      expect(q.collectHealCandidates().length, 500);
    });
  });
}
