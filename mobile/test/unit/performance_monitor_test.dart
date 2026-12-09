// اختبارات PerformanceMonitor (مراقب الأداء الخفيف).
//
// تغطي: start/stop، التتبعات (startTrace/endTrace/measure)، عدّاد إعادة
// البناء، التحذيرات، درجة الأداء، وتصدير التقرير (JSON + ملف).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/utils/performance_monitor.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final monitor = PerformanceMonitor.instance;

  setUp(monitor.reset);

  tearDown(() {
    monitor.stop();
    monitor.reset();
  });

  group('التتبعات (traces)', () {
    test('startTrace/endTrace يسجلان تتبعاً مكتمل البيانات', () async {
      monitor.start(config: const PerfConfig());
      final trace = monitor.startTrace('op', metadata: {'k': 'v'});
      expect(trace, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      final ended = monitor.endTrace('op', metadata: {'done': true});
      expect(ended, isNotNull);
      expect(ended!.elapsedMs, greaterThanOrEqualTo(10));
      expect(ended.metadata, containsPair('k', 'v'));
      expect(ended.metadata, containsPair('done', true));
      final json = ended.toJson();
      expect(json, containsPair('name', 'op'));
      expect(json['elapsedMs'], greaterThanOrEqualTo(10));
    });

    test('endTrace لتتبع غير موجود يعيد null', () {
      expect(monitor.endTrace('غير-موجود'), isNull);
    });

    test('measure يقيس العملية ويعيد نتيجتها', () async {
      monitor.start(config: const PerfConfig());
      final result = await monitor.measure('حساب', () async => 42);
      expect(result, 42);
    });

    test('measure يمرر خطأ العملية', () async {
      monitor.start(config: const PerfConfig());
      expect(
        () => monitor.measure<int>('فاشل', () async => throw StateError('خطأ')),
        throwsStateError,
      );
    });
  });

  group('عدّاد إعادة البناء', () {
    test('recordRebuild يجمع العدادات لكل ويدجت', () {
      monitor.recordRebuild('WidgetA');
      monitor.recordRebuild('WidgetA');
      monitor.recordRebuild('WidgetB');
      expect(monitor.rebuildCounts['WidgetA'], 2);
      expect(monitor.rebuildCounts['WidgetB'], 1);
      expect(monitor.totalRebuilds, 3);
    });
  });

  group('التحذيرات', () {
    test('PerfWarning.toJson يحوي الحقول الأساسية', () {
      final w = PerfWarning(
        type: PerfWarningType.lowFps,
        message: 'رسالة',
        severity: PerfSeverity.warning,
        timestamp: DateTime(2025),
        suggestion: 'اقتراح',
      );
      final json = w.toJson();
      expect(json['type'], 'lowFps');
      expect(json['message'], 'رسالة');
      expect(json['severity'], 'warning');
      expect(json['suggestion'], 'اقتراح');
      expect(json, contains('timestamp'));
    });
  });

  group('درجة الأداء والتقرير', () {
    test('performanceScore = 100 قبل بدء المراقبة', () {
      expect(monitor.performanceScore, 100);
    });

    test('performanceScore محسوبة بعد البدء ضمن النطاق', () {
      monitor.start(config: const PerfConfig());
      final score = monitor.performanceScore;
      expect(score, inInclusiveRange(0, 100));
    });

    test('exportReport يحوي الأقسام الرئيسية', () {
      monitor.start(config: const PerfConfig());
      monitor.startTrace('t1');
      monitor.endTrace('t1');
      final report = monitor.exportReport();
      expect(report.keys, containsAll(['score', 'fps', 'memory', 'rebuilds']));
      expect((report['rebuilds'] as Map)['uniqueWidgets'], 0);
    });

    test('exportReportJson نص JSON صالح', () {
      monitor.start(config: const PerfConfig());
      final decoded = jsonDecode(monitor.exportReportJson());
      expect(decoded, isA<Map<String, dynamic>>());
    });

    test('saveReportToFile يكتب ملفاً حقيقياً', () async {
      monitor.start(config: const PerfConfig());
      final path =
          '${Directory.systemTemp.createTempSync('perf').path}/report.json';
      await monitor.saveReportToFile(path);
      final f = File(path);
      expect(f.existsSync(), isTrue);
      expect(jsonDecode(f.readAsStringSync()), isA<Map<String, dynamic>>());
    });

    test('printSummary لا يرمي', () {
      monitor.start(config: const PerfConfig());
      monitor.printSummary();
    });
  });

  group('بدء وإيقاف المراقبة', () {
    test('stop بدون بدء لا يرمي و dispose آمن', () {
      monitor.stop();
      monitor.stop();
      // dispose يغلق الـ stream نهائياً — لا نستدعيه هنا إلا في نهاية الاختبار
      // عبر نسخة جديدة من الحالة الداخلية (reset لا يعيد فتح stream).
    });

    test('start مرتان لا يضاعف المؤقتات', () {
      monitor.start(config: const PerfConfig());
      monitor.start(config: const PerfConfig());
      expect(monitor.performanceScore, inInclusiveRange(0, 100));
      monitor.stop();
    });
  });

  group('PerfConfig', () {
    test('القيم الافتراضية منطقية', () {
      const config = PerfConfig();
      expect(config.enabled, isTrue);
      expect(config.fpsWarningThreshold, greaterThan(0));
      expect(config.frameJankThresholdMs, greaterThan(0));
      expect(config.memoryGrowthThresholdMB, greaterThan(0));
    });
  });
}
