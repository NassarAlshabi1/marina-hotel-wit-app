import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/sync_device_id_holder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SyncDeviceIdHolder', () {
    tearDown(() {
      // إعادة الضبط بين الاختبارات حتى لا يتسرب الحالة بين المجموعات.
      SyncDeviceIdHolder.update(null);
    });

    test('current يساوي null قبل أي تحديث', () {
      expect(SyncDeviceIdHolder.current, isNull);
    });

    test('update يحفظ المعرّف ويقرؤه current', () {
      SyncDeviceIdHolder.update('device-abc-123');
      expect(SyncDeviceIdHolder.current, 'device-abc-123');
    });

    test('update يطبّع قيمة المعرّف (إزالة الفراغات)', () {
      SyncDeviceIdHolder.update('  device-xyz  ');
      expect(SyncDeviceIdHolder.current, 'device-xyz');
    });

    test('update يرفض القيم الفارغة ويحوّلها إلى null', () {
      SyncDeviceIdHolder.update('device-1');
      SyncDeviceIdHolder.update('   ');
      expect(SyncDeviceIdHolder.current, isNull);
    });

    test('update يرفض السلاسل التي تبدو JSON (خريطة/قائمة) ويصفّرها', () {
      SyncDeviceIdHolder.update('device-1');
      SyncDeviceIdHolder.update('{"id": 1}');
      expect(SyncDeviceIdHolder.current, isNull);
    });

    test('update(null) يصفّر المعرّف', () {
      SyncDeviceIdHolder.update('device-1');
      SyncDeviceIdHolder.update(null);
      expect(SyncDeviceIdHolder.current, isNull);
    });
  });
}
