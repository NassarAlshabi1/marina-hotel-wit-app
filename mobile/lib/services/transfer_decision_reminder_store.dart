import 'package:shared_preferences/shared_preferences.dart';

import 'guest_settlement_engine.dart';

/// تذكير بآخر اختيار نقل غرفة فقط (خطة التسوية §11.2): يعرض
/// الحوار «آخر مرة اخترت الاستمرار/الإيقاف» دون أي افتراضي صامت —
/// القرار يُطلب صراحة في كل نقل، والتذكير لا يختار عن المستخدم
/// ولا يُمرَّر للمستودع إلا بضغطة صريحة. قيمة غير حساسة واحدة.
abstract final class TransferDecisionReminderStore {
  static const String _key = 'last_transfer_decision';

  static Future<TransferDecision?> loadLastDecision() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    for (final decision in TransferDecision.values) {
      if (decision.name == raw) return decision;
    }
    return null;
  }

  static Future<void> remember(TransferDecision decision) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, decision.name);
  }
}
