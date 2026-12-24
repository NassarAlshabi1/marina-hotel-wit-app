import 'package:shared_preferences/shared_preferences.dart';

import '../utils/safe_prefs.dart';

class SettingsProvider {
  static const String _cutoffHourKey = 'hotel_cutoff_hour';

  /// الحصول على ساعة القطع لاحتساب الليالي (الافتراضي 14)
  static Future<int> getCutoffHour() async {
    final prefs = await SharedPreferences.getInstance();
    // فاسد/خارج 0..23 ⇒ 14 الافتراضي، لا قصّ صامت ولا رمي.
    return prefs.safeInt(_cutoffHourKey, fallback: 14, min: 0, max: 23);
  }

  /// تعيين ساعة القطع لاحتساب الليالي (0-23)
  static Future<void> setCutoffHour(int hour) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_cutoffHourKey, hour);
  }
}
