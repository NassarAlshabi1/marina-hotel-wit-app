import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/device_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('AppwriteDeviceIdentity', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('prefers the registered Appwrite device document ID', () async {
      SharedPreferences.setMockInitialValues({
        'appwrite_device_id': '  cloud-device-uuid  ',
        'appwrite_device_local_uuid': 'local-device-uuid',
      });

      expect(await AppwriteDeviceIdentity.resolve(), 'cloud-device-uuid');
    });

    test('uses the local UUID when no registered ID is available', () async {
      const localUuid = '341348f5-33b7-4e67-a89d-2802a150d659';
      SharedPreferences.setMockInitialValues({
        'appwrite_device_id': '   ',
        'appwrite_device_local_uuid': localUuid,
        'appwrite_delta_device_id': 'legacy-delta-id',
      });

      expect(await AppwriteDeviceIdentity.resolve(), localUuid);
    });

    test(
      'does not use a legacy delta ID as a separate vector-clock actor',
      () async {
        SharedPreferences.setMockInitialValues({
          'appwrite_delta_device_id': 'legacy-delta-id',
        });

        expect(await AppwriteDeviceIdentity.resolve(), isNull);
      },
    );

    test('rejects JSON objects and arrays as device identifiers', () {
      expect(AppwriteDeviceIdentity.normalize('{"device-a":2}'), isNull);
      expect(AppwriteDeviceIdentity.normalize('["device-a"]'), isNull);
      expect(
        AppwriteDeviceIdentity.normalize('cloud-device-uuid'),
        'cloud-device-uuid',
      );
    });
  });
}
