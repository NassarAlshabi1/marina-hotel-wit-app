import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _lowRamPerfTestEnabled = bool.fromEnvironment('MARINA_LOW_RAM_PERF_TEST');
const _testUsername = 'ci_perf';
const _testPassword = 'marinaci';
const _navigationPermissions = <String>[
  'dashboard',
  'bookings',
  'payments',
  'expenses',
  'rooms',
  'reports',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'CI account exists only in the explicit low-RAM performance build',
    () async {
      final store = AuthLocalStore(
        accountCache: _MemoryAuthAccountCache(),
        cloudAccountsLoader: ({bool includeInactive = false}) async =>
            <String, Map<String, dynamic>>{},
      );

      expect(store.isFixedAccount(_testUsername), _lowRamPerfTestEnabled);
      final user = await store.validateCredentials(
        _testUsername,
        _testPassword,
      );
      expect(user != null, _lowRamPerfTestEnabled);

      if (user != null) {
        expect(user['user_type'], 'employee');
        expect(user['permissions'], containsAll(_navigationPermissions));
        expect(user['permissions'], isNot(contains('all')));
      }
    },
  );
}

class _MemoryAuthAccountCache implements AuthAccountCache {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}
