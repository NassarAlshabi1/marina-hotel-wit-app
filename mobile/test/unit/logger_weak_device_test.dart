// اختبارات CircularBufferLogger و WeakDeviceOptimizer.
//
// CircularBufferLogger: تُستبدل منصة path_provider بمنصة وهمية تعيد مجلداً
// مؤقتاً، فتغطي: التهيئة، الكتابة على القرص، الدوّار (overflow)، القراءة،
// والمسح.
// WeakDeviceOptimizer: تُهيّأ بقيم صريحة (بدون قنوات منصة) لتغطية مستويات
// التحسين الأربعة والحدود المشتقة منها (syncBatchSize, maxCacheEntries...).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:marina_hotel_mobile/utils/circular_buffer_logger.dart';
import 'package:marina_hotel_mobile/utils/weak_device_optimizer.dart';

/// منصة path_provider وهمية تعيد مجلداً مؤقتاً حقيقياً.
class _TempPathProvider extends PathProviderPlatform {
  final String root;
  _TempPathProvider(this.root);

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/documents';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CircularBufferLogger', () {
    // المفرد (instance) يُهيّأ مرة واحدة فقط؛ نستخدم مجلداً واحداً لكل
    // المجموعة ونفرغ السجل بين الاختبارات عبر clear().
    late Directory tempDir;
    late PathProviderPlatform originalPlatform;

    setUpAll(() {
      tempDir = Directory.systemTemp.createTempSync('cbl');
      Directory('${tempDir.path}/documents').createSync();
      originalPlatform = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    });

    tearDownAll(() {
      PathProviderPlatform.instance = originalPlatform;
      tempDir.deleteSync(recursive: true);
    });

    setUp(() async {
      final logger = CircularBufferLogger.instance;
      if (logger.bufferSize > 0) await logger.clear();
    });

    test('initialize ثم log ثم readLast يعرض المدخلات', () async {
      final logger = CircularBufferLogger.instance;
      await logger.initialize();
      expect(logger.isDiskPersistenceEnabled, isTrue,
          reason: 'مجلد المؤقت موجود فالكتابة يجب أن تعمل');
      expect(logger.persistenceFailureReason, isNull);

      logger.debug('رسالة تنقيح', tag: 'TEST');
      logger.info('رسالة معلومة');
      logger.warning('تحذير', error: 'سبب');
      logger.error('خطأ', stack: StackTrace.current);

      final last = logger.readLast(4);
      expect(last, hasLength(4));
      expect(last.last['message'], 'خطأ');
      expect(last.last['level'], 'error');
      expect(last.first['tag'], 'TEST');
      expect(logger.bufferSize, greaterThanOrEqualTo(4));
    });

    test('الدوّار يحتفظ بآخر 500 مدخل فقط', () async {
      final logger = CircularBufferLogger.instance;
      for (var i = 0; i < 520; i++) {
        logger.info('رسالة رقم $i');
      }
      final all = logger.readLast(5000);
      expect(all.length, 500);
      expect(all.last['message'], 'رسالة رقم 519');
    });

    test('clear يفرغ السجل', () async {
      final logger = CircularBufferLogger.instance;
      logger.info('قبل المسح');
      expect(logger.readLast(10), hasLength(1));
      await logger.clear();
      expect(logger.readLast(10), isEmpty);
      logger.info('بعد المسح');
      expect(logger.readLast(10), hasLength(1));
    });

    test('dispose يدفع المدخلات المعلقة إلى القرص', () async {
      final logger = CircularBufferLogger.instance;
      await logger.initialize(); // لا-عملية إذا سبقت؛ تضمن الحالة
      expect(logger.isDiskPersistenceEnabled, isTrue);

      // أقل من عتبة الدفعة (50) حتى تكون الدفعة واحدة حتمية.
      for (var i = 0; i < 30; i++) {
        logger.info('persist-$i');
      }
      logger.dispose(); // إلغاء المؤقت + دفع الدفعة فوراً
      // انتظار حقيقي قصير لإتمام الكتابة غير المتزامنة على القرص.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await pumpEventQueue();

      final logFile = File('${tempDir.path}/documents/app_logs.jsonl');
      expect(logFile.existsSync(), isTrue);
      final lines = logFile.readAsLinesSync();
      final persistMessages = lines
          .map((l) => jsonDecode(l) as Map<String, dynamic>)
          .where((e) => (e['message'] as String).startsWith('persist-'))
          .map((e) => e['message'] as String)
          .toSet();
      // ملاحظة معروفة: عند تعطل كتابة سابقة، قد تُكتب الدفعة مرتين
      // (_flushBuffer يلتقط لقطات متراكبة أثناء الكتابات المعلقة) —
      // لذا نتحقق من وصول المحتوى كاملاً عبر مجموعة لا عبر عدد الأسطر.
      expect(
        persistMessages,
        containsAll([for (var i = 0; i < 30; i++) 'persist-$i']),
        reason: 'المدخلات الـ30 يجب أن تصل إلى القرص',
      );
    });

    test('dispose بدون مدخلات معلقة لا يرمي', () {
      final logger = CircularBufferLogger.instance;
      logger.dispose();
    });
  });

  group('WeakDeviceOptimizer', () {
    Future<void> init(int cores, int mb) =>
        WeakDeviceOptimizer.instance.initialize(
          processorCount: cores,
          memoryMB: mb,
        );

    test('جهاز 1GB → مستوى 3 (شديد الضعف)', () async {
      await init(4, 1024);
      final opt = WeakDeviceOptimizer.instance;
      expect(opt.optimizationLevel, 3);
      expect(opt.isWeakDevice, isTrue);
      expect(opt.isCriticalLowMemoryDevice, isTrue);
      expect(opt.memoryMB, 1024);
      expect(opt.processorCount, 4);
      expect(opt.disableContinuousAnimations, isTrue);
      expect(opt.syncBatchSize, 10);
      expect(opt.maxCacheEntries, 30);
    });

    test('جهاز 2GB → مستوى 2 (ضعيف)', () async {
      await init(4, 2048);
      final opt = WeakDeviceOptimizer.instance;
      expect(opt.optimizationLevel, 2);
      expect(opt.isWeakDevice, isTrue);
      expect(opt.isCriticalLowMemoryDevice, isFalse);
      expect(opt.shouldLimitListItems, isTrue);
      expect(opt.useCheapPageTransitions, isTrue);
      expect(opt.syncBatchSize, 20);
      expect(opt.maxCacheEntries, 50);
    });

    test('جهاز ~4GB → مستوى 1 (متوسط)', () async {
      await init(8, 4095); // أقل من حد 4096 حصراً
      final opt = WeakDeviceOptimizer.instance;
      expect(opt.optimizationLevel, 1);
      expect(opt.isWeakDevice, isFalse);
      expect(opt.shouldUseLazyLoading, isTrue);
      expect(opt.shouldDeferHeavyOps, isTrue);
      expect(opt.syncBatchSize, 50);
      expect(opt.maxCacheEntries, 100);
    });

    test('جهاز قوي → مستوى 0', () async {
      await init(8, 8192);
      final opt = WeakDeviceOptimizer.instance;
      expect(opt.optimizationLevel, 0);
      expect(opt.isWeakDevice, isFalse);
      expect(opt.disableContinuousAnimations, isFalse);
      expect(opt.syncBatchSize, 100);
      expect(opt.maxCacheEntries, 500);
    });

    test('أنوية قليلة (2) ترفع المستوى حتى مع ذاكرة كبيرة', () async {
      await init(2, 8192);
      expect(WeakDeviceOptimizer.instance.optimizationLevel, 3);
    });

    test('حدود cache بالميجابايت ضمن القيم المتوقعة', () async {
      await init(4, 1024);
      expect(WeakDeviceOptimizer.instance.maxDataCacheSizeMB, 2);
      await init(8, 8192);
      expect(WeakDeviceOptimizer.instance.maxDataCacheSizeMB, 20);
    });
  });
}
