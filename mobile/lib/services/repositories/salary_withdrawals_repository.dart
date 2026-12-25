import 'dart:async';

import 'package:drift/drift.dart' as d;

import '../../utils/app_logger.dart';
import '../../utils/expense_reason_matcher.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../adapters/source.dart';
import '../appwrite_sync_manager.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';
import '../telegram/telegram_notification_service.dart';
import '../telegram/whatsapp_notification_service.dart';

class SalaryWithdrawalsRepository {
  SalaryWithdrawalsRepository(this._db) : _outboxDao = OutboxDao(_db);
  final AppDatabase _db;
  final OutboxDao _outboxDao;

  /// ✅ (2026-09-10) جذر «107 سجل محجوب: أب غير محلول» — جلب
  /// local_uuid الموظف لحقنه في حمولات outbox كمرجع مستقر عبر
  /// الأجهزة. employee_id وحده رقم محلي على جهاز المصدر ولا يحل
  /// خادمياً (D1 server_id عمود هجرة فقط، createRecord يجبره null
  /// وecho-filter يمنع عودة صف الأب لجهاز مصدره). يُرجع null إن
  /// غاب الموظف (يتيم بنيوي) فيغيب المفتاح من الحمولة بلا ضرر —
  /// الحجر التدريجي على العميل يعزل السجلات اليتيمة تلقائياً.
  Future<String?> _employeeUuidRef(int employeeId) async {
    if (employeeId <= 0) {
      return null;
    }
    try {
      final row = await _db
          .customSelect(
            'SELECT local_uuid FROM employees WHERE id = ? LIMIT 1',
            variables: [d.Variable.withInt(employeeId)],
          )
          .getSingleOrNull();
      return row?.data['local_uuid'] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<String> _requireEmployeeUuidRef(int employeeId) async {
    final uuid = await _employeeUuidRef(employeeId);
    if (uuid == null || uuid.trim().isEmpty) {
      throw StateError(
        'تعذر حفظ السحب: لا يوجد local_uuid صالح للموظف #$employeeId.',
      );
    }
    return uuid.trim();
  }

  /// ✅ كتابة expense_id في عمود SQL خام بعد كل إدراج/تحديث
  /// العمود أُضيف عبر Migration 40 ولا يوجد في الـ data class المُولّد
  Future<void> _setExpenseIdRaw(int salaryWithdrawalId, int expenseId) async {
    try {
      await _db.customStatement(
        'UPDATE salary_withdrawals SET expense_id = ? WHERE id = ?',
        [expenseId, salaryWithdrawalId],
      );
    } catch (_) {
      // العمود قد لا يكون موجوداً في الإصدارات القديمة — نتخطى بصمت
    }
  }

  Future<String?> _expenseUuidRef(int expenseId) async {
    if (expenseId <= 0) return null;
    final row = await _db
        .customSelect(
          'SELECT local_uuid FROM expenses WHERE id = ? LIMIT 1',
          variables: [d.Variable.withInt(expenseId)],
        )
        .getSingleOrNull();
    return row?.data['local_uuid'] as String?;
  }

  Future<void> _linkExpenseToWithdrawal({
    required int expenseId,
    required String withdrawalUuid,
    required int clientTs,
    bool originIsServer = false,
  }) async {
    // ✅ إعادة البطاقة: مؤشر يشير إلى سجل محذوف ناعماً (تحويل المصروف من
    // «رواتب» إلى نوع آخر ثم العودة) لا يُعدّ رابطاً حياً — نسمح بإعادة
    // التوجيه. الحماية الأصلية تبقى للمؤشر الحي: نرفض السحب من سجل نشط
    // حتى لا نسلب رابط سحوبة قائمة.
    final setClause = originIsServer
        ? 'withdrawal_uuid = ?'
        : 'withdrawal_uuid = ?, updated_at = ?, last_modified = ?, '
              'last_modified_epoch = ?, version = version + 1';
    final variables = <d.Variable<Object>>[
      d.Variable.withString(withdrawalUuid),
      if (!originIsServer) ...[
        d.Variable.withInt(clientTs),
        d.Variable.withInt(clientTs),
        d.Variable.withInt(clientTs),
      ],
      d.Variable.withInt(expenseId),
      d.Variable.withString(withdrawalUuid),
    ];
    final changed = await _db.customUpdate(
      'UPDATE expenses SET $setClause '
      'WHERE id = ? AND ( '
      '  withdrawal_uuid IS NULL '
      '  OR withdrawal_uuid = ? '
      '  OR withdrawal_uuid NOT IN ( '
      '    SELECT local_uuid FROM salary_withdrawals WHERE deleted_at IS NULL '
      '  ) '
      ') ',
      variables: variables,
      updates: {_db.expenses},
    );
    if (changed != 1) {
      throw StateError(
        'Expense $expenseId is missing or already linked to another withdrawal',
      );
    }
  }

  Future<void> _queueExpenseReverseLink({
    required String expenseUuid,
    required String withdrawalUuid,
    required int clientTs,
  }) async {
    final expense =
        await (_db.select(_db.expenses)
              ..where((e) => e.localUuid.equals(expenseUuid))
              ..limit(1))
            .getSingleOrNull();
    if (expense == null) {
      throw StateError('Expense $expenseUuid disappeared before outbox update');
    }
    final payload = _outboxDao.adapters.expenses.toJsonForSource(
      expense,
      src: Source.appwrite,
    );
    payload['withdrawalUuid'] = withdrawalUuid;
    await _outboxDao.merge(
      entity: 'expenses',
      op: 'update',
      localUuid: expenseUuid,
      payload: payload,
      clientTs: clientTs,
    );
  }

  /// إنشاء سجل سحب راتب مرتبط بمصروف
  /// [notify] = false عندما أنشأ المستدعي المصروف المقابل بنفسه وأرسل
  /// الإشعار (زواج السحب المباشر بمصروف — شاشة الموظفين) لمنع ازدواج الإشعارات
  Future<int> createFromExpense({
    required int expenseId,
    required int employeeId,
    required String reason,
    required double amount,
    required String date,
    String? hotelDayKey,
    String? withdrawalType,
    String? description,
    String? recorderName,
    bool originIsServer = false,
    bool notify = true,
  }) async {
    final now = Time.nowEpoch();
    final uuid = IdGen.uuid();
    // ✅ (إسناد 2026-09-14 — نفس عقد createDirect) السحبة تُوسم
    // بجهاز تسجيلها ليصل الإسناد للسحابة ويُعرض في التقارير بدل
    // «سجل بلا صاحب». القيمة فارغة قبل تهيئة مزامنة الجهاز.
    final deviceId = AppwriteSyncManager.currentDeviceIdStatic ?? '';
    // ✅ (2026-09-19) مرجع الموظف المستقر — يُخزَّن في العمود الجديد
    // (migration 68) فيُرسل مع كل دفعة مزامنة لاحقة عبر toJson.
    final employeeUuid = await _requireEmployeeUuidRef(employeeId);
    final expenseUuid = await _expenseUuidRef(expenseId);

    final id = await _db.transaction(() async {
      final companion = SalaryWithdrawalsCompanion(
        localUuid: d.Value(uuid),
        serverId: const d.Value(null),
        employeeId: d.Value(employeeId),
        employeeUuid: d.Value(employeeUuid),
        expenseUuid: expenseUuid != null
            ? d.Value(expenseUuid)
            : const d.Value.absent(),
        amount: d.Value(amount),
        withdrawDate: d.Value(date),
        reason: d.Value(reason),
        recorderName: recorderName != null && recorderName.isNotEmpty
            ? d.Value(recorderName)
            : const d.Value(null),
        deviceId: d.Value(deviceId),
        hotelDayKey: d.Value(hotelDayKey ?? _computeHotelDayKey(date)),
        withdrawalType: d.Value(withdrawalType),
        description: d.Value(description),
        createdAt: d.Value(now),
        updatedAt: d.Value(now),
        deletedAt: const d.Value(null),
        lastModified: d.Value(now),
        createdAtEpoch: d.Value(now),
        lastModifiedEpoch: d.Value(now),
        version: const d.Value(1),
        origin: d.Value(originIsServer ? 'server' : 'local'),
        vectorClock: const d.Value('{}'),
      );
      final id = await _db.into(_db.salaryWithdrawals).insert(companion);

      if (expenseId > 0) {
        await _setExpenseIdRaw(id, expenseId);
        if (expenseUuid != null) {
          await _linkExpenseToWithdrawal(
            expenseId: expenseId,
            withdrawalUuid: uuid,
            clientTs: now,
            originIsServer: originIsServer,
          );
        }
        if (!originIsServer && expenseUuid != null) {
          await _queueExpenseReverseLink(
            expenseUuid: expenseUuid,
            withdrawalUuid: uuid,
            clientTs: now,
          );
        }
      }

      if (!originIsServer) {
        final payload = <String, dynamic>{
          'employeeId': employeeId,
          'amount': amount,
          'withdrawDate': date,
          'reason': reason,
          'hotelDayKey': hotelDayKey ?? _computeHotelDayKey(date),
          'withdrawalType': withdrawalType,
          'description': description,
          // ✅ الطابعان يُرسَلان معاً — نفس عقد payload_mapper لبقية
          // الكيانات. غياب last_modified_epoch يجعل الـworker يهبطه 0
          // بينما last_modified يبقى حيّاً ⇒ طابعان متناقضان في D1
          // يُرَدَّمان لكل جهاز عند السحب.
          'lastModified': now,
          'lastModifiedEpoch': now,
        };
        // ✅ (2026-09-10) جذر «107 سجل محجوب»: الحمولة يجب أن تحمل
        // employeeUuid (مرجع مستقر عبر الأجهزة) — employee_id وحده رقم
        // محلي على جهاز المصدر ولا يحل خادمياً (server_id عمود هجرة فقط).
        payload['employeeUuid'] = employeeUuid;
        // ✅ (إسناد 2026-09-14) deviceId دائماً + recorderName عند
        // توفره — نفس عقد createDirect (يرتفعان في حقل name السحابي).
        payload['deviceId'] = deviceId;
        if (recorderName != null && recorderName.isNotEmpty) {
          payload['recorderName'] = recorderName;
        }
        if (expenseId > 0) {
          payload['expenseId'] = expenseId;
          if (expenseUuid != null) payload['expenseUuid'] = expenseUuid;
        }
        await _outboxDao.merge(
          entity: 'salary_withdrawals',
          op: 'create',
          localUuid: uuid,
          payload: payload,
          clientTs: now,
        );
      }

      return id;
    });

    // الإشعارات لا تدخل في المعاملة حتى لا تطيل قفل SQLite أو تُرسل قبل
    // نجاح حفظ السجل وoutbox. لا نرسلها للبيانات المسحوبة من الخادم.
    if (!originIsServer && notify) {
      unawaited(
        WhatsAppNotificationService.instance.notifyNewExpense(
          category: 'سحب راتب',
          amount: amount,
          description: reason,
        ),
      );
      unawaited(
        TelegramNotificationService.instance.notifyNewExpense(
          category: 'سحب راتب',
          amount: amount,
          description: reason,
        ),
      );
    }

    return id;
  }

  /// ✅ (2026-09-25) إصلاح «المصروف المعدّل يتكرر في التقرير»:
  ///
  /// سجلات قديمة أنشأتها إصدارات سابقة بلا أي ربط (expense_id=NULL
  /// وreason بلا exp_ وليست direct_withdrawal) كانت تُخفى في تقرير
  /// المصروفات حصراً عبر «المطابقة بالبيانات» (نوع راتب + موظف + يوم
  /// + مبلغ متطابق — الطريقة 3 في expenses_report_screen). أول تعديل
  /// لمبلغ المصروف يكسر تطابق المبلغ فيصبح السحب القديم يتيمًا يظهر
  /// مكررًا في التقرير مع ازدواج في المجموع — وهو العَرَض المُبلَّغ.
  ///
  /// يُستدعى من مسار التعديل **قبل** تحديث المصروف (القيم القديمة
  /// مطلوبة للمطابقة): أي سحوبة حية بلا أي ربط تطابق قيم المصروف
  /// القديمة (نفس الموظف + نفس |المبلغ| + نفس اليوم الفندقي أو
  /// التاريخ) تُحذف ناعمًا وتُزامَن عبر outbox — فهي نسخة مكررة
  /// قديمة من نفس الحدث المالي.
  ///
  /// الحذر (منع الإيجابيات الكاذبة): السحوبات المباشرة
  /// (direct_withdrawal_) وكل سحوبة تحمل أي ربط exp_ أو expense_id
  /// مستثناة صراحة — ملكية المسار الرئيسي في saveFromExpense.
  Future<void> softDeleteUnlinkedDuplicatesForExpense({
    required int expenseId,
    required int? relatedEmployeeId,
    required double oldAmountAbs,
    required String oldDate,
    required String? oldHotelDayKey,
  }) async {
    if (relatedEmployeeId == null) return;
    try {
      final rows = await _db
          .customSelect(
            'SELECT id, local_uuid, server_id, employee_id, version, '
            'amount, reason, hotel_day_key, withdraw_date, expense_id '
            'FROM salary_withdrawals '
            'WHERE deleted_at IS NULL AND employee_id = ? '
            'AND ABS(amount) = ABS(?)',
            variables: [
              d.Variable.withInt(relatedEmployeeId),
              d.Variable<double>(oldAmountAbs.abs()),
            ],
          )
          .get();
      if (rows.isEmpty) return;

      final now = Time.nowEpoch();

      for (final row in rows) {
        // مربوطة بأي مصروف عبر العمود الخام → ملكية المسار الرئيسي
        final rawExpenseId = row.data['expense_id'];
        if (rawExpenseId is int && rawExpenseId > 0) continue;

        final reason = row.data['reason'] as String?;
        // السحوبات المباشرة كيان مستقل بلا مصروف مقابل — لا تُلمس
        if (reason != null && reason.startsWith('direct_withdrawal_')) {
          continue;
        }
        // أي ربط exp_ (لهذا المصروف أو غيره) يُدار عبر المسار الرئيسي
        if (reason != null && reason.contains('exp_')) continue;

        // مطابقة اليوم الفندقي المحلول للطرفين (المخزّن يغلب).
        final hdKey = row.data['hotel_day_key'] as String?;
        final wDate = row.data['withdraw_date'] as String? ?? '';
        final oldKey = HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: oldHotelDayKey,
          date: oldDate,
        );
        final wKey = HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: hdKey,
          date: wDate,
        );
        final dayMatches = oldKey != null && oldKey == wKey;
        if (!dayMatches) continue;

        final id = row.read<int>('id');
        final uuid = row.read<String>('local_uuid');
        final serverId = row.data['server_id'] as int?;
        final version = (row.data['version'] as int?) ?? 1;
        final employeeId = row.read<int>('employee_id');

        await (_db.update(
          _db.salaryWithdrawals,
        )..where((t) => t.id.equals(id))).write(
          SalaryWithdrawalsCompanion(
            deletedAt: d.Value(now),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            lastModifiedEpoch: d.Value(now),
            version: d.Value(version + 1),
          ),
        );

        final staleUuidRef = await _employeeUuidRef(employeeId);
        await _outboxDao.merge(
          entity: 'salary_withdrawals',
          op: 'update',
          localUuid: uuid,
          serverId: serverId,
          payload: {
            'employeeId': employeeId,
            if (staleUuidRef != null) 'employeeUuid': staleUuidRef,
            'deletedAt': now,
            'lastModified': now,
            'lastModifiedEpoch': now,
          },
          clientTs: now,
        );
      }
    } catch (_) {
      // العمود expense_id قد لا يكون موجوداً في إصدارات قديمة جداً —
      // التنظيف تحسينٌ لا شرط للصحة؛ تجاهل آمن (نفس عقد الملف).
    }
  }

  /// حفظ أو تحديث سجل سحب راتب مرتبط بمصروف (UPSERT via expense_id)
  /// ✅ إصلاح خبير: البحث أولاً عبر عمود expense_id ثم عبر reason
  /// تغليف العملية في معاملة لضمان اتساق البيانات
  Future<void> saveFromExpense({
    required int expenseId,
    required int employeeId,
    required String action,
    required double amount,
    required String date,
    String? note,
    String? hotelDayKey,
    double? previousAmount,
    int? previousEmployeeId,
    bool originIsServer = false,
  }) async {
    // ✅ (2026-09-19) UUID الموظف — يُخزن مع السجل الجديد عند الإنشاء
    final employeeUuid = _requireEmployeeUuid(
      await _employeeUuidFor(employeeId),
      employeeId,
    );

    // ✅ (هجرة 68) صف المصروف نفسه — مصدر حقول الهوية للمطابقة والختم.
    // التمييز هنا بهوية العملية نفسها (UUID)، وليس باسم الموظف أو اليوم
    // أو المبلغ: سحبتان متطابقتا البيانات تبقى كل منهما عملية مستقلة.
    final expenseRow =
        await (_db.select(_db.expenses)
              ..where((e) => e.id.equals(expenseId))
              ..limit(1))
            .getSingleOrNull();
    final expenseLocalUuid = (expenseRow?.localUuid ?? '').trim();

    // البحث عن سجل موجود
    SalaryWithdrawal? matched;

    // ✅ نسخ مكررة لنفس الهوية: أكثر من مرآة تعلن ارتباطها بنفس المصروف
    // (تصادم إنشاء مزدوج عبر الأجهزة لنفس العملية). تُعالج في المعاملة:
    // تُعتمد الأحدث كممثل وحيد للعملية وتُحذف البقية حذفًا ناعماً —
    // العملية الواحدة تُحتسب مرة واحدة فقط في التقارير والمزامنة.
    final identityDuplicates = <SalaryWithdrawal>[];

    // الطريقة 0 (هوية العملية): الرابط الدائم سحبة↔مصروف بالـ UUID —
    // حتمي وعابر للأجهزة، يُرجّح على كل الطرق الرقمية/البيانية الأقدم.
    if (expenseLocalUuid.isNotEmpty) {
      // 0-أ: المرآة التي تعلن ارتباطها بهذا المصروف بهويته (سحبة → مصروف)
      final byExpenseUuid =
          await (_db.select(_db.salaryWithdrawals)..where(
                (t) =>
                    t.expenseUuid.equals(expenseLocalUuid) &
                    t.deletedAt.isNull(),
              ))
              .get();
      if (byExpenseUuid.isNotEmpty) {
        if (byExpenseUuid.length == 1) {
          matched = byExpenseUuid.first;
        } else {
          // أكثر من نسخة لنفس العملية — اعتمد الأحدث تحديثاً (وبالتعادل
          // الأعلى معرفاً) وأزل البقية كيلا يُحتسب المبلغ مرتين.
          final sorted = [...byExpenseUuid]
            ..sort((a, b) {
              if (a.updatedAt != b.updatedAt) {
                return b.updatedAt.compareTo(a.updatedAt);
              }
              return b.id.compareTo(a.id);
            });
          matched = sorted.first;
          identityDuplicates.addAll(sorted.skip(1));
        }
      }

      // 0-ب: الختم العكسي على المصروف (مصروف → سحبة). يُتجاهل الختم
      // الذاتي الفاسد (خطأ تاريخي كان يختم المصروف بهويته هو).
      if (matched == null) {
        final stampedUuid = (expenseRow?.withdrawalUuid ?? '').trim();
        if (stampedUuid.isNotEmpty && stampedUuid != expenseLocalUuid) {
          final stamped =
              await (_db.select(_db.salaryWithdrawals)
                    ..where(
                      (t) =>
                          t.localUuid.equals(stampedUuid) &
                          t.deletedAt.isNull(),
                    )
                    ..limit(1))
                  .getSingleOrNull();
          if (stamped != null) {
            // ✅ حارس الاختطاف: إن كانت المرآة المختومة تعلن بهويتها
            // انتماءها لمصروف آخر قائم فهي تخصّه — الختم الفاسد على
            // هذا المصروف لا يخوّل اختطافها.
            final declared = (stamped.expenseUuid ?? '').trim();
            final belongsToOther =
                declared.isNotEmpty &&
                declared != expenseLocalUuid &&
                await _activeExpenseExistsByUuid(declared);
            if (!belongsToOther) {
              matched = stamped;
            }
          }
        }
      }
    }

    // الطريقة 1: بحث عبر عمود expense_id (روابط رقمية محلية — تراثية)
    // ✅ (المرحلة 0 — P0.3) تُفحص كل المرشحات عبر _ownedByDeviceOrEmployee
    // بدل LIMIT 1 أعمى — المرآة الأجنبية المتصادمة تُتجاوز لا تُختار.
    if (matched == null) {
      try {
        final rows = await _db
            .customSelect(
              'SELECT id FROM salary_withdrawals WHERE expense_id = ? AND deleted_at IS NULL',
              variables: [d.Variable.withInt(expenseId)],
            )
            .get();
        for (final row in rows) {
          // نقرأ بيانات السجل من جدول salary_withdrawals عبر Drift
          final byId =
              await (_db.select(_db.salaryWithdrawals)
                    ..where((t) => t.id.equals(row.read<int>('id')))
                    ..limit(1))
                  .getSingleOrNull();
          if (byId != null &&
              _ownedByDeviceOrEmployee(
                byId,
                employeeId: employeeId,
                previousEmployeeId: previousEmployeeId,
                employeeUuid: employeeUuid,
              )) {
            matched = byId;
            break;
          }
        }
      } catch (_) {
        // العمود قد لا يكون موجوداً
      }
    }

    // الطريقة 2: بحث عبر reason (الطريقة القديمة)
    if (matched == null) {
      final existing =
          await (_db.select(_db.salaryWithdrawals)..where(
                (t) => t.reason.like('%exp_$expenseId%') & t.deletedAt.isNull(),
              ))
              .get();
      matched = existing
          .where(
            (w) =>
                matchesExpenseRef(w.reason, expenseId) &&
                _ownedByDeviceOrEmployee(
                  w,
                  employeeId: employeeId,
                  previousEmployeeId: previousEmployeeId,
                  employeeUuid: employeeUuid,
                ),
          )
          .firstOrNull;
    }

    // ✅ (migration 68 + مراجعة kilo PR#610) الطريقة 1.5: البحث عبر uuid
    // المصروف — الهوية الدائمة عبر الأجهزة (expense_uuid على المرآة).
    // هذه هي المطابقة العقدية: التمييز بهوية العملية نفسها لا بالموظف
    // أو اليوم أو المبلغ — سحبتان متساويتان (100+100) بنفس اليوم تحسمها
    // الهوية فوراً بلا غموض ولا تبنٍّ خاطئ. لا نطبّق حارس الملكية هنا:
    // تطابق uuid ليس تصادم أرقام محلية — إنه هوية الكيان ذاته حتى لو
    // أنشأه جهاز آخر (origin=server) — وحارس الموظف لا يُطبّق كي يُعثر
    // على المرآة حتى عند تغيير موظف المصروف (تُحدّث بياناتها لاحقاً).
    if (matched == null) {
      final expenseRowForUuid =
          await (_db.select(_db.expenses)
                ..where((e) => e.id.equals(expenseId))
                ..limit(1))
              .getSingleOrNull();
      final expenseUuidStr = expenseRowForUuid?.localUuid ?? '';
      if (expenseUuidStr.isNotEmpty) {
        final byUuid =
            await (_db.select(_db.salaryWithdrawals)..where(
                  (t) =>
                      t.expenseUuid.equals(expenseUuidStr) &
                      t.deletedAt.isNull(),
                ))
                .get();
        // التفرّد مضمون بالتوليد — لو انكسر (بيانات تالفة) لا نخمّن:
        // نترك البحث للطريقة 3 (التي لها حارس غموض خاص بها الآن).
        if (byUuid.length == 1) matched = byUuid.single;
      }
    }

    // الطريقة 3: تبنّي مرآة يتيمة عبر بيانات المطابقة (موظف + مبلغ قديم + يوم)
    // ✅ إصلاح تكرار التقارير عند تعديل المبلغ (2026-09-25):
    // المرآة القديمة رابطها أجنبي (expense_id/reason يحملان معرّف
    // autoincrement لجهاز المصدر) فلا يجدها البحث أعلاه على الجهاز
    // الثاني → يُنشأ مرآة جديدة وتبقى القديمة نشطة → المبلغ يظهر
    // مرتين في التقرير. هنا نتبنّى القديمة: نفس الموظف + نفس اليوم +
    // المبلغ القديم (قبل التعديل) + رابطها لا يشير لمصروف محلي قائم.
    matched ??= await _findOrphanMirrorForAdoption(
      expenseId: expenseId,
      employeeId: employeeId,
      expectedAmount: previousAmount ?? amount,
      date: date,
      hotelDayKey: hotelDayKey,
      expenseLocalUuid: expenseLocalUuid,
    );

    final now = Time.nowEpoch();
    // reason يحتوي فقط على علامة الربط بالمصروف
    final reasonText = 'exp_$expenseId';
    // ✅ وسم الجهاز على سجلات المرايا أيضاً (مصروف → سحبة مطابقة)
    final deviceId = AppwriteSyncManager.currentDeviceIdStatic ?? '';

    // جمع السجلات القديمة غير المطابقة لمنع التكرار عند التعديل
    final staleRecords = <SalaryWithdrawal>[];
    if (matched != null) {
      final matchedId = matched.id; // ✅ متغير محلي non-null
      // البحث عن سجلات أخرى بنفس expense_id أو exp_XX
      final allExisting =
          await (_db.select(_db.salaryWithdrawals)..where(
                (t) => t.deletedAt.isNull() & t.id.equals(matchedId).not(),
              ))
              .get();
      for (final w in allExisting) {
        // ✅ النسخ المكررة بالهوية (identityDuplicates) تُعالج في بداية
        // المعاملة — لا نعيد معالجتها هنا منعاً للازدواج.
        if (identityDuplicates.any((dup) => dup.id == w.id)) continue;
        // ✅ (المرحلة 0 — P0.3) حتى تنظيف "السجلات القديمة" لا يلمس
        // مرآة أجنبية متصادمة الرقماً مع expense/reason المحلي.
        if (matchesExpenseRef(w.reason, expenseId) &&
            _ownedByDeviceOrEmployee(
              w,
              employeeId: employeeId,
              previousEmployeeId: previousEmployeeId,
              employeeUuid: employeeUuid,
            )) {
          staleRecords.add(w);
        }
      }
    }

    await _db.transaction(() async {
      // ─── حذف النسخ المكررة لنفس الهوية (الطريقة 0) داخل المعاملة ───
      // نفس معاملة السجلات القديمة: حذف ناعم + مزامنة كتحديث للعملية نفسها.
      for (final duplicate in identityDuplicates) {
        await (_db.update(
          _db.salaryWithdrawals,
        )..where((t) => t.id.equals(duplicate.id))).write(
          SalaryWithdrawalsCompanion(
            deletedAt: d.Value(now),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            // ✅ (عقد الطابع الزمني) lastModifiedEpoch يُكتب مع lastModified
            // دائماً — ترك أحدهما يجعل LWW متناقضاً بين الأجهزة.
            lastModifiedEpoch: d.Value(now),
            version: d.Value(duplicate.version + 1),
          ),
        );
        if (!originIsServer) {
          await _outboxDao.merge(
            entity: 'salary_withdrawals',
            op: 'update',
            localUuid: duplicate.localUuid,
            serverId: duplicate.serverId,
            payload: {
              'employeeId': duplicate.employeeId,
              'employeeUuid': duplicate.employeeUuid,
              'expenseUuid': duplicate.expenseUuid,
              'deletedAt': now,
              'lastModified': now,
              'lastModifiedEpoch': now,
            },
            clientTs: now,
          );
        }
      }

      // ─── حذف السجلات القديمة داخل المعاملة لضمان اتساق المزامنة ───
      for (final stale in staleRecords) {
        await (_db.update(
          _db.salaryWithdrawals,
        )..where((t) => t.id.equals(stale.id))).write(
          SalaryWithdrawalsCompanion(
            deletedAt: d.Value(now),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            // ✅ (عقد الطابع الزمني) lastModifiedEpoch يُكتب مع lastModified
            // دائماً — ترك أحدهما يجعل LWW متناقضاً بين الأجهزة.
            lastModifiedEpoch: d.Value(now),
            version: d.Value(stale.version + 1),
          ),
        );

        if (!originIsServer) {
          // ✅ إصلاح حرج: استخدام op:'update' بدلاً من op:'delete'
          // الحذف الناعم (soft-delete) يجب أن يستخدم 'update' لكي يُحدث سجل Appwrite
          // بدلاً من حذفه نهائياً — هذا يضمن رؤية deletedAt على الأجهزة الأخرى
          // ✅ إصلاح: إضافة employeeId للحمولة لضمان مزامنة relatedId/employeeId بشكل صحيح
          await _outboxDao.merge(
            entity: 'salary_withdrawals',
            op: 'update',
            localUuid: stale.localUuid,
            serverId: stale.serverId,
            payload: {
              'employeeId': stale.employeeId,
              'employeeUuid': stale.employeeUuid,
              'expenseUuid': stale.expenseUuid,
              'deletedAt': now,
              'lastModified': now,
              'lastModifiedEpoch': now,
            },
            clientTs: now,
          );
        }
      }

      // ─── إنشاء أو تحديث السجل الرئيسي ───
      if (matched != null) {
        final matchedId = matched.id; // ✅ متغير محلي non-null
        final matchedLocalUuid = matched.localUuid;
        final matchedServerId = matched.serverId;
        final matchedVersion = matched.version;
        // تحديث السجل الموجود
        await (_db.update(
          _db.salaryWithdrawals,
        )..where((t) => t.id.equals(matchedId))).write(
          SalaryWithdrawalsCompanion(
            employeeId: d.Value(employeeId),
            // ✅ (R12) تحديث employeeUuid مع employeeId — بدونه يبقى قديم
            // الموظف السابق ويُرفع للسحابة (ربط خاطئ ينتشر لكل الأجهزة).
            employeeUuid: d.Value(employeeUuid),
            amount: d.Value(amount),
            withdrawDate: d.Value(date),
            reason: d.Value(reasonText),
            withdrawalType: d.Value(action),
            description: d.Value(note),
            hotelDayKey: d.Value(hotelDayKey ?? _computeHotelDayKey(date)),
            deviceId: deviceId.isEmpty
                ? const d.Value.absent()
                : d.Value(deviceId),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            // ✅ (عقد الطابع الزمني) lastModifiedEpoch يُكتب مع lastModified
            // دائماً — ترك أحدهما يجعل LWW متناقضاً بين الأجهزة
            // (اختبار «التعديل: last_modified_epoch يُحدَّث مع last_modified»).
            lastModifiedEpoch: d.Value(now),
            version: d.Value(matchedVersion + 1),
          ),
        );

        // ✅ تحديث expense_id في العمود الخام
        await _setExpenseIdRaw(matchedId, expenseId);
        // ✅ (هجرة 68) ختم الهوية على المرآة: expense_uuid = هوية هذا
        // المصروف — الرابط الدائم الذي ينجو من إعادة ترقيم المعرفات.
        if (expenseLocalUuid.isNotEmpty) {
          await (_db.update(
            _db.salaryWithdrawals,
          )..where((t) => t.id.equals(matchedId))).write(
            SalaryWithdrawalsCompanion(expenseUuid: d.Value(expenseLocalUuid)),
          );
        }
        // ✅ الختم العكسي على المصروف: withdrawal_uuid = هوية المرآة
        // نفسها (matchedLocalUuid) — وليس هوية المصروف. (الخطأ التاريخي
        // كان يختم المصروف بهويته هو فيكسر حلّ الهوية ويُسقط النظام
        // على المطابقات البيانية/الرقمية.) التعديل يحدّث العملية نفسها
        // ويحافظ على هويتها، ويُعمَّم الختم الجديد للسحابة عبر outbox.
        await _stampExpenseMirrorLink(
          expenseId,
          matchedLocalUuid,
          now,
          expenseLocalUuid: expenseRow?.localUuid,
          expenseServerId: expenseRow?.serverId,
          originIsServer: originIsServer,
        );

        if (!originIsServer) {
          await _outboxDao.merge(
            entity: 'salary_withdrawals',
            op: 'update',
            localUuid: matchedLocalUuid,
            serverId: matchedServerId,
            payload: {
              'employeeId': employeeId,
              'employeeUuid': employeeUuid,
              'amount': amount,
              'withdrawDate': date,
              'reason': reasonText,
              'withdrawalType': action,
              'description': note,
              'hotelDayKey': hotelDayKey ?? _computeHotelDayKey(date),
              'lastModified': now,
              'lastModifiedEpoch': now,
              'expenseId': expenseId,
              // ✅ (هجرة 68) هوية المصروف على المرآة — الرابط الدائم
              if (expenseLocalUuid.isNotEmpty) 'expenseUuid': expenseLocalUuid,
            },
            clientTs: now,
          );
        }
        // إشعارات فورية (fire-and-forget) عند التحديث
        unawaited(
          WhatsAppNotificationService.instance.notifyNewExpense(
            category: 'سحب راتب',
            amount: amount,
            description: note ?? reasonText,
          ),
        );
        unawaited(
          TelegramNotificationService.instance.notifyNewExpense(
            category: 'سحب راتب',
            amount: amount,
            description: note ?? reasonText,
          ),
        );
      } else {
        // إنشاء سجل جديد — إضافة جديدة = عملية مستقلة بهوية جديدة، حتى لو
        // تشابهت بياناتها (موظف/يوم/مبلغ) مع عملية أخرى قائمة.
        final uuid = IdGen.uuid();
        final newId = await _db
            .into(_db.salaryWithdrawals)
            .insert(
              SalaryWithdrawalsCompanion(
                localUuid: d.Value(uuid),
                serverId: const d.Value(null),
                employeeId: d.Value(employeeId),
                // ✅ (2026-09-19) employee_uuid عند الإنشاء
                employeeUuid: d.Value(employeeUuid),
                // ✅ (هجرة 68) هوية المصروف عند الإنشاء — الرابط الدائم
                expenseUuid: expenseLocalUuid.isNotEmpty
                    ? d.Value(expenseLocalUuid)
                    : const d.Value.absent(),
                amount: d.Value(amount),
                withdrawDate: d.Value(date),
                reason: d.Value(reasonText),
                withdrawalType: d.Value(action),
                description: d.Value(note),
                hotelDayKey: d.Value(hotelDayKey ?? _computeHotelDayKey(date)),
                deviceId: d.Value(deviceId),
                createdAt: d.Value(now),
                updatedAt: d.Value(now),
                deletedAt: const d.Value(null),
                lastModified: d.Value(now),
                createdAtEpoch: d.Value(now),
                lastModifiedEpoch: d.Value(now),
                version: const d.Value(1),
                origin: d.Value(originIsServer ? 'server' : 'local'),
                vectorClock: const d.Value('{}'),
              ),
            );

        // ✅ كتابة expense_id في العمود الخام
        await _setExpenseIdRaw(newId, expenseId);
        // ✅ (هجرة 68) الختم العكسي على المصروف: withdrawal_uuid = هوية
        // المرآة الجديدة نفسها (uuid) — وليس هوية المصروف — مع تعميمه
        // للسحابة عبر outbox.
        await _stampExpenseMirrorLink(
          expenseId,
          uuid,
          now,
          expenseLocalUuid: expenseRow?.localUuid,
          expenseServerId: expenseRow?.serverId,
          originIsServer: originIsServer,
        );
        unawaited(
          WhatsAppNotificationService.instance.notifyNewExpense(
            category: 'سحب راتب',
            amount: amount,
            description: note,
          ),
        );
        unawaited(
          TelegramNotificationService.instance.notifyNewExpense(
            category: 'سحب راتب',
            amount: amount,
            description: note,
          ),
        );

        if (!originIsServer) {
          await _outboxDao.merge(
            entity: 'salary_withdrawals',
            op: 'create',
            localUuid: uuid,
            payload: {
              'employeeId': employeeId,
              'employeeUuid': employeeUuid,
              'amount': amount,
              'withdrawDate': date,
              'reason': reasonText,
              'withdrawalType': action,
              'description': note,
              'hotelDayKey': hotelDayKey ?? _computeHotelDayKey(date),
              'expenseId': expenseId,
              // ✅ (هجرة 68) هوية المصروف على المرآة — الرابط الدائم
              if (expenseLocalUuid.isNotEmpty) 'expenseUuid': expenseLocalUuid,
            },
            clientTs: now,
          );
        }
      }
    });
  }

  /// ✅ إصلاح: حذف ناعم (soft delete) بدلاً من الحذف الفعلي
  /// لتوافق مع آلية المزامنة التي تعتمد على deletedAt
  /// ✅ إصلاح خبير: البحث أولاً عبر عمود expense_id ثم عبر reason
  Future<void> deleteByExpenseId(
    int expenseId, {
    bool originIsServer = false,
    int? employeeId,
    String? employeeUuid,
  }) async {
    final List<SalaryWithdrawal> toDelete = [];
    bool containsId(int id) => toDelete.any((x) => x.id == id);

    // الطريقة 0 (هوية العملية): الرابط الدائم سحبة↔مصروف (هجرة 68).
    // الهوية حاسمة ولا تصطدم — لا تحتاج حارس الجهاز/الموظف: مرآة مرتبطة
    // بهوية هذا المصروف تخصّه حصراً، وحذف المصروف يحذف مرآته أينما كانت
    // حقول الموظف فيها (إعادة تعيين/استعادة لا تغيّر انتماء العملية).
    final expenseRow =
        await (_db.select(_db.expenses)
              ..where((e) => e.id.equals(expenseId))
              ..limit(1))
            .getSingleOrNull();
    final expenseLocalUuid = (expenseRow?.localUuid ?? '').trim();
    if (expenseLocalUuid.isNotEmpty) {
      // 0-أ: سحبات تعلن ارتباطها بهذا المصروف بهويته (سحبة → مصروف)
      final byUuid =
          await (_db.select(_db.salaryWithdrawals)..where(
                (t) =>
                    t.expenseUuid.equals(expenseLocalUuid) &
                    t.deletedAt.isNull(),
              ))
              .get();
      for (final w in byUuid) {
        if (!containsId(w.id)) toDelete.add(w);
      }
      // 0-ب: المرآة المختومة على المصروف (مصروف → سحبة). يُتجاهل الختم
      // الذاتي الفاسد (خطأ تاريخي كان يختم المصروف بهويته هو).
      final stampedUuid = (expenseRow?.withdrawalUuid ?? '').trim();
      if (stampedUuid.isNotEmpty && stampedUuid != expenseLocalUuid) {
        final stamped =
            await (_db.select(_db.salaryWithdrawals)
                  ..where(
                    (t) =>
                        t.localUuid.equals(stampedUuid) & t.deletedAt.isNull(),
                  )
                  ..limit(1))
                .getSingleOrNull();
        // ✅ حارس الاختطاف: مرآة تعلن انتماءها لمصروف آخر قائم لا تُحذف
        // بسبب ختم فاسد على هذا المصروف.
        final declared = (stamped?.expenseUuid ?? '').trim();
        final belongsToOther =
            stamped != null &&
            declared.isNotEmpty &&
            declared != expenseLocalUuid &&
            await _activeExpenseExistsByUuid(declared);
        if (stamped != null && !belongsToOther && !containsId(stamped.id)) {
          toDelete.add(stamped);
        }
      }
    }

    // الطريقة 1: بحث عبر عمود expense_id (روابط رقمية تراثية)
    List<SalaryWithdrawal> legacyMatches = [];
    try {
      final rows = await _db
          .customSelect(
            'SELECT id FROM salary_withdrawals WHERE expense_id = ? AND deleted_at IS NULL',
            variables: [d.Variable.withInt(expenseId)],
          )
          .get();
      if (rows.isNotEmpty) {
        final ids = rows.map((r) => r.read<int>('id')).toList();
        legacyMatches = await (_db.select(
          _db.salaryWithdrawals,
        )..where((t) => t.id.isIn(ids))).get();
      }
    } catch (_) {
      // العمود قد لا يكون موجوداً
    }

    // ✅ (مراجعة kilo 2026-10-04) الحارس يُطبَّق على نتائج الطريقة 1 **قبل**
    // قرار استدعاء الطريقة 2: إن عثرت الطريقة 1 على مرايا أجنبية فقط
    // (تصادم expense_id رقمي) فلا ينبغي أن يُلغي ذلك بحث reason — صف
    // قديم مرتبط بالـ reason وحده كان يبقى حياً خطأً.
    // ✅ الحارس يخص الروابط الرقمية/البيانية فقط — نتائج الطريقة 0
    // محسومة بالهوية ولا تخضع له.
    bool guard(SalaryWithdrawal w) => _ownedByDeviceOrEmployee(
      w,
      employeeId: employeeId,
      employeeUuid: employeeUuid,
    );
    legacyMatches = legacyMatches.where(guard).toList();

    // الطريقة 2: بحث عبر reason (الطريقة القديمة) إذا لم نجد عبر expense_id
    if (legacyMatches.isEmpty) {
      final candidates =
          await (_db.select(_db.salaryWithdrawals)..where(
                (t) => t.reason.like('%exp_$expenseId%') & t.deletedAt.isNull(),
              ))
              .get();
      legacyMatches = candidates
          .where((w) => matchesExpenseRef(w.reason, expenseId))
          .toList();
    }

    // ✅ (المرحلة 0 — P0.3 / R3) تطبيق الحارس على المرشحات من المسارين:
    // لا يُحذف سجل لا يخص هذا الجهاز/هذا الموظف حتى لو تصادم الرقم.
    // (إعادة التطبيق على نتائج الطريقة 2 — عملية idempotent).
    legacyMatches = legacyMatches.where(guard).toList();

    // دمج نتائج الهوية مع النتائج التراثية (بلا تكرار)
    for (final w in legacyMatches) {
      if (!containsId(w.id)) toDelete.add(w);
    }

    final now = Time.nowEpoch();

    // ✅ حذف ناعم في معاملة واحدة لضمان الاتساق
    await _db.transaction(() async {
      for (final item in toDelete) {
        await (_db.update(
          _db.salaryWithdrawals,
        )..where((t) => t.id.equals(item.id))).write(
          SalaryWithdrawalsCompanion(
            deletedAt: d.Value(now),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
            // ✅ (عقد الطابع الزمني) lastModifiedEpoch يُكتب مع lastModified
            // دائماً — ترك أحدهما يجعل LWW متناقضاً بين الأجهزة.
            lastModifiedEpoch: d.Value(now),
            version: d.Value(item.version + 1),
          ),
        );

        // ✅ إصلاح حرج: استخدام op:'update' بدلاً من op:'delete'
        // الحذف الناعم (soft-delete) يجب أن يستخدم 'update' لكي يُحدث سجل Appwrite
        // بدلاً من حذفه نهائياً — هذا يضمن رؤية deletedAt على الأجهزة الأخرى
        // ✅ إصلاح: إضافة employeeId للحمولة لضمان مزامنة relatedId/employeeId بشكل صحيح
        // ✅ (عقد الهوية — «107 سجل محجوب: أب غير محلول») الحمولة تحمل
        // أيضاً employeeUuid وexpenseUuid — المرجعين المستقرين عبر
        // الأجهزة؛ employeeId الرقمي وحده لا يحل خادمياً فيتجمد الحذف
        // على الأجهزة الأخرى (أب غير محلول). القيمة من الصف نفسه، وعند
        // غيابها (صف تراثي قبل migration 68) تُشتق من جدول الموظفين.
        if (!originIsServer) {
          var employeeUuid = (item.employeeUuid ?? '').trim();
          if (employeeUuid.isEmpty) {
            employeeUuid = (await _employeeUuidRef(item.employeeId) ?? '')
                .trim();
          }
          final expenseUuid = (item.expenseUuid ?? '').trim();
          await _outboxDao.merge(
            entity: 'salary_withdrawals',
            op: 'update',
            localUuid: item.localUuid,
            serverId: item.serverId,
            payload: {
              'employeeId': item.employeeId,
              if (employeeUuid.isNotEmpty) 'employeeUuid': employeeUuid,
              if (expenseUuid.isNotEmpty) 'expenseUuid': expenseUuid,
              'deletedAt': now,
              'lastModified': now,
              'lastModifiedEpoch': now,
            },
            clientTs: now,
          );
        }
      }
    });
  }

  /// جلب كل سحوبات الرواتب (غير المحذوفة فقط)
  Future<List<SalaryWithdrawal>> listAll() async {
    // Returns ALL records including soft-deleted ones (for audit/recovery)
    return _db.select(_db.salaryWithdrawals).get();
  }

  /// جلب سحوبات موظف معين
  Future<List<SalaryWithdrawal>> listByEmployeeId(int employeeId) async {
    return (_db.select(
          _db.salaryWithdrawals,
        )..where((t) => t.employeeId.equals(employeeId) & t.deletedAt.isNull()))
        .get();
  }

  /// جلب السحوبات النشطة (غير المحذوفة) مع حد اختياري للقوائم منخفضة الذاكرة.
  Future<List<SalaryWithdrawal>> listActive({
    int? limit,
    int offset = 0,
  }) async {
    final query = _db.select(_db.salaryWithdrawals)
      ..where((t) => t.deletedAt.isNull())
      ..orderBy([
        (t) => d.OrderingTerm(
          expression: t.withdrawDate,
          mode: d.OrderingMode.desc,
        ),
        (t) => d.OrderingTerm(expression: t.id, mode: d.OrderingMode.desc),
      ]);
    if (limit != null) {
      query.limit(limit, offset: offset);
    }
    return query.get();
  }

  /// حساب مفتاح اليوم الفندقي من تاريخ السحب
  /// إذا كان التاريخ يحتوي على وقت (yyyy-MM-dd HH:mm)، يستخدمه مباشرة
  /// إذا كان تاريخاً تقويمياً فقط (yyyy-MM-dd)، يمرّر 14:01 لضمان اليوم الصحيح
  static String _computeHotelDayKey(String date) {
    try {
      final trimmed = date.trim();
      final hasTime = trimmed.length > 10;
      if (hasTime) {
        return HotelTimeEngine.getHotelDayKeyFromIso(trimmed);
      }
      // تاريخ تقويمي بدون وقت — نمرّر 14:01:00 لضمان اليوم الفندقي الصحيح
      final parts = trimmed.split('-');
      if (parts.length != 3) {
        return HotelTimeEngine.getHotelDayKey();
      }
      final year = int.tryParse(parts[0]) ?? 1;
      final month = int.tryParse(parts[1]) ?? 1;
      final day = int.tryParse(parts[2]) ?? 1;
      return HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime(year, month, day, 14, 1),
      );
    } catch (_) {
      return HotelTimeEngine.getHotelDayKey();
    }
  }

  /// ✅ (2026-11-04) إنشاء سجل سحب مباشر بلا مصروف مقابل — §6.2 من وثيقة
  /// الربط والمزامنة الموحدة:
  ///
  /// - `expenseUuid = NULL`: السحب المباشر لا يولّد مصروفاً ولا مرآة.
  /// - `employeeUuid` مطلوب ويُحل من employeeId محلياً (LocalLinkResolver
  ///   عقد الهوية: لا ربط بأرقام بعيدة).
  /// - المستخدم الحالي: **تسديد السلفة نقدياً** — مرآة سالبة بنوع
  ///   «تسديد سلفة» تخفّض رصيد السلف دون مصروف (لا نقد خارج الصندوق).
  /// - reason يبقى للعرض/التوافق فقط وليس مفتاح ربط.
  ///
  /// العملية كلها في transaction واحدة مع عنصر outbox، والهوية هي
  /// localUuid المولّد مرة واحدة (idempotent retries بالـ UUID).
  Future<int> createDirect({
    required int employeeId,
    required double amount,
    required String date,
    required String reason,
    String? withdrawalType,
    String? description,
    String? hotelDayKey,
    String? recorderName,
    bool originIsServer = false,
  }) async {
    final now = Time.nowEpoch();
    final uuid = IdGen.uuid();
    final deviceId = AppwriteSyncManager.currentDeviceIdStatic ?? '';
    final employeeUuid = _requireEmployeeUuid(
      await _employeeUuidFor(employeeId),
      employeeId,
    );

    final id = await _db.transaction(() async {
      final companion = SalaryWithdrawalsCompanion(
        localUuid: d.Value(uuid),
        serverId: const d.Value(null),
        employeeId: d.Value(employeeId),
        employeeUuid: d.Value(employeeUuid),
        // السحب المباشر: بلا مصروف مرآة (§6.2) — expenseUuid تبقى NULL
        amount: d.Value(amount),
        withdrawDate: d.Value(date),
        reason: d.Value(reason),
        hotelDayKey: d.Value(hotelDayKey ?? _computeHotelDayKey(date)),
        withdrawalType: d.Value(withdrawalType),
        description: d.Value(description),
        recorderName: recorderName != null && recorderName.isNotEmpty
            ? d.Value(recorderName)
            : const d.Value.absent(),
        deviceId: d.Value(deviceId),
        createdAt: d.Value(now),
        updatedAt: d.Value(now),
        deletedAt: const d.Value(null),
        lastModified: d.Value(now),
        createdAtEpoch: d.Value(now),
        lastModifiedEpoch: d.Value(now),
        version: const d.Value(1),
        origin: d.Value(originIsServer ? 'server' : 'local'),
        vectorClock: const d.Value('{}'),
      );
      final id = await _db.into(_db.salaryWithdrawals).insert(companion);

      if (!originIsServer) {
        await _outboxDao.merge(
          entity: 'salary_withdrawals',
          op: 'create',
          localUuid: uuid,
          payload: {
            'employeeId': employeeId,
            'employeeUuid': employeeUuid,
            'amount': amount,
            'withdrawDate': date,
            'reason': reason,
            'hotelDayKey': hotelDayKey ?? _computeHotelDayKey(date),
            'withdrawalType': withdrawalType,
            'description': description,
            'deviceId': deviceId,
            if (recorderName != null && recorderName.isNotEmpty)
              'recorderName': recorderName,
          },
          clientTs: now,
        );
      }

      return id;
    });

    // الإشعارات بعد نجاح commit فقط — وبالنوع الفعلي للعملية
    if (!originIsServer) {
      final category = (withdrawalType ?? '').trim().isNotEmpty
          ? withdrawalType!.trim()
          : 'سحب راتب';
      unawaited(
        WhatsAppNotificationService.instance.notifyNewExpense(
          category: category,
          amount: amount,
          description: description ?? reason,
        ),
      );
      unawaited(
        TelegramNotificationService.instance.notifyNewExpense(
          category: category,
          amount: amount,
          description: description ?? reason,
        ),
      );
    }

    return id;
  }

  /// ✅ (migration 68) ختم الرابط العكسي على المصروف: withdrawal_uuid =
  /// local_uuid للسحبة المرآة. يُحدّث الصف المحلي + يدمج عنصر outbox
  /// (op:update) ليت propagate للسحابة — دفع المصروفات يعيد بناء الحزمة
  /// من الصف الكامل (expenseToRemote) الذي يضمّن withdrawalUuid.
  Future<void> _stampExpenseMirrorLink(
    int expenseId,
    String withdrawalUuid,
    int now, {
    String? expenseLocalUuid,
    int? expenseServerId,
    bool originIsServer = false,
  }) async {
    try {
      await _db.customStatement(
        'UPDATE expenses SET withdrawal_uuid = ? '
        'WHERE id = ? AND (withdrawal_uuid IS NULL OR withdrawal_uuid != ?)',
        [withdrawalUuid, expenseId, withdrawalUuid],
      );
      // ✅ بيانات واردة من الخادم: الختم المحلي مطلوب (تصحيح الروابط)
      // لكن بلا إعادة دفع للسحابة (منع حلقات الرفع).
      if (!originIsServer &&
          expenseLocalUuid != null &&
          expenseLocalUuid.isNotEmpty) {
        // ✅ (عقد OutboxDao.merge — الاستبدال مقصود) الحمولة الجزئية
        // {'lastModified': now} كانت تستبدل حمولة الإنشاء الكاملة
        // فترفع المصروف بلا employeeUuid/withdrawalUuid نحو D1
        // (اختبار عقد الأقساط: السلفة والأقساط تنشئ مصروفات وسحوبات
        // outbox بعلاقات UUID كاملة). لقطة الصف الكاملة بعد الختم —
        // نفس عقد _queueExpenseReverseLink أعلاه.
        final fresh =
            await (_db.select(_db.expenses)
                  ..where((e) => e.localUuid.equals(expenseLocalUuid))
                  ..limit(1))
                .getSingleOrNull();
        final payload = fresh == null
            ? <String, dynamic>{'lastModified': now}
            : _outboxDao.adapters.expenses.toJsonForSource(
                fresh,
                src: Source.appwrite,
              );
        await _outboxDao.merge(
          entity: 'expenses',
          op: 'update',
          localUuid: expenseLocalUuid,
          serverId: expenseServerId,
          payload: payload,
          clientTs: now,
        );
      }
    } catch (e) {
      // العمود قد لا يكون موجوداً في إصدارات قديمة جداً — لا نعطل الإنشاء.
      // ✅ (مراجعة kilo PR#610) تسجيل الخطأ بدل ابتلاعه صامتاً — أخطاء SQL
      // الحقيقية (تلف/أعطال قيود) تحتاج تشخيصاً ولا يجوز أن تمر خفية.
      AppLogger.warning(
        '⚠️ فشل ختم رابط المرآة على المصروف #$expenseId '
        '(withdrawalUuid=$withdrawalUuid): $e',
        tag: 'SALARY_MIRROR',
      );
    }
  }

  /// البحث عن مرآة يتيمة قابلة للتبنّي (الطريقة 3 في [saveFromExpense]).
  ///
  /// ⚠️ مسار تراثي للسجلات القديمة التي لا تحمل رابط هوية (هجرة 68) فقط:
  /// البيانات الجديدة تُحسم دائماً بالطريقة 0 (سحبة.expenseUuid ==
  /// مصروف.localUuid). عند التبنّي هنا يُختم الرابط الدائم فوراً في مسار
  /// التحديث (expense_uuid + withdrawal_uuid) فتُحسم التعديلات اللاحقة
  /// بالهوية مباشرة. التبنّي يحافظ على عدد العمليات والمجموع: مرآة واحدة
  /// تُحدَّث بدل إنشاء نسخة إضافية.
  ///
  /// شروط التبنّي (كلها معاً):
  /// - سحبة نشطة (غير محذوفة) لنفس الموظف.
  /// - المبلغ يطابق المبلغ الموقّع القديم للمرآة (تسامح فروق التقريب).
  /// - نفس اليوم الفندقي (أو التاريخ التقويمي عند غياب المفتاح).
  /// - ليست سحبة مباشرة (reason لا يبدأ بـ direct_withdrawal_).
  /// - لا تحمل رابط هوية لمصروف آخر (سحبة مرتبطة بهوية مصروف آخر
  ///   تخصّه هو ولا تُختطف).
  /// - رابطها لا يشير لمصروف محلي قائم غير المصروف الحالي
  ///   (expense_id وreason/exp_N كلاهما) — وإلا فهي مرآة مصروف آخر.
  ///
  /// ✅ (مراجعة kilo PR#610 — حارس الغموض) يجتمع أكثر من مرشح بنفس
  /// (موظف + مبلغ قديم + يوم) حين تساوي مبالغ سحبتين في اليوم نفسه
  /// (100+100) — اختيار الأول اعتباطياً قد يتبنى مرآة سحبة **أخرى**
  /// فيتقاطع الهويّتان. العقد: التمييز بهوية العملية لا بسماتها —
  /// لذا لا نتبنى إلا إذا كان المرشح المطابق **وحيداً**؛ والحسم في
  /// حالة التساوي ولفية الطريقة 1.5 (مطابقة expense_uuid الهوية).
  Future<SalaryWithdrawal?> _findOrphanMirrorForAdoption({
    required int expenseId,
    required int employeeId,
    required double expectedAmount,
    required String date,
    String? hotelDayKey,
    String? expenseLocalUuid,
  }) async {
    final candidates =
        await (_db.select(_db.salaryWithdrawals)..where(
              (t) => t.deletedAt.isNull() & t.employeeId.equals(employeeId),
            ))
            .get();
    if (candidates.isEmpty) return null;

    final effectiveHotelDayKey = hotelDayKey ?? _computeHotelDayKey(date);
    final currentUuid = (expenseLocalUuid ?? '').trim();

    final adoptable = <SalaryWithdrawal>[];
    for (final w in candidates) {
      // ✅ رابط هوية (سحبة → مصروف) يشير لمصروف آخر قائم → مرآة ذلك
      // المصروف قطعاً ولا تُختطف مهما تشابهت البيانات.
      final wEu = (w.expenseUuid ?? '').trim();
      if (wEu.isNotEmpty && wEu != currentUuid) {
        if (await _activeExpenseExistsByUuid(wEu)) continue;
      }

      // المبلغ الموقّع القديم — بتسامح فروق التقريب العائمة.
      if ((w.amount - expectedAmount).abs() >= 0.005) continue;

      // لا نتبنى السحوبات المباشرة الحقيقية أبداً — نقد بلا مصروف مقابل.
      final r = (w.reason ?? '').trim();
      if (r.startsWith('direct_withdrawal_')) continue;

      // نتبنى فقط ما يحمل علامة مرآة (expense_id أو exp_N) — السحوبات
      // اليدوية القديمة بلا علامة مصدرها غامض ولا تُختطف.
      final wExpId = w.expenseId;
      final hasMirrorMarker =
          (wExpId != null && wExpId > 0) || RegExp(r'exp_\d+').hasMatch(r);
      if (!hasMirrorMarker) continue;

      // رابط expense_id يشير لمصروف محلي قائم آخر → مرآة ذلك المصروف.
      if (wExpId != null && wExpId > 0 && wExpId != expenseId) {
        if (await _activeExpenseExists(wExpId)) continue;
      }

      // reason=exp_M يشير لمصروف محلي قائم آخر → مرآة ذلك المصروف.
      final m = RegExp(r'exp_(\d+)').firstMatch(r);
      if (m != null) {
        final n = int.tryParse(m.group(1)!);
        if (n != null && n != expenseId && await _activeExpenseExists(n)) {
          continue;
        }
      }

      // نفس اليوم: hotelDayKey عند توفرهما، وإلا التاريخ التقويمي.
      final wDay = (w.hotelDayKey ?? '').trim();
      final dayMatch = wDay.isNotEmpty
          ? wDay == effectiveHotelDayKey
          : w.withdrawDate.trim() == date.trim();
      if (!dayMatch) continue;

      adoptable.add(w);
    }
    // حارس الغموض: مرشح وحيد فقط — إذا زود مرشحان فلا تخمين إطلاقاً.
    return adoptable.length == 1 ? adoptable.single : null;
  }

  /// هل يوجد مصروف نشط (غير محذوف) بهذا المعرف المحلي؟
  Future<bool> _activeExpenseExists(int id) async {
    final row =
        await (_db.select(_db.expenses)
              ..where((t) => t.id.equals(id) & t.deletedAt.isNull())
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  /// هل يوجد مصروف نشط (غير محذوف) بهذه الهوية (local_uuid)؟
  Future<bool> _activeExpenseExistsByUuid(String localUuid) async {
    final row =
        await (_db.select(_db.expenses)
              ..where(
                (t) => t.localUuid.equals(localUuid) & t.deletedAt.isNull(),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  /// ✅ (المرحلة 0 — P0.3 / R3) حارس مطابقة المرآة بـ expense_id/reason.
  ///
  /// لا يُطابَق سجل برابط محلي إلا إذا اجتاز شرطين:
  /// 1) **ملكية الجهاز**: `origin != 'server'` (أُنشئ هنا) أو `deviceId`
  ///    يساوي الجهاز الحالي (أُنشئ أو تُبنّي على هذا الجهاز). المرآة
  ///    القادمة من جهاز آخر تحمل `expense_id`/`exp_N` ذلك الجهاز، وتصادم
  ///    autoincrement بين جهازين شائع → حذف/تعديل مسحوب موظف آخر.
  /// 2) **نطاق الموظف** (إن وُفّر): الموظف الحالي للمصروف أو السابق
  ///    (إعادة التعيين عبر [previousEmployeeId])، بـ uuid أو id.
  ///
  /// بدون نطاق موظف يكتفي بالحارس 1 (المالك المحلي وحده كفيل: الرابط
  /// المحلي لا يُنتَج إلا من هذا الجهاز).
  bool _ownedByDeviceOrEmployee(
    SalaryWithdrawal w, {
    required int? employeeId,
    String? employeeUuid,
    int? previousEmployeeId,
  }) {
    final currentDeviceId = AppwriteSyncManager.currentDeviceIdStatic ?? '';

    // 1) ملكية الجهاز: منشأ محلي ('local') أو مرور فعلي بهذا الجهاز.
    //    'server'/'mobile' = بيانات مسحوبة تحمل رابط جهاز آخر → تُرفض ما لم
    //    يُتبنَّها هذا الجهاز فعلياً (device_id يُعاد كتابته عند التبنّي).
    final createdByThisDevice =
        (w.origin != 'server' && w.origin != 'mobile') ||
        (currentDeviceId.isNotEmpty && w.deviceId == currentDeviceId);
    if (!createdByThisDevice) return false;

    // 2) نطاق الموظف (يُطبَّق دائماً عند توفيره — حتى للسجلات المحلية):
    //    يحمي من روابط قديمة خاطئة (رقم موظف سابق/مستعادة) ومن مستقبل
    //    إعادة الترقيم بعد الاستعادة (المرحلة 5).
    final hasScope =
        employeeId != null ||
        previousEmployeeId != null ||
        (employeeUuid != null && employeeUuid.isNotEmpty);
    if (!hasScope) return true;
    if (employeeId != null && w.employeeId == employeeId) return true;
    if (previousEmployeeId != null && w.employeeId == previousEmployeeId) {
      return true;
    }
    if (employeeUuid != null &&
        employeeUuid.isNotEmpty &&
        w.employeeUuid == employeeUuid) {
      return true;
    }
    return false;
  }

  String _requireEmployeeUuid(d.Value<String> employeeUuid, int employeeId) {
    if (!employeeUuid.present || employeeUuid.value.trim().isEmpty) {
      throw StateError(
        'تعذر حفظ السحب: لا يوجد local_uuid صالح للموظف #$employeeId.',
      );
    }
    return employeeUuid.value.trim();
  }

  /// ✅ (2026-09-19) جلب UUID الموظف من قاعدة البيانات المحلية.
  ///
  /// الربط الرقمي (employeeId) صالح داخل الجهاز فقط؛ UUID هو المفتاح
  /// الدائم عبر الأجهزة (فجوة employee_uuid).
  Future<d.Value<String>> _employeeUuidFor(int employeeId) async {
    final employee =
        await (_db.select(_db.employees)
              ..where((e) => e.id.equals(employeeId))
              ..limit(1))
            .getSingleOrNull();
    if (employee == null || employee.localUuid.isEmpty) {
      return const d.Value.absent();
    }
    return d.Value(employee.localUuid);
  }
}
