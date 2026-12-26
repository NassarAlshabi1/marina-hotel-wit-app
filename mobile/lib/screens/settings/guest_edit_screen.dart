import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/appwrite_providers.dart';
import '../../providers/auth_provider.dart';
import '../../providers/repository_providers.dart';
import '../../services/booking_derived_fields_service.dart';
import '../../services/booking_price_adjustment_service.dart';
import '../../services/guest_settlement_engine.dart';
import '../../services/transfer_decision_reminder_store.dart';
import '../../services/local_db.dart' hide GuestInfo;
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/status_utils.dart';
import 'guest_info.dart';
import 'price_adjustment_settlement_section.dart';

class GuestEditScreen extends ConsumerStatefulWidget {
  const GuestEditScreen({required this.guest, super.key});

  final GuestInfo guest;

  @override
  ConsumerState<GuestEditScreen> createState() => _GuestEditScreenState();
}

class _GuestEditScreenState extends ConsumerState<GuestEditScreen> {
  late final TextEditingController _nameController;
  late final TextEditingController _phoneController;
  late final TextEditingController _emailController;
  late final TextEditingController _nationalityController;
  late final TextEditingController _idNumberController;
  late final TextEditingController _idIssueDateController;
  late final TextEditingController _idIssuePlaceController;
  late final TextEditingController _addressController;

  final Map<int, TextEditingController> _discountControllers = {};
  final Map<int, TextEditingController> _discountStartDateControllers = {};
  final Map<int, String> _discountTypeSelections = {};
  final Map<int, TextEditingController> _checkinDateControllers = {};

  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  bool _saving = false;
  bool _hasUnsavedChanges = false;
  String _idType = 'بطاقة شخصية';

  final Map<int, String> _roomSelections = {};
  final Map<int, String> _originalRooms = {};

  static const _idTypes = [
    'بطاقة شخصية',
    'جواز سفر',
    'رخصة قيادة',
    'بطاقة عسكرية',
    'استبيان',
    'شهادة ميلاد',
  ];

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.guest.name);
    _phoneController = TextEditingController(text: widget.guest.phone);
    _emailController = TextEditingController(text: widget.guest.email);
    _nationalityController = TextEditingController(
      text: widget.guest.nationality.isNotEmpty
          ? widget.guest.nationality
          : 'يمني',
    );
    _idType = widget.guest.idType;
    _idNumberController = TextEditingController(text: widget.guest.idNumber);
    _idIssueDateController = TextEditingController(
      text: widget.guest.idIssueDate ?? '',
    );
    _idIssuePlaceController = TextEditingController(
      text: widget.guest.idIssuePlace ?? '',
    );
    _addressController = TextEditingController(
      text: widget.guest.address ?? '',
    );

    _nameController.addListener(_markUnsaved);
    _phoneController.addListener(_markUnsaved);
    _emailController.addListener(_markUnsaved);
    _nationalityController.addListener(_markUnsaved);
    _idNumberController.addListener(_markUnsaved);
    _idIssueDateController.addListener(_markUnsaved);
    _idIssuePlaceController.addListener(_markUnsaved);
    _addressController.addListener(_markUnsaved);

    // الخصم الإرثي يُعرض بحسب الصلاحية في قسمه الصريح فقط؛
    // الجديد كله من قسم التسوية المؤرخة.
    final canDiscount =
        ref.read(authProvider).currentUser?.canDiscountPayments ?? false;
    for (final booking in widget.guest.bookings) {
      _roomSelections[booking.id] = booking.roomNumber;
      _originalRooms[booking.id] = booking.roomNumber;
      _discountControllers[booking.id] = TextEditingController(
        // قيمة الخصم الإرثي لا تُعرض عمّن لا يملك صلاحية الخصم،
        // والخصم القائم يبقى كما هو حرفياً عند الحفظ.
        text: canDiscount && booking.discount > 0
            ? booking.discount.toStringAsFixed(0)
            : '',
      );
      _discountTypeSelections[booking.id] = booking.discountType;
      _discountStartDateControllers[booking.id] = TextEditingController(
        text: booking.discountStartDate ?? '',
      );
      _checkinDateControllers[booking.id] = TextEditingController(
        text: booking.checkinDate.split('T').first,
      );
      _discountControllers[booking.id]?.addListener(_markUnsaved);
      _discountStartDateControllers[booking.id]?.addListener(_markUnsaved);
      _checkinDateControllers[booking.id]?.addListener(_markUnsaved);
    }
  }

  @override
  void dispose() {
    _nameController.removeListener(_markUnsaved);
    _phoneController.removeListener(_markUnsaved);
    _emailController.removeListener(_markUnsaved);
    _nationalityController.removeListener(_markUnsaved);
    _idNumberController.removeListener(_markUnsaved);
    _idIssueDateController.removeListener(_markUnsaved);
    _idIssuePlaceController.removeListener(_markUnsaved);
    _addressController.removeListener(_markUnsaved);
    _nameController.dispose();
    _phoneController.dispose();
    _emailController.dispose();
    _nationalityController.dispose();
    _idNumberController.dispose();
    _idIssueDateController.dispose();
    _idIssuePlaceController.dispose();
    _addressController.dispose();
    for (final controller in _discountControllers.values) {
      controller.removeListener(_markUnsaved);
      controller.dispose();
    }
    for (final controller in _discountStartDateControllers.values) {
      controller.removeListener(_markUnsaved);
      controller.dispose();
    }
    for (final controller in _checkinDateControllers.values) {
      controller.removeListener(_markUnsaved);
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _saveChanges() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    final hasRoomChanges = _roomSelections.entries.any(
      (entry) => entry.value != _originalRooms[entry.key],
    );

    var transferDecisions = const <int, TransferDecision?>{};
    if (hasRoomChanges) {
      final decisions = await _showRoomChangeConfirmation();
      if (decisions == null) {
        return;
      }
      transferDecisions = decisions;
    }

    setState(() {
      _saving = true;
    });

    final bookingsRepo = ref.read(bookingsRepoProvider);
    final db = ref.read(databaseProvider);

    final name = _nameController.text.trim();
    final phone = _phoneController.text.trim();
    final email = _emailController.text.trim();
    final nationality = _nationalityController.text.trim();
    final idNumber = _idNumberController.text.trim();
    final idIssueDate = _idIssueDateController.text.trim();
    final idIssuePlace = _idIssuePlaceController.text.trim();
    final address = _addressController.text.trim();

    try {
      for (final booking in widget.guest.bookings) {
        final oldRoomNumber = _originalRooms[booking.id]!;
        final newRoomNumber = _roomSelections[booking.id]!;
        final roomChanged = oldRoomNumber != newRoomNumber;
        // الخصم الإرثي لا يُحرَّر إلا في قسمه الصريح متى وُجد
        // وبصلاحية الخصم؛ بلا خصم قائم لا يُكتب خصم جديد من
        // حفظ الضيف — الجديد من قسم التسوية المؤرخة فقط.
        // الإرثي للعرض والحساب فقط: الحفظ يبقي قيمه الأصلية
        // حرفياً ولا يرسل تغييراً إرثياً — الجديد مؤرخ فقط،
        // والمكتمل مجمّد حتى من هذا المسار.
        final discount = booking.discount;
        final discountType = booking.discountType;
        final discountStartDate = booking.discountStartDate;
        final checkinDateText =
            _checkinDateControllers[booking.id]?.text.trim() ?? '';
        final checkinDateChanged =
            checkinDateText.isNotEmpty &&
            checkinDateText != booking.checkinDate.split('T').first;

        // حارس لا ليالٍ مجانية على الخصم القديم بنوعيه قبل الحفظ —
        // بسعر الغرفة الجديدة لليلة النقل والمخزّن للماضي.
        await BookingPriceAdjustmentService(
          db,
        ).assertLegacyDiscountNoFreeNights(
          booking: booking.copyWith(roomNumber: newRoomNumber),
          discount: discount.truncate(),
          discountType: discountType,
          discountStartDate: discountStartDate,
        );

        await bookingsRepo.update(
          booking.id,
          guestName: name,
          guestPhone: phone,
          guestEmail: email.isNotEmpty ? email : null,
          guestNationality: nationality.isNotEmpty ? nationality : null,
          guestIdType: _idType,
          guestIdNumber: idNumber,
          guestIdIssueDate: idIssueDate.isNotEmpty ? idIssueDate : null,
          guestIdIssuePlace: idIssuePlace.isNotEmpty ? idIssuePlace : null,
          guestAddress: address.isNotEmpty ? address : null,
          roomNumber: newRoomNumber,
          discount: discount,
          discountType: discountType,
          discountStartDate: discountStartDate,
          checkinDate: checkinDateChanged ? checkinDateText : null,
          transferDecision: transferDecisions[booking.id],
          actorName: ref.read(authProvider).currentUser?.name,
        );

        // عند النقل أُعيد البناء ورُفعت الليالي المعدلة
        // والإجماليات داخل معاملة المستودع؛ بلا نقل تُشتق
        // الليالي محلياً بلا outbox (تحديث الحجز مُدرج أصلاً).
        if (!roomChanged) {
          final derivedService = BookingDerivedFieldsService(db);
          await derivedService.refreshForBookingId(
            booking.id,
            enqueueOutbox: false,
          );
        }
      }

      // ✅ رفع فوري لتحديث بيانات الضيف (ونقل البيانات المالية إذا تغيرت الغرفة)
      // إلى Appwrite Cloud بعد اكتمال كل العمليات.
      unawaited(ref.read(appwriteSyncManagerProvider).pushLocalChanges());

      _hasUnsavedChanges = false;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              hasRoomChanges
                  ? 'تم تحديث بيانات الضيف ونقل الغرفة بالمقاطع بنجاح'
                  : 'تم تحديث بيانات الضيف بنجاح',
            ),
            backgroundColor: Colors.green,
          ),
        );
        Navigator.pop<bool>(context, true);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('تعذر حفظ التغييرات: $error'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  /// تأكيد نقل الغرفة: الماضي يُجمّد ويُرفع بسعر الغرفة
  /// القديمة، والمدفوعات التاريخية تبقى منسوبة لغرفتها،
  /// والتعديلات النشطة تحتاج قرار استمرار/إيقاف صريحاً بلا
  /// افتراضي — التأكيد معطّل حتى يُختار لكل حجز معني.
  /// يعيد null عند الإلغاء، وخريطة قرار لكل حجز متغير.
  Future<Map<int, TransferDecision?>?> _showRoomChangeConfirmation() async {
    final db = ref.read(databaseProvider);
    final changed =
        <
          ({
            Booking booking,
            String oldRoom,
            String newRoom,
            bool needsDecision,
            int adjustments,
          })
        >[];
    String? priceWarning;
    final today = GuestSettlementEngine.parseDay(
      HotelTimeEngine.getHotelDayKey(),
    )!;

    for (final booking in widget.guest.bookings) {
      final oldRoom = _originalRooms[booking.id]!;
      final newRoom = _roomSelections[booking.id]!;
      if (oldRoom == newRoom) continue;
      final adjustments = await BookingPriceAdjustmentService(
        db,
      ).getActiveAdjustments(booking.localUuid);
      final checkoutRaw = booking.actualCheckout?.trim();
      final completed =
          checkoutRaw != null &&
          checkoutRaw.isNotEmpty &&
          (DateTime.tryParse(checkoutRaw)?.isAfter(DateTime.now()) == false);
      changed.add((
        booking: booking,
        oldRoom: oldRoom,
        newRoom: newRoom,
        needsDecision:
            !completed &&
            GuestSettlementEngine.transferNeedsDecision(adjustments, today),
        adjustments: adjustments.length,
      ));
      if (priceWarning == null) {
        final oldRoomData =
            await (db.select(db.rooms)
                  ..where((r) => r.roomNumber.equals(oldRoom))
                  ..where((r) => r.deletedAt.isNull()))
                .getSingleOrNull();
        final newRoomData =
            await (db.select(db.rooms)
                  ..where((r) => r.roomNumber.equals(newRoom))
                  ..where((r) => r.deletedAt.isNull()))
                .getSingleOrNull();
        if (oldRoomData != null && newRoomData != null) {
          final oldPrice = oldRoomData.price.truncate();
          final newPrice = newRoomData.price.truncate();
          if (oldPrice != newPrice) {
            final diff = newPrice - oldPrice;
            priceWarning =
                'سعر الغرفة يتغير من ليلة النقل: $oldPrice → $newPrice ريال '
                '(${diff > 0 ? '+' : ''}$diff) — الماضي لا يُعاد تسعيره';
          }
        }
      }
    }

    // تذكير بآخر اختيار فقط — لا افتراضي صامت لكل حجز.
    final lastDecision = await TransferDecisionReminderStore.loadLastDecision();
    if (!mounted) return null;
    final decisions = <int, TransferDecision?>{};
    final result = await showDialog<Map<int, TransferDecision?>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final allDecided = changed
              .where((entry) => entry.needsDecision)
              .every((entry) => decisions[entry.booking.id] != null);
          return AlertDialog(
            title: const Text('تأكيد نقل الغرفة'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final entry in changed) ...[
                    Text(
                      'من ${entry.oldRoom} إلى ${entry.newRoom}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const Text(
                      'ليالي ما قبل النقل تُجمّد وتُرفع بسعر الغرفة '
                      'القديمة وتعديلاتها، وليلة النقل وما بعدها '
                      'بسعر الجديدة. المدفوعات التاريخية تبقى '
                      'منسوبة لغرفتها وقت قبضها.',
                      style: TextStyle(fontSize: 13),
                    ),
                    if (entry.needsDecision) ...[
                      const SizedBox(height: 8),
                      Text(
                        'توجد ${entry.adjustments} تعديلات سعر نشطة — '
                        'ماذا يحدث لها عند النقل؟',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      if (lastDecision != null)
                        Text(
                          'تذكير: آخر مرة اخترت '
                          '${lastDecision == TransferDecision.continueAdjustments ? 'استمرار التعديل' : 'إيقاف التعديل'}'
                          ' — اختر صراحة لهذا النقل.',
                        ),
                      RadioListTile<TransferDecision>(
                        value: TransferDecision.continueAdjustments,
                        // ignore: deprecated_member_use
                        groupValue: decisions[entry.booking.id],
                        // ignore: deprecated_member_use
                        onChanged: (value) => setDialogState(
                          () => decisions[entry.booking.id] = value,
                        ),
                        title: const Text(
                          'استمرار التعديل على الغرفة الجديدة',
                        ),
                        subtitle: const Text(
                          'تُغلق فترة القديمة عند أمس وتُفتح فترة '
                          'جديدة من يوم النقل',
                        ),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                      ),
                      RadioListTile<TransferDecision>(
                        value: TransferDecision.stopAdjustments,
                        // ignore: deprecated_member_use
                        groupValue: decisions[entry.booking.id],
                        // ignore: deprecated_member_use
                        onChanged: (value) => setDialogState(
                          () => decisions[entry.booking.id] = value,
                        ),
                        title: const Text('إيقاف التعديل عند النقل'),
                        subtitle: const Text(
                          'تبدأ الغرفة الجديدة بسعرها النظيف',
                        ),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                      ),
                    ],
                    const SizedBox(height: 12),
                  ],
                  if (priceWarning != null)
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Theme.of(
                          context,
                        ).colorScheme.tertiaryContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.warning_amber, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              priceWarning,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('إلغاء'),
              ),
              FilledButton(
                onPressed: allDecided
                    ? () => Navigator.pop(context, decisions)
                    : null,
                child: const Text('تأكيد النقل'),
              ),
            ],
          );
        },
      ),
    );
    final chosen = result?.values.whereType<TransferDecision>().lastOrNull;
    if (chosen != null) {
      await TransferDecisionReminderStore.remember(chosen);
    }
    return result;
  }

  Future<void> _pickDate(TextEditingController controller) async {
    final initialDate = _parseDate(controller.text) ?? DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null) {
      return;
    }
    setState(() {
      controller.text = _formatDate(date);
    });
  }

  DateTime? _parseDate(String value) {
    if (value.isEmpty) {
      return null;
    }
    try {
      return DateTime.parse(value);
    } catch (_) {
      return null;
    }
  }

  String _formatDate(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_hasUnsavedChanges,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          return;
        }
        _showDiscardDialog(context);
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('تعديل بيانات الضيف'),
          actions: [
            TextButton(
              onPressed: _saving ? null : _saveChanges,
              child: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('حفظ', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
        body: AbsorbPointer(
          absorbing: _saving,
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.info_outline),
                    title: Text(widget.guest.name),
                    subtitle: Text(
                      'عدد الحجوزات: ${widget.guest.bookings.length}',
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                _buildSectionTitle('البيانات الأساسية'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        _buildTextField(
                          controller: _nameController,
                          label: 'اسم الضيف',
                          icon: Icons.person,
                          validator: (value) =>
                              value == null || value.trim().isEmpty
                              ? 'الاسم مطلوب'
                              : null,
                        ),
                        const SizedBox(height: 12),
                        _buildTextField(
                          controller: _phoneController,
                          label: 'رقم الهاتف (اختياري)',
                          icon: Icons.phone,
                          keyboardType: TextInputType.phone,
                          inputFormatters: const [englishIntegerInputFormatter],
                        ),
                        const SizedBox(height: 12),
                        _buildTextField(
                          controller: _emailController,
                          label: 'البريد الإلكتروني (اختياري)',
                          icon: Icons.email,
                          keyboardType: TextInputType.emailAddress,
                          validator: (value) {
                            if (value == null || value.isEmpty) {
                              return null;
                            }
                            final emailRegex = RegExp(r'^.+@.+\..+$');
                            if (!emailRegex.hasMatch(value)) {
                              return 'صيغة بريد غير صحيحة';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 12),
                        _buildTextField(
                          controller: _nationalityController,
                          label: 'الجنسية',
                          icon: Icons.flag,
                          validator: (value) =>
                              value == null || value.trim().isEmpty
                              ? 'الجنسية مطلوبة'
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                _buildSectionTitle('تفاصيل الهوية'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        DropdownButtonFormField<String>(
                          initialValue: _idTypes.contains(_idType)
                              ? _idType
                              : null,
                          items: _idTypes
                              .map(
                                (t) =>
                                    DropdownMenuItem(value: t, child: Text(t)),
                              )
                              .toList(),
                          onChanged: (value) => setState(() {
                            _idType = value ?? _idType;
                            _hasUnsavedChanges = true;
                          }),
                          decoration: const InputDecoration(
                            labelText: 'نوع الهوية',
                            prefixIcon: Icon(Icons.badge),
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _idNumberController,
                          decoration: const InputDecoration(
                            labelText: 'رقم الهوية',
                            prefixIcon: Icon(Icons.numbers),
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: const [englishIntegerInputFormatter],
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return null;
                            }
                            if (!RegExp(r'^[0-9]+$').hasMatch(value.trim())) {
                              return 'أرقام فقط';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: TextFormField(
                                controller: _idIssueDateController,
                                readOnly: true,
                                decoration: const InputDecoration(
                                  labelText: 'تاريخ إصدار الهوية',
                                  suffixIcon: Icon(Icons.calendar_today),
                                  border: OutlineInputBorder(),
                                ),
                                onTap: () => _pickDate(_idIssueDateController),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: TextFormField(
                                controller: _idIssuePlaceController,
                                decoration: const InputDecoration(
                                  labelText: 'جهة الإصدار',
                                  border: OutlineInputBorder(),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                _buildSectionTitle('معلومات إضافية'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: _buildTextField(
                      controller: _addressController,
                      label: 'العنوان (اختياري)',
                      icon: Icons.location_on,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                _buildSectionTitle('الحجوزات والغرف'),
                ...widget.guest.bookings.map(_buildBookingRoomCard),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _saving ? null : _saveChanges,
                  icon: const Icon(Icons.save),
                  label: const Text('حفظ التعديلات'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _markUnsaved() {
    if (!_hasUnsavedChanges) {
      setState(() => _hasUnsavedChanges = true);
    }
  }

  void _showDiscardDialog(BuildContext context) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            title: const Text('تغييرات غير محفوظة'),
            content: const Text('هل تريد المغادرة بدون حفظ التغييرات؟'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('إلغاء'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).pop();
                },
                child: const Text('مغادرة'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    TextInputType keyboardType = TextInputType.text,
    List<TextInputFormatter>? inputFormatters,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      inputFormatters:
          inputFormatters ??
          ((keyboardType == TextInputType.phone ||
                  keyboardType == TextInputType.number)
              ? const [englishIntegerInputFormatter]
              : null),
      validator: validator,
      decoration: InputDecoration(
        labelText: label,
        prefixIcon: Icon(icon),
        border: const OutlineInputBorder(),
      ),
    );
  }

  Widget _buildBookingRoomCard(Booking booking) {
    final roomsAsync = ref.watch(roomsListProvider);
    final discountController =
        _discountControllers[booking.id] ?? TextEditingController();
    final discountStartDateController =
        _discountStartDateControllers[booking.id] ?? TextEditingController();
    final currentUser = ref.watch(authProvider).currentUser;
    final canViewPriceAdjustments =
        currentUser?.canViewPriceAdjustments ?? false;
    final canDiscount = currentUser?.canDiscountPayments ?? false;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.hotel, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'حجز رقم ${booking.id}',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      Text(
                        'حالة: ${booking.status} • دخول: ${booking.checkinDate}',
                        style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            roomsAsync.when(
              loading: () => const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: LinearProgressIndicator(),
              ),
              error: (err, stack) => TextFormField(
                initialValue: _roomSelections[booking.id],
                readOnly: true,
                decoration: const InputDecoration(
                  labelText: 'رقم الغرفة *',
                  helperText: 'تعذر تحميل قائمة الغرف',
                  border: OutlineInputBorder(),
                ),
              ),
              data: (rooms) {
                final availableRooms =
                    rooms
                        .where(
                          (room) => StatusUtils.isRoomAvailable(room.status),
                        )
                        .toList()
                      ..sort((a, b) => a.roomNumber.compareTo(b.roomNumber));

                final currentValue = _roomSelections[booking.id]!;
                final items = <DropdownMenuItem<String>>[];

                if (!availableRooms.any(
                  (room) => room.roomNumber == currentValue,
                )) {
                  items.add(
                    DropdownMenuItem(
                      value: currentValue,
                      child: Text('$currentValue (الحالي)'),
                    ),
                  );
                }

                items.addAll(
                  availableRooms.map(
                    (room) => DropdownMenuItem(
                      value: room.roomNumber,
                      child: Text('${room.roomNumber} • ${room.type}'),
                    ),
                  ),
                );

                final originalRoom = _originalRooms[booking.id];
                final isChanged = currentValue != originalRoom;

                return Column(
                  children: [
                    DropdownButtonFormField<String>(
                      initialValue: currentValue,
                      items: items,
                      onChanged: (value) {
                        setState(() {
                          _roomSelections[booking.id] = value ?? currentValue;
                          _hasUnsavedChanges = true;
                        });
                      },
                      decoration: InputDecoration(
                        labelText: 'رقم الغرفة *',
                        border: const OutlineInputBorder(),
                        suffixIcon: isChanged
                            ? const Icon(Icons.edit, color: Colors.orange)
                            : null,
                      ),
                      validator: (value) =>
                          value == null || value.trim().isEmpty
                          ? 'مطلوب'
                          : null,
                    ),
                    if (isChanged)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.orange.shade50,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.info_outline,
                                size: 16,
                                color: Colors.orange,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'سيتم نقل الغرفة من $originalRoom إلى $currentValue',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: _checkinDateControllers[booking.id],
                      readOnly: true,
                      decoration: InputDecoration(
                        labelText: 'تاريخ الدخول',
                        prefixIcon: const Icon(Icons.login),
                        hintText: 'اضغط لتعديل تاريخ الدخول',
                        border: const OutlineInputBorder(),
                        suffixIcon:
                            _checkinDateControllers[booking.id]!.text !=
                                booking.checkinDate.split('T').first
                            ? const Icon(Icons.edit, color: Colors.orange)
                            : null,
                      ),
                      onTap: () async {
                        final controller = _checkinDateControllers[booking.id];
                        if (controller != null) {
                          await _pickDate(controller);
                        }
                        if (!mounted) return;
                        setState(() {});
                      },
                    ),
                    if (_checkinDateControllers[booking.id]!.text !=
                        booking.checkinDate.split('T').first)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.blue.shade50,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.info_outline,
                                size: 16,
                                color: Colors.blue,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'سيتم تغيير تاريخ الدخول وإعادة حساب المبالغ تلقائياً',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.blue.shade700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    PriceAdjustmentSettlementSection(
                      booking: booking,
                      db: ref.read(databaseProvider),
                      canViewPriceAdjustments: canViewPriceAdjustments,
                      canDiscountPayments: canDiscount,
                      canRetroactive:
                          currentUser?.canRetroactivePriceCorrection ?? false,
                      appliedBy: currentUser?.name ?? 'system',
                      onChanged: () {
                        if (mounted) setState(() {});
                      },
                    ),
                    if (booking.discount > 0 && canViewPriceAdjustments) ...[
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.green.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: Colors.green.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Row(
                              children: [
                                Icon(
                                  Icons.history,
                                  color: Colors.green,
                                  size: 18,
                                ),
                                SizedBox(width: 8),
                                Text(
                                  'خصم إداري إرثي قائم',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: Colors.green,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              booking.discountType == 'total'
                                  ? 'خصم إرثي على الإجمالي بمبلغ '
                                        '${booking.discount.truncate()} ريال؛ '
                                        'أثره المطبق فعلاً بعد حدّ ريال '
                                        'لكل ليلة داخل بطاقة التسوية '
                                        'أعلاه — للعرض فقط، والجديد '
                                        'تعديل مؤرخ.'
                                  : 'خصم إرثي لكل ليلة بمبلغ '
                                        '${booking.discount.truncate()} ريال '
                                        '${((booking.discountStartDate?.trim().length ?? 0) >= 10) ? 'من ${booking.discountStartDate!.trim().substring(0, 10)}' : 'من بداية الإقامة'}؛ '
                                        'يُجمع مع تعديلات السعر المؤرخة '
                                        'ولا يُستبدل صامتاً — للعرض '
                                        'فقط، والجديد تعديل مؤرخ.',
                              style: const TextStyle(fontSize: 12),
                            ),
                            const SizedBox(height: 12),
                            TextFormField(
                              controller: discountController,
                              readOnly: true,
                              enabled: false,
                              keyboardType: TextInputType.number,
                              inputFormatters: const [
                                englishIntegerInputFormatter,
                              ],
                              decoration: const InputDecoration(
                                labelText: 'قيمة الخصم الإرثي (ريال)',
                                border: OutlineInputBorder(),
                                prefixIcon: Icon(Icons.discount),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Expanded(
                                  child: DropdownButtonFormField<String>(
                                    initialValue:
                                        _discountTypeSelections[booking.id] ??
                                        'per_night',
                                    items: const [
                                      DropdownMenuItem(
                                        value: 'per_night',
                                        child: Text('لكل ليلة'),
                                      ),
                                      DropdownMenuItem(
                                        value: 'total',
                                        child: Text('إجمالي'),
                                      ),
                                    ],
                                    onChanged: null,
                                    decoration: const InputDecoration(
                                      labelText: 'نوع الخصم الإرثي',
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: TextFormField(
                                    controller: discountStartDateController,
                                    readOnly: true,
                                    enabled: false,
                                    decoration: const InputDecoration(
                                      labelText: 'من تاريخ (اختياري)',
                                      border: OutlineInputBorder(),
                                      prefixIcon: Icon(Icons.calendar_today),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
