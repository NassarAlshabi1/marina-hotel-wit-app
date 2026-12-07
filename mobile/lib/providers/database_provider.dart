import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/local_db.dart';

/// قاعدة البيانات المشتركة.
///
/// في ملف مستقل حتى يستطيع مزوّدو Appwrite قراءتها دون استيراد
/// [repository_providers] بالكامل (كان ذلك ينشئ دورة استيراد).
final databaseProvider = Provider<AppDatabase>(
  (ref) => DatabaseManager.instance,
);
