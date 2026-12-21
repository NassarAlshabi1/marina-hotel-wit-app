import '../../models/shift_note_adapter.dart' as adapter;
import '../auth_local_store.dart';
import '../daos/outbox_dao.dart';
import '../daos/shift_notes_dao.dart';
import '../local_db.dart';

class SimpleNotesRepository {
  SimpleNotesRepository(this.db) : dao = ShiftNotesDao(db, OutboxDao(db));

  final AppDatabase db;
  final ShiftNotesDao dao;

  // جلب جميع الملاحظات
  Future<List<adapter.ShiftNote>> getAllNotes() async {
    final dbNotes = await dao.getAllNotes();
    return dbNotes.map(_convertToModel).toList();
  }

  // جلب الملاحظات غير المقروءة
  Future<List<adapter.ShiftNote>> getUnreadNotes() async {
    final dbNotes = await dao.getUnreadNotes();
    return dbNotes.map(_convertToModel).toList();
  }

  // جلب الملاحظات عالية الأولوية
  Future<List<adapter.ShiftNote>> getHighPriorityNotes() async {
    final dbNotes = await dao.getHighPriorityNotes();
    return dbNotes.map(_convertToModel).toList();
  }

  // إضافة ملاحظة جديدة
  Future<int> addNote({
    required String title,
    required String content,
    String priority = 'medium',
    String shiftType = 'all',
    DateTime? expiresAt,
  }) {
    return dao.addNote(
      title: title,
      content: content,
      priority: priority,
      shiftType: shiftType,
      expiresAt: expiresAt?.toIso8601String(),
    );
  }

  // تحديث ملاحظة
  Future<bool> updateNote(
    String id, {
    String? title,
    String? content,
    String? priority,
    String? shiftType,
    DateTime? expiresAt,
  }) {
    final intId = int.tryParse(id) ?? 0;
    return dao.updateNote(
      intId,
      title: title,
      content: content,
      priority: priority,
      shiftType: shiftType,
      expiresAt: expiresAt?.toIso8601String(),
    );
  }

  // إنجاز ملاحظة (تعليمها مقروءة) ببوابة notes.complete الصريح
  // أو notes.update الفعلي أو المدير — حارس مستودع.
  Future<bool> markAsRead(String id) async {
    await AuthLocalStore().requireSessionPermission(
      'notes',
      'complete',
      'ليست لديك صلاحية إنجاز ملاحظة — راجع مدير النظام',
    );
    final intId = int.tryParse(id) ?? 0;
    return dao.markAsRead(intId);
  }

  Future<bool> markAsUnread(String id) {
    final intId = int.tryParse(id) ?? 0;
    return dao.markAsUnread(intId);
  }

  // حذف ملاحظة
  Future<bool> deleteNote(String id) {
    final intId = int.tryParse(id) ?? 0;
    return dao.deleteNote(intId);
  }

  // عدد الملاحظات غير المقروءة
  Future<int> getUnreadCount() => dao.getUnreadCount();

  // مراقبة التغييرات
  Stream<List<adapter.ShiftNote>> watchAllNotes() {
    return dao.watchAllNotes().map(
      (dbNotes) => dbNotes.map(_convertToModel).toList(),
    );
  }

  Stream<int> watchUnreadCount() => dao.watchUnreadCount();

  // تحويل من نوع قاعدة البيانات إلى نوع النموذج
  adapter.ShiftNote _convertToModel(ShiftNote dbNote) {
    final priority = dbNote.priority == 'high'
        ? adapter.NotePriority.high
        : dbNote.priority == 'medium'
        ? adapter.NotePriority.medium
        : adapter.NotePriority.low;
    final shiftType = dbNote.shiftType == 'morning'
        ? adapter.ShiftType.morning
        : dbNote.shiftType == 'evening'
        ? adapter.ShiftType.evening
        : dbNote.shiftType == 'night'
        ? adapter.ShiftType.night
        : adapter.ShiftType.all;

    return adapter.ShiftNote(
      id: dbNote.id.toString(),
      title: dbNote.title,
      content: dbNote.content,
      priority: priority,
      shiftType: shiftType,
      createdAt: dbNote.createdAtIso != null
          ? DateTime.parse(dbNote.createdAtIso!)
          : DateTime.fromMillisecondsSinceEpoch(dbNote.createdAt * 1000),
      expiresAt: dbNote.expiresAt != null
          ? DateTime.tryParse(dbNote.expiresAt!)
          : null,
      isRead: dbNote.isRead == 1,
      createdBy: dbNote.createdBy,
    );
  }
}
