// ignore_for_file: use_build_context_synchronously
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../mixins/sync_on_exit_mixin.dart';
import '../../providers/appwrite_providers.dart';
import '../../providers/auth_provider.dart';
import '../../providers/custom_list_providers.dart';
import '../../providers/repository_providers.dart';
import '../../providers/room_payment_status_provider.dart';
import '../../providers/service_providers.dart';
import '../../services/blacklist_ack_store.dart';
import '../../services/blacklist_name_matcher.dart';
import '../../services/booking_price_adjustment_service.dart';
import '../../services/central_sync_coordinator.dart';
import '../../services/checkout_refund_service.dart';
import '../../services/guest_settlement_engine.dart';
import '../../services/transfer_decision_reminder_store.dart';
import '../../services/hotel_time_engine.dart';
import '../../services/local_db.dart';
import '../../services/repositories/blacklist_repository.dart';
import '../../services/repositories/rooms_repository.dart';
import '../../services/screen_sync_controller.dart';
import '../../utils/debug_log.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_timezone.dart';
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/root_save_notifications.dart';
import '../../utils/status_utils.dart';
import '../../utils/time.dart';

class BookingEditScreen extends ConsumerStatefulWidget {
  const BookingEditScreen({super.key, this.existing, this.initialRoomNumber});
  final Booking? existing;
  final String? initialRoomNumber;
  @override
  ConsumerState<BookingEditScreen> createState() => _BookingEditScreenState();
}

class _BookingEditScreenState extends ConsumerState<BookingEditScreen>
    with SyncOnExitMixin {
  @override
  String get screenId => 'booking_edit';

  @override
  Duration get debounceDelay => const Duration(seconds: 15);

  final _formKey = GlobalKey<FormState>();
  final _guestName = TextEditingController();
  final _guestPhone = TextEditingController();
  final _guestNationality = TextEditingController(text: 'يمني');
  final _guestAddress = TextEditingController();
  final _guestIdNumber = TextEditingController();
  final _guestIdIssueDate = TextEditingController();
  final _guestIdIssuePlace = TextEditingController();
  final _roomNumber = TextEditingController();
  final _checkin = TextEditingController();
  final _checkout = TextEditingController();
  final _expectedNights = TextEditingController(text: '1');
  final _notes = TextEditingController();

  String _status = 'محجوزة';
  bool _checkinTouched = false;
  bool _statusTouched = false;
  bool _crossingNotice = false;
  String? _defaultHotelDayKey;
  StreamSubscription<String>? _hotelDaySub;
  String _idType = 'بطاقة شخصية';
  bool _roomInitialized = false;
  bool _isSaving = false;

  // متغيرات الدفع المتقدم
  bool _hasAdvancePayment = false;
  final _advancePayment = TextEditingController();
  String _paymentMethod = 'نقدي';
  final _paymentNotes = TextEditingController();

  /// أنواع الهوية من القائمة الديناميكية
  List<String> get _idTypes {
    final asyncTypes = ref.watch(customListNamesProvider(kListKeyIdType));
    final types = asyncTypes.valueOrNull ?? kDefaultIdTypes;
    // التأكد من أن القيمة المحددة موجودة في القائمة
    if (_idType.isNotEmpty && !types.contains(_idType)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(
            () => _idType = types.isNotEmpty ? types.first : 'بطاقة شخصية',
          );
        }
      });
    }
    return types;
  }

  /// طرق الدفع من القائمة الديناميكية
  List<String> get _paymentMethods {
    final asyncTypes = ref.watch(
      customListNamesProvider(kListKeyPaymentMethod),
    );
    final methods = asyncTypes.valueOrNull ?? kDefaultPaymentMethods;
    // التأكد من أن القيمة المحددة موجودة في القائمة
    if (_paymentMethod.isNotEmpty && !methods.contains(_paymentMethod)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(
            () => _paymentMethod = methods.isNotEmpty ? methods.first : 'نقدي',
          );
        }
      });
    }
    return methods;
  }

  static const _statusOptions = ['محجوزة', 'مؤقت', 'شاغرة', 'مكتمل', 'ملغي'];

  /// ✅ (2026-09-30) تطبيع أي حالة خام من القاعدة/المزامنة إلى أقرب خيار
  /// قانوني من [_statusOptions] — يمنع القائمة المنسدلة العمياء.
  static String _normalizeBookingStatus(String raw) {
    final s = raw.trim();
    if (_statusOptions.contains(s)) {
      return s;
    }
    if (StatusUtils.isProvisional(s)) {
      return 'مؤقت';
    }
    if (s.contains('مكتمل') ||
        s == 'completed' ||
        s == 'checked_out' ||
        s == 'checked out') {
      return 'مكتمل';
    }
    if (s == 'ملغي' || s == 'ملغى' || s == 'cancelled' || s == 'canceled') {
      return 'ملغي';
    }
    if (StatusUtils.isActiveBooking(s)) {
      return 'محجوزة';
    }
    return 'محجوزة';
  }

  @override
  void initState() {
    super.initState();

    _guestName.addListener(markDataChanged);
    _guestPhone.addListener(markDataChanged);
    _guestNationality.addListener(markDataChanged);
    _guestAddress.addListener(markDataChanged);
    _guestIdNumber.addListener(markDataChanged);
    _guestIdIssueDate.addListener(markDataChanged);
    _guestIdIssuePlace.addListener(markDataChanged);
    _roomNumber.addListener(markDataChanged);
    _checkin.addListener(markDataChanged);
    _checkout.addListener(markDataChanged);
    _expectedNights.addListener(markDataChanged);
    _notes.addListener(markDataChanged);
    _advancePayment.addListener(markDataChanged);
    _paymentNotes.addListener(markDataChanged);

    final b = widget.existing;
    if (b != null) {
      _guestName.text = b.guestName;
      _guestPhone.text = b.guestPhone;
      _guestNationality.text = b.guestNationality.isEmpty
          ? 'يمني'
          : b.guestNationality;
      _guestAddress.text = b.guestAddress ?? '';
      _guestIdNumber.text = b.guestIdNumber;
      _guestIdIssueDate.text = b.guestIdIssueDate ?? '';
      _guestIdIssuePlace.text = b.guestIdIssuePlace ?? '';
      _roomNumber.text = b.roomNumber;
      _checkin.text = b.checkinDate;
      _checkout.text = b.checkoutDate ?? '';
      _expectedNights.text = b.expectedNights.toString();
      _notes.text = b.notes ?? '';
      // ✅ (2026-09-30) تطبيع الحالة: القيم الواردة بالمزامنة ('نشط'/
      // 'active'/'محجوز'/'confirmed'/'قيد الحجز'...) لا تطابق عناصر
      // القائمة المنسدلة (_statusOptions) فيظهر حقل «الحالة» فارغاً
      // (عائلة خطأ حالة الموظف) — نحوّلها لأقرب قيمة قانونية بنفس الدلالة.
      _status = _normalizeBookingStatus(b.status);
      _idType = b.guestIdType;
      _roomInitialized = true;
    } else {
      if (widget.initialRoomNumber != null &&
          widget.initialRoomNumber!.isNotEmpty) {
        _roomNumber.text = widget.initialRoomNumber!;
        _roomInitialized = true;
      }
      // افتراضي بتوقيت عدن لا الجهاز: دخول الآن وحالة مؤقت
      // بين 09:00 و14:00 عدن.
      final adenNow = HotelTimezone.now();
      _checkin.text = _formatDateTime(adenNow);
      _defaultHotelDayKey = HotelDayTicker.instance.currentDayKey;
      if (adenNow.hour >= 9 && adenNow.hour < 14) {
        _status = 'مؤقت';
      }
      // عبور 14:01 أثناء تحرير حجز جديد: الافتراضي غير الملموس
      // يتحدث (دخول + حالة)، واليدوي يبقى، مع تنبيه ظاهر.
      _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
        if (!mounted || widget.existing != null) return;
        if (day == _defaultHotelDayKey) return;
        _defaultHotelDayKey = day;
        setState(() {
          _crossingNotice = true;
          final nowAden = HotelTimezone.now();
          if (!_checkinTouched) {
            _checkin.text = _formatDateTime(nowAden);
          }
          if (!_statusTouched) {
            _status = (nowAden.hour >= 9 && nowAden.hour < 14)
                ? 'مؤقت'
                : 'محجوزة';
          }
        });
        _recalculateExpectedNights();
      });
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _recalculateExpectedNights(),
    );
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    _guestName.removeListener(markDataChanged);
    _guestPhone.removeListener(markDataChanged);
    _guestNationality.removeListener(markDataChanged);
    _guestAddress.removeListener(markDataChanged);
    _guestIdNumber.removeListener(markDataChanged);
    _guestIdIssueDate.removeListener(markDataChanged);
    _guestIdIssuePlace.removeListener(markDataChanged);
    _roomNumber.removeListener(markDataChanged);
    _checkin.removeListener(markDataChanged);
    _checkout.removeListener(markDataChanged);
    _expectedNights.removeListener(markDataChanged);
    _notes.removeListener(markDataChanged);
    _advancePayment.removeListener(markDataChanged);
    _paymentNotes.removeListener(markDataChanged);

    _guestName.dispose();
    _guestPhone.dispose();
    _guestNationality.dispose();
    _guestAddress.dispose();
    _guestIdNumber.dispose();
    _guestIdIssueDate.dispose();
    _guestIdIssuePlace.dispose();
    _roomNumber.dispose();
    _checkin.dispose();
    _checkout.dispose();
    _expectedNights.dispose();
    _notes.dispose();
    _advancePayment.dispose();
    _paymentNotes.dispose();
    super.dispose();
  }

  Future<void> _pickContact() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('اختيار جهات الاتصال غير متاح على هذا الجهاز'),
          ),
        );
      }
      return;
    }
    final status = await Permission.contacts.request();
    if (!status.isGranted) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('يرجى منح صلاحية الوصول لجهات الاتصال')),
        );
      }
      return;
    }

    final contact = await FlutterContacts.openExternalPick();
    if (contact == null || !mounted) {
      return;
    }

    final fullContact = await FlutterContacts.getContact(contact.id);
    if (!mounted) {
      return;
    }

    if (fullContact != null && fullContact.phones.isNotEmpty) {
      final rawPhone = fullContact.phones.first.number;
      final normalizedPhone = _normalizePhoneForWhatsApp(rawPhone);
      _guestPhone.text = normalizedPhone;
      if (_guestName.text.isEmpty) {
        _guestName.text = fullContact.displayName;
      }
      markDataChanged();
    }
  }

  String _normalizePhoneForWhatsApp(String value) {
    var phone = value.replaceAll(RegExp('[^0-9+]'), '');
    if (phone.startsWith('+')) {
      phone = phone.substring(1);
    }
    if (phone.startsWith('00')) {
      phone = phone.substring(2);
    }
    if (phone.startsWith('0') && phone.length == 10) {
      phone = '967${phone.substring(1)}';
    }
    if (!phone.startsWith('967') && phone.length == 9) {
      phone = '967$phone';
    }
    return phone;
  }

  @override
  Widget build(BuildContext context) {
    final repo = ref.watch(bookingsRepoProvider);
    final roomsAsync = ref.watch(roomsListProvider);
    return PopScope(
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.existing == null ? 'إضافة حجز' : 'تعديل حجز'),
          actions: [
            StreamBuilder<SyncStatus>(
              stream: syncStatusStream,
              builder: (context, snapshot) {
                final status = snapshot.data ?? SyncStatus.idle;
                return _buildSyncIndicator(status);
              },
            ),
          ],
        ),
        body: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(8),
            children: [
              _buildSectionTitle('بيانات النزيل'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    children: [
                      TextFormField(
                        controller: _guestName,
                        decoration: const InputDecoration(
                          labelText: 'اسم النزيل *',
                        ),
                        validator: _req,
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _guestPhone,
                        decoration: InputDecoration(
                          labelText: 'رقم الهاتف',
                          suffixIcon: IconButton(
                            icon: const Icon(Icons.contacts),
                            tooltip: 'اختيار من جهات الاتصال',
                            onPressed: _pickContact,
                          ),
                        ),
                        keyboardType: TextInputType.phone,
                        inputFormatters: const [englishIntegerInputFormatter],
                      ),
                      const SizedBox(height: 6),
                      DropdownButtonFormField<String>(
                        initialValue: _idTypes.contains(_idType)
                            ? _idType
                            : null,
                        items: _idTypes
                            .map(
                              (t) => DropdownMenuItem(value: t, child: Text(t)),
                            )
                            .toList(),
                        onChanged: (value) =>
                            setState(() => _idType = value ?? _idType),
                        decoration: const InputDecoration(
                          labelText: 'نوع الهوية',
                        ),
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _guestIdNumber,
                        decoration: const InputDecoration(
                          labelText: 'رقم الهوية *',
                        ),
                        keyboardType: TextInputType.number,
                        inputFormatters: const [englishIntegerInputFormatter],
                        validator: _req,
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _guestIdIssueDate,
                              readOnly: true,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                              decoration: const InputDecoration(
                                labelText: 'تاريخ إصدار الهوية',
                                suffixIcon: Icon(Icons.calendar_today),
                              ),
                              onTap: () =>
                                  _pickDate(_guestIdIssueDate, onlyDate: true),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextFormField(
                              controller: _guestIdIssuePlace,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                              decoration: const InputDecoration(
                                labelText: 'جهة الإصدار',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _guestNationality,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.normal,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'الجنسية *',
                        ),
                        validator: _req,
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _guestAddress,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                        decoration: const InputDecoration(labelText: 'العنوان'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              _buildSectionTitle('تفاصيل الحجز'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    children: [
                      _buildRoomSelector(roomsAsync),
                      const SizedBox(height: 6),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _checkin,
                        readOnly: true,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                        decoration: InputDecoration(
                          labelText: 'تاريخ الوصول *',
                          helperText: _crossingNotice
                              ? 'عبر اليوم الفندقي 14:01 عدن — حُدّث '
                                    'الافتراضي غير المعدّل يدوياً'
                              : 'التنسيق: YYYY-MM-DD HH:MM:SS',
                          suffixIcon: Icon(Icons.event_available),
                        ),
                        validator: _req,
                        onTap: () => _pickDate(_checkin),
                      ),
                      const SizedBox(height: 6),
                      TextFormField(
                        controller: _checkout,
                        readOnly: true,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'تاريخ المغادرة المخطط',
                          helperText: 'التنسيق: YYYY-MM-DD HH:MM:SS',
                          suffixIcon: Icon(Icons.event_busy),
                        ),
                        onChanged: (_) => _recalculateExpectedNights(),
                        onTap: () => _pickDate(_checkout),
                      ),
                      const SizedBox(height: 6),
                      DropdownButtonFormField<String>(
                        key: ValueKey('status-$_status'),
                        initialValue: _status,
                        items: _statusOptions
                            .map(
                              (s) => DropdownMenuItem(value: s, child: Text(s)),
                            )
                            .toList(),
                        onChanged: (value) => setState(() {
                          _statusTouched = true;
                          _status = value ?? _status;
                        }),
                        decoration: const InputDecoration(
                          labelText: 'حالة الحجز',
                        ),
                      ),
                      TextFormField(
                        controller: _expectedNights,
                        readOnly: true,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'عدد الليالي',
                        ),
                      ),
                      if (widget.existing?.actualCheckout != null) ...[
                        const SizedBox(height: 6),
                        TextFormField(
                          initialValue: widget.existing?.actualCheckout,
                          readOnly: true,
                          decoration: const InputDecoration(
                            labelText: 'تاريخ المغادرة الفعلي',
                            suffixIcon: Icon(Icons.lock_clock),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              _buildSectionTitle('الدفع المقدم (اختياري)'),
              Card(
                color: _hasAdvancePayment
                    ? Colors.green.shade50
                    : Colors.grey.shade50,
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Column(
                    children: [
                      CheckboxListTile(
                        title: const Text('هل تم استلام دفعة مقدمة؟'),
                        subtitle: Text(
                          _hasAdvancePayment
                              ? 'سيتم تسجيل الدفعة مع الحجز مباشرة'
                              : 'يمكن تسجيل الدفعات لاحقاً من شاشة المدفوعات',
                        ),
                        value: _hasAdvancePayment,
                        onChanged: (value) =>
                            setState(() => _hasAdvancePayment = value ?? false),
                        activeColor: Colors.green,
                        dense: true,
                        visualDensity: const VisualDensity(
                          horizontal: -4,
                          vertical: -3,
                        ),
                        contentPadding: EdgeInsets.zero,
                      ),
                      if (_hasAdvancePayment) ...[
                        const SizedBox(height: 4),
                        TextFormField(
                          controller: _advancePayment,
                          keyboardType: TextInputType.number,
                          inputFormatters: const [englishIntegerInputFormatter],
                          decoration: const InputDecoration(
                            labelText: 'مبلغ الدفعة المقدمة *',
                            helperText: 'أدخل المبلغ المستلم من النزيل',
                            // prefixText: 'ر.س ',
                          ),
                          validator: _hasAdvancePayment
                              ? (v) {
                                  if (v == null || v.trim().isEmpty) {
                                    return 'مطلوب عند تحديد دفعة مقدمة';
                                  }
                                  final amount = double.tryParse(v.trim());
                                  if (amount == null ||
                                      !amount.isFinite ||
                                      amount <= 0) {
                                    return 'المبلغ يجب أن يكون أكبر من صفر';
                                  }
                                  return null;
                                }
                              : null,
                        ),
                        const SizedBox(height: 4),
                        DropdownButtonFormField<String>(
                          initialValue: _paymentMethods.contains(_paymentMethod)
                              ? _paymentMethod
                              : null,
                          items: _paymentMethods
                              .map(
                                (method) => DropdownMenuItem(
                                  value: method,
                                  child: Text(method),
                                ),
                              )
                              .toList(),
                          onChanged: (value) => setState(
                            () => _paymentMethod = value ?? _paymentMethod,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'طريقة الدفع',
                          ),
                        ),
                        const SizedBox(height: 4),
                        TextFormField(
                          controller: _paymentNotes,
                          decoration: const InputDecoration(
                            labelText: 'ملاحظات الدفعة',
                            helperText: 'مثال: عربون لثلاث ليالي',
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 6),
              _buildSectionTitle('ملاحظات الحجز'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: TextFormField(
                    controller: _notes,
                    minLines: 1,
                    maxLines: 5,
                    decoration: const InputDecoration(
                      labelText: 'ملاحظات إضافية',
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.only(bottom: 20),
                child: FilledButton.icon(
                  onPressed: _isSaving
                      ? null
                      : () async {
                          // قفل فوري قبل أي await (فحص Blacklist قد يطول):
                          // ضغطة ثانية أثناءه لا تبدأ حفظاً موازياً.
                          if (_isSaving) {
                            return;
                          }
                          // التقاط المسار وهوية حدث الحفظ قبل await: إن
                          // فُكّت الشاشة أثناء الحفظ تصل إشارة النجاح
                          // عبر القناة الجذرية مرة واحدة، ولا يُغلق
                          // مسار آخر بالخطأ.
                          final routeCapture = SaveRouteCapture.of(context);
                          final saveEventId = RootSaveNotifications.instance
                              .newEventId('booking_edit_save');
                          setState(() => _isSaving = true);
                          if (_formKey.currentState == null ||
                              !_formKey.currentState!.validate()) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'يرجى تعبئة اسم النزيل ورقم الهوية',
                                ),
                                backgroundColor: Colors.red,
                              ),
                            );
                            setState(() => _isSaving = false);
                            return;
                          }
                          final name = _guestName.text.trim();
                          final phone = _normalizePhone(_guestPhone.text);
                          final nationality =
                              _guestNationality.text.trim().isEmpty
                              ? 'غير معروف'
                              : _guestNationality.text.trim();
                          final address = _optionalText(_guestAddress.text);
                          final idNumber = _guestIdNumber.text.trim();
                          final idIssueDate = _optionalText(
                            _guestIdIssueDate.text,
                          );
                          final idIssuePlace = _optionalText(
                            _guestIdIssuePlace.text,
                          );
                          // لا حفظ صامت لافتراضي قديم: إن عبر اليوم
                          // أثناء التحرير/الخلفية حدّث غير الملموس.
                          if (widget.existing == null) {
                            final currentDay = HotelDayTicker.instance
                                .checkNow();
                            if (currentDay != _defaultHotelDayKey) {
                              _defaultHotelDayKey = currentDay;
                              final nowAden = HotelTimezone.now();
                              if (!_checkinTouched) {
                                _checkin.text = _formatDateTime(nowAden);
                              }
                              if (!_statusTouched) {
                                _status =
                                    (nowAden.hour >= 9 && nowAden.hour < 14)
                                    ? 'مؤقت'
                                    : 'محجوزة';
                              }
                            }
                          }
                          final roomNumber = _roomNumber.text.trim();
                          final checkin = _checkin.text.trim();
                          final checkout = _optionalText(_checkout.text);
                          final expectedNights =
                              int.tryParse(_expectedNights.text.trim()) ?? 1;
                          // ✅ فحص تسلسل التواريخ
                          final checkinDt = _parseDateTime(checkin);
                          final checkoutDt = checkout != null
                              ? _parseDateTime(checkout)
                              : null;
                          if (checkinDt != null &&
                              checkoutDt != null &&
                              checkoutDt.isBefore(checkinDt)) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'تاريخ المغادرة يجب أن يكون بعد تاريخ الوصول',
                                ),
                                backgroundColor: Colors.red,
                              ),
                            );
                            setState(() => _isSaving = false);
                            return;
                          }
                          final calculatedNights = checkinDt == null
                              ? expectedNights
                              : (checkoutDt == null && widget.existing == null)
                              ? 1
                              : Time.nightsWithCutoff(
                                  checkinDt,
                                  checkout: checkoutDt,
                                );
                          final notes = _optionalText(_notes.text);
                          // email removed - unused

                          // مغادرة من التعديل ببوابة bookings.checkout.
                          if (widget.existing != null &&
                              widget.existing!.status != 'مكتمل' &&
                              _status == 'مكتمل' &&
                              !(ref
                                      .read(authProvider)
                                      .currentUser
                                      ?.canCheckoutBookings ??
                                  false)) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'ليست لديك صلاحية مغادرة / إتمام حجز — راجع مدير النظام',
                                ),
                                backgroundColor: Colors.red,
                              ),
                            );
                            setState(() => _isSaving = false);
                            return;
                          }

                          // التقاط كل ما يحتاجه ما بعد الحفظ قبل await:
                          // ref والمتحكمات لا تُلمس بعد فك الشاشة، وإلا
                          // رمى الوصول إليها فبدا الحفظ الناجح فشلاً.
                          final database = ref.read(databaseProvider);
                          final paymentsRepo = ref.read(paymentsRepoProvider);
                          final syncManager = ref.read(
                            appwriteSyncManagerProvider,
                          );
                          final roomsRepo = ref.read(roomsRepoProvider);
                          final centralSyncCoordinator = ref.read(
                            centralSyncCoordinatorProvider,
                          );
                          final currentUsername =
                              ref.read(authProvider).currentUser?.username ??
                              '';
                          final statusValue = _status;
                          final idTypeValue = _idType;
                          final hasAdvancePayment = _hasAdvancePayment;
                          final advanceAmount = double.tryParse(
                            _advancePayment.text.trim(),
                          );
                          final advanceNotes = _paymentNotes.text.trim();
                          final advanceMethod = _paymentMethod;

                          // فحص Blacklist قبل الحفظ: اسم + هوية + هاتف
                          // بمحرك الأجزاء الأربعة. الإلغاء قرار مستخدم،
                          // والمتابعة إقرار موثق — لا حجب تلقائي أبدًا.
                          final blacklistMatches =
                              await _reviewBlacklistBeforeSave(
                                name: name,
                                nationalId: idNumber,
                                phone: phone,
                              );
                          if (blacklistMatches == null) {
                            if (mounted) {
                              setState(() => _isSaving = false);
                            }
                            return; // ألغى المستخدم بعد المراجعة
                          }

                          // نقل الغرفة مع تعديلات نشطة: قرار
                          // استمرار/إيقاف صريح بلا افتراضي قبل
                          // الحفظ — الماضي يُجمّد والمدفوعات
                          // التاريخية تبقى منسوبة لغرفتها.
                          TransferDecision? transferDecision;
                          final existingBooking = widget.existing;
                          if (existingBooking != null &&
                              existingBooking.roomNumber != roomNumber &&
                              existingBooking.status != 'مكتمل') {
                            final adjustments =
                                await BookingPriceAdjustmentService(
                                  database,
                                ).getActiveAdjustments(
                                  existingBooking.localUuid,
                                );
                            final today = GuestSettlementEngine.parseDay(
                              HotelTimeEngine.getHotelDayKey(),
                            )!;
                            if (GuestSettlementEngine.transferNeedsDecision(
                              adjustments,
                              today,
                            )) {
                              if (!mounted) return;
                              transferDecision = await _askTransferDecision(
                                oldRoom: existingBooking.roomNumber,
                                newRoom: roomNumber,
                                adjustments: adjustments.length,
                              );
                              if (transferDecision == null) {
                                if (mounted) {
                                  setState(() => _isSaving = false);
                                }
                                return;
                              }
                            }
                          }

                          try {
                            int? newBookingId;
                            if (widget.existing == null) {
                              newBookingId = await repo.create(
                                roomNumber: roomNumber,
                                guestName: name,
                                guestPhone: phone,
                                guestIdType: idTypeValue,
                                guestIdNumber: idNumber,
                                guestIdIssueDate: idIssueDate,
                                guestIdIssuePlace: idIssuePlace,
                                guestNationality: nationality,
                                guestAddress: address,
                                checkinDate: checkin,
                                checkoutDate: checkout,
                                status: statusValue,
                                notes: notes,
                                expectedNights: expectedNights,
                                calculatedNights: calculatedNights,
                              );
                            } else {
                              newBookingId = widget.existing!.id;

                              // ✅ عند تغيير الحالة إلى "مكتمل"، نسجّل المغادرة الفعلية تلقائياً
                              // ونُحرّر الغرفة — تماماً كما يفعل _completeCheckout في booking_checkout_screen
                              final wasNotCompleted =
                                  widget.existing!.status != 'مكتمل';
                              final isNowCompleted = statusValue == 'مكتمل';
                              String? actualCheckoutValue;
                              int? checkoutCalculatedNights;

                              if (isNowCompleted && wasNotCompleted) {
                                final nowIso = Time.nowIso();
                                actualCheckoutValue = nowIso;
                                final checkinDate =
                                    DateTime.tryParse(checkin) ??
                                    DateTime.now();
                                final nowDate = DateTime.parse(nowIso);
                                checkoutCalculatedNights =
                                    Time.nightsWithCutoff(
                                      checkinDate,
                                      checkout: nowDate,
                                    );
                              }

                              // المغادرة من التعديل + ردّ الرصيد الدائن
                              // في معاملة واحدة (لا ردّ مزدوج).
                              await database.transaction(
                                () async {
                                  await repo.update(
                                    widget.existing!.id,
                                    roomNumber: roomNumber,
                                    guestName: name,
                                    guestPhone: phone,
                                    guestIdType: idTypeValue,
                                    guestIdNumber: idNumber,
                                    guestIdIssueDate: idIssueDate,
                                    guestIdIssuePlace: idIssuePlace,
                                    guestNationality: nationality,
                                    guestAddress: address,
                                    checkinDate: checkin,
                                    checkoutDate: checkout,
                                    actualCheckout: actualCheckoutValue,
                                    status: statusValue,
                                    notes: notes,
                                    expectedNights: expectedNights,
                                    calculatedNights:
                                        checkoutCalculatedNights ??
                                        calculatedNights,
                                    transferDecision: transferDecision,
                                    actorName: ref
                                        .read(authProvider)
                                        .currentUser
                                        ?.name,
                                  );

                                  if (isNowCompleted && wasNotCompleted) {
                                    await CheckoutRefundService(
                                      database,
                                    ).refundCreditBalanceInTransaction(
                                      bookingId: widget.existing!.id,
                                      refundNote:
                                          'رد نقدي — رصيد دائن عند المغادرة',
                                    );
                                  }
                                },
                              );

                              // ✅ تحديث حالة الغرف بعد تسجيل المغادرة
                              if (isNowCompleted && wasNotCompleted) {
                                await _refreshRoomOccupancy(
                                  roomsRepo: roomsRepo,
                                  centralSyncCoordinator:
                                      centralSyncCoordinator,
                                );
                              }
                            }

                            // ✅ الحفظ نجح — نلغي حالة "تغييرات غير مزامنة"
                            // حتى لا يمنع PopScope الخروج
                            // markSaved يلمس متحكم مزامنة الشاشة؛ بعد
                            // فكّها لا حاجة له ولا يجوز أن يرمي.
                            if (mounted) {
                              markSaved();
                            }

                            // إقرار موثق بعد نجاح الحفظ فعليًا في
                            // audit_logs المزامَن (+outbox) بنفس
                            // مفاتيح Kotlin، مربوط بـUUID الحجز ×
                            // UUID سجل Blacklist. فشله لا يلغي حجزًا
                            // حُفظ لكنه يُعلَن — لا ابتلاع صامت.
                            if (blacklistMatches.isNotEmpty) {
                              try {
                                final saved = await repo
                                    .watchOne(newBookingId)
                                    .first;
                                final bookingUuid =
                                    saved?.localUuid ??
                                    widget.existing?.localUuid ??
                                    '';
                                if (bookingUuid.isEmpty) {
                                  throw StateError(
                                    'bookingUuid غير متاح لتوثيق الإقرار',
                                  );
                                }
                                final blacklistRepo = ref.read(
                                  blacklistRepoProvider,
                                );
                                for (final m in blacklistMatches) {
                                  await blacklistRepo.recordAcknowledgement(
                                    BlacklistAcknowledgement(
                                      bookingUuid: bookingUuid,
                                      blacklistUuid: m.entry.uuidKey,
                                      level: m.result.level,
                                      userName: currentUsername,
                                      acknowledgedAtIso: DateTime.now()
                                          .toUtc()
                                          .toIso8601String(),
                                      nameFingerprint:
                                          BlacklistNameMatcher.nameFingerprint(
                                            name,
                                          ),
                                      summary: m.result.summary(),
                                      identityMatch: m.result.identityMatch,
                                      phoneMatch: m.result.phoneMatch,
                                      guestNameNormalized:
                                          BlacklistNameMatcher.normalize(name),
                                    ),
                                  );
                                }
                              } catch (e) {
                                dlog(
                                  () => '⚠️ فشل توثيق إقرار Blacklist: $e',
                                );
                                RootSaveNotifications.instance.showMessageOnce(
                                  eventId: '$saveEventId:blacklist_ack_failed',
                                  message:
                                      'تم حفظ الحجز لكن فشل توثيق إقرار '
                                      'مراجعة Blacklist — قد يعود التنبيه',
                                  backgroundColor: Colors.orange,
                                );
                              }
                            }

                            // ✅ رفع فوري لإنشاء/تحديث الحجز إلى Appwrite Cloud.
                            // قبل الإصلاح: كان الرفع يحدث فقط عبر syncNow() في نهاية الكتلة،
                            // وهي مزامنة كاملة (push + pull) أثقل — pushLocalChanges أسرع
                            // لأنها push-only بدون pull.
                            unawaited(syncManager.pushLocalChanges());

                            // ✅ حفظ الدفعة المقدمة إذا تم تحديدها
                            if (hasAdvancePayment) {
                              if (advanceAmount != null &&
                                  advanceAmount.isFinite &&
                                  advanceAmount > 0) {
                                try {
                                  await paymentsRepo.create(
                                    bookingLocalId: newBookingId,
                                    roomNumber: roomNumber,
                                    amount: advanceAmount,
                                    paymentDate: Time.nowPaymentIso(),
                                    notes: advanceNotes.isEmpty
                                        ? null
                                        : advanceNotes,
                                    paymentMethod: advanceMethod,
                                    revenueType: 'deposit',
                                  );
                                } catch (e) {
                                  dlog(
                                    () => '⚠️ خطأ في حفظ الدفعة المقدمة: $e',
                                  );
                                  RootSaveNotifications.instance.showMessageOnce(
                                    eventId:
                                        '$saveEventId:advance_payment_failed',
                                    message:
                                        'تم حفظ الحجز لكن فشل حفظ الدفعة المقدمة: $e',
                                    backgroundColor: Colors.orange,
                                  );
                                }
                              }
                            }

                            await _refreshRoomOccupancy(
                              roomsRepo: roomsRepo,
                              centralSyncCoordinator: centralSyncCoordinator,
                            );
                            if (mounted) {
                              ref.invalidate(roomsListProvider);
                              ref.invalidate(bookingsListProvider);
                              ref.invalidate(roomsWithPaymentStatusProvider);
                            }

                            // ✅ الحفظ المحلي اكتمل — المزامنة صامتة في الخلفية
                            // ولا تحجب التنقل ولا تنتظر الشبكة.
                            if (mounted) {
                              unawaited(syncNow());
                            }
                            // إشارة نجاح جذرية مرة واحدة حتى لو فُكّت
                            // الشاشة أثناء الحفظ، ثم إغلاق مسارها إن
                            // بقي هو الحالي.
                            RootSaveNotifications.instance.showMessageOnce(
                              eventId: saveEventId,
                              message: 'تم حفظ الحجز بنجاح',
                              backgroundColor: Colors.green,
                            );
                            routeCapture.popIfCurrent();
                          } on StateError catch (e) {
                            // خطأ منطقي (مثل: حجز مزدوج لنفس الغرفة)
                            RootSaveNotifications.instance.showMessageOnce(
                              eventId: '$saveEventId:error',
                              message: e.message,
                              backgroundColor: Colors.red.shade900,
                              duration: const Duration(seconds: 3),
                            );
                          } catch (e) {
                            // أي خطأ آخر (قاعدة بيانات، شبكة، إلخ)
                            RootSaveNotifications.instance.showMessageOnce(
                              eventId: '$saveEventId:error',
                              message: 'فشل حفظ الحجز: $e',
                              backgroundColor: Colors.red.shade900,
                              duration: const Duration(seconds: 3),
                            );
                            dlog(() => '❌ خطأ في حفظ الحجز: $e');
                          } finally {
                            if (mounted) {
                              setState(() => _isSaving = false);
                            }
                          }
                        },
                  icon: const Icon(Icons.save),
                  label: const Text('حفظ الحجز'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// مراجعة Blacklist قبل الحفظ. يعيد:
  /// - `null`: ألغى المستخدم بعد رؤية التنبيه (قراره، لا حجب آلي).
  /// - قائمة فارغة: لا تنبيه، أو سبق الإقرار به لنفس الحجز×السجل
  ///   بنفس الاسم والمستوى والدليل، أو فشل الفحص (لا يكسر الحفظ).
  /// - قائمة: تطابقات أقرّ بها المستخدم وتُوثَّق بعد نجاح الحفظ.
  Future<List<BlacklistMatch>?> _reviewBlacklistBeforeSave({
    required String name,
    required String nationalId,
    required String phone,
  }) async {
    List<BlacklistMatch> matches;
    try {
      matches = await ref
          .read(blacklistRepoProvider)
          .findBlacklistMatches(name, nationalId: nationalId, phone: phone);
    } catch (_) {
      return const [];
    }
    if (matches.isEmpty) return const [];

    // كتم المُقرّ به سابقًا لنفس الحجز (تعديل قائم) — تغيّر الاسم
    // أو ارتفاع المستوى أو دليل هوية/هاتف جديد يعيد التنبيه.
    final existingUuid = widget.existing?.localUuid ?? '';
    if (existingUuid.isNotEmpty) {
      try {
        final blacklistRepo = ref.read(blacklistRepoProvider);
        final pending = <BlacklistMatch>[];
        for (final m in matches) {
          final acked = await blacklistRepo.isAcknowledged(
            bookingUuid: existingUuid,
            blacklistUuid: m.entry.uuidKey,
            level: m.result.level,
            guestName: name,
            identityMatch: m.result.identityMatch,
            phoneMatch: m.result.phoneMatch,
          );
          if (!acked) pending.add(m);
        }
        matches = pending;
      } catch (_) {
        // فشل قراءة الإقرارات = تنبيه من جديد، لا كتم صامت.
      }
    }
    if (matches.isEmpty || !mounted) return matches;

    final canSeeSensitive =
        ref.read(authProvider).currentUser?.canManageRecords ?? false;
    String mask(String? v) {
      final t = (v ?? '').trim();
      if (t.isEmpty) return '—';
      return canSeeSensitive ? t : '••••••';
    }

    final proceed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.gavel, color: Colors.red),
            SizedBox(width: 8),
            Expanded(child: Text('تنبيه Blacklist — مراجعة قبل الحفظ')),
          ],
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'التشابه ليس إثباتًا للهوية، ولا يُمنع الحجز '
                  'تلقائيًا. راجع الأجزاء المتطابقة والمختلفة، '
                  'فالمتابعة إقرار موثق باسمك ووقته.',
                ),
                const SizedBox(height: 12),
                for (final m in matches) ...[
                  Text(
                    '${m.result.level.label} — درجة '
                    '${m.result.score.toStringAsFixed(1)}',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.red,
                    ),
                  ),
                  Text('في القائمة: ${m.entry.name}'),
                  Text('في الحجز: $name'),
                  if (m.result.matchedParts.isNotEmpty)
                    Text(
                      'أجزاء متطابقة: ${m.result.matchedParts.map((c) => '${c.positionNote ?? c.part.label} (${c.blacklistPart}${c.fuzzy ? ' ≈ تقريبي' : ''})').join('، ')}',
                    ),
                  if (m.result.differingParts.isNotEmpty)
                    Text(
                      'أجزاء مختلفة: ${m.result.differingParts.map((c) => '${c.part.label} (${c.blacklistPart} ≠ ${c.bookingPart ?? '—'})').join('، ')}',
                    ),
                  if (m.result.reasons.isNotEmpty)
                    Text('السبب: ${m.result.reasons.join('، ')}'),
                  Text('الهوية: ${mask(m.entry.nationalId)}'),
                  Text('الهاتف: ${mask(m.entry.phone)}'),
                  Text('سبب الإدراج: ${mask(m.entry.reason)}'),
                  const Divider(),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء الحفظ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('راجعتُ وأقرّ — متابعة الحفظ'),
          ),
        ],
      ),
    );
    return proceed == true ? matches : null;
  }

  Widget _buildSyncIndicator(SyncStatus status) {
    switch (status) {
      case SyncStatus.pending:
        return const Padding(
          padding: EdgeInsets.all(8),
          child: Icon(
            Icons.cloud_upload_outlined,
            color: Colors.orange,
            size: 20,
          ),
        );
      case SyncStatus.syncing:
        return const Padding(
          padding: EdgeInsets.all(8),
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.blue,
            ),
          ),
        );
      case SyncStatus.synced:
        return const Padding(
          padding: EdgeInsets.all(8),
          child: Icon(Icons.cloud_done, color: Colors.green, size: 20),
        );
      case SyncStatus.queued:
        return const Padding(
          padding: EdgeInsets.all(8),
          child: Icon(Icons.cloud_off, color: Colors.grey, size: 20),
        );
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildSectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
      ),
    );
  }

  /// سؤال قرار النقل: لا اختيار افتراضي، والتأكيد معطّل
  /// حتى يختار المستخدم استمرار التعديل أو إيقافه.
  Future<TransferDecision?> _askTransferDecision({
    required String oldRoom,
    required String newRoom,
    required int adjustments,
  }) async {
    // تذكير بآخر اختيار فقط — لا افتراضي صامت، والقرار صريح.
    final lastDecision = await TransferDecisionReminderStore.loadLastDecision();
    if (!mounted) return null;
    TransferDecision? choice;
    final result = await showDialog<TransferDecision>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('نقل الغرفة وتعديلات السعر'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'من $oldRoom إلى $newRoom — ليالي ما قبل النقل '
                'تُجمّد بسعر الغرفة القديمة وتعديلاتها، '
                'والمدفوعات التاريخية تبقى منسوبة لغرفتها.',
              ),
              const SizedBox(height: 8),
              Text(
                'توجد $adjustments تعديلات سعر نشطة — ماذا يحدث لها؟',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              if (lastDecision != null) ...[
                const SizedBox(height: 4),
                Text(
                  'تذكير: آخر مرة اخترت '
                  '${lastDecision == TransferDecision.continueAdjustments ? 'استمرار التعديل' : 'إيقاف التعديل'}'
                  ' — اختر صراحة لهذا النقل.',
                ),
              ],
              RadioListTile<TransferDecision>(
                value: TransferDecision.continueAdjustments,
                // ignore: deprecated_member_use
                groupValue: choice,
                // ignore: deprecated_member_use
                onChanged: (value) => setDialogState(() => choice = value),
                title: const Text('استمرار التعديل على الغرفة الجديدة'),
                subtitle: const Text(
                  'تُغلق فترة القديمة عند أمس وتُفتح فترة جديدة '
                  'من يوم النقل',
                ),
                contentPadding: EdgeInsets.zero,
                dense: true,
              ),
              RadioListTile<TransferDecision>(
                value: TransferDecision.stopAdjustments,
                // ignore: deprecated_member_use
                groupValue: choice,
                // ignore: deprecated_member_use
                onChanged: (value) => setDialogState(() => choice = value),
                title: const Text('إيقاف التعديل عند النقل'),
                subtitle: const Text('تبدأ الغرفة الجديدة بسعرها النظيف'),
                contentPadding: EdgeInsets.zero,
                dense: true,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: choice == null
                  ? null
                  : () => Navigator.pop(context, choice),
              child: const Text('تأكيد النقل'),
            ),
          ],
        ),
      ),
    );
    if (result != null) {
      await TransferDecisionReminderStore.remember(result);
    }
    return result;
  }

  Future<void> _pickDate(
    TextEditingController controller, {
    bool onlyDate = false,
  }) async {
    final initial = _parseDateTime(controller.text) ?? HotelTimezone.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (date == null) {
      return;
    }
    if (onlyDate) {
      controller.text = _formatDateTime(
        DateTime(date.year, date.month, date.day),
      ).substring(0, 10);
      return;
    }
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null) {
      return;
    }
    final selected = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    setState(() {
      if (controller == _checkin) _checkinTouched = true;
      controller.text = _formatDateTime(selected);
    });
    if (controller == _checkout || controller == _checkin) {
      _recalculateExpectedNights();
    }
  }

  void _recalculateExpectedNights() {
    final checkinDt = _parseDateTime(_checkin.text.trim());
    if (checkinDt == null) {
      return;
    }
    final checkoutDt = _parseDateTime(_checkout.text.trim());

    // استخدام الوقت الحالي كمرجع للمغادرة إذا لم يتم تحديد موعد خروج مخطط له
    // لضمان تطبيق قاعدة الساعة 14:00 بشكل ديناميكي
    final effectiveCheckout = checkoutDt ?? HotelTimezone.now();

    final nights = Time.nightsWithCutoff(
      checkinDt,
      checkout: effectiveCheckout,
    );

    setState(() {
      _expectedNights.text = nights.toString();
    });
  }

  Widget _buildRoomSelector(AsyncValue<List<Room>> roomsAsync) {
    final roomTextStyle = TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.bold,
      color: Theme.of(context).textTheme.bodyMedium?.color ?? Colors.black87,
    );
    return roomsAsync.when(
      loading: () => const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(),
      ),
      error: (err, stack) => TextFormField(
        controller: _roomNumber,
        readOnly: true,
        style: roomTextStyle,
        decoration: const InputDecoration(
          labelText: 'رقم الغرفة *',
          helperText: 'تعذر تحميل قائمة الغرف، أدخل الرقم يدوياً',
        ),
        validator: _req,
      ),
      data: (rooms) {
        final availableRooms =
            rooms
                .where((room) => StatusUtils.isRoomAvailable(room.status))
                .toList()
              ..sort((a, b) => a.roomNumber.compareTo(b.roomNumber));

        final currentValue = _roomNumber.text.trim();
        if (!_roomInitialized &&
            widget.existing == null &&
            availableRooms.isNotEmpty) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              setState(() {
                _roomNumber.text = availableRooms.first.roomNumber;
                _roomInitialized = true;
              });
            }
          });
        } else if (!_roomInitialized && widget.existing != null) {
          _roomInitialized = true;
        }

        final items = <DropdownMenuItem<String>>[];
        if (currentValue.isNotEmpty &&
            !availableRooms.any((room) => room.roomNumber == currentValue)) {
          items.add(
            DropdownMenuItem(
              value: currentValue,
              child: Text('$currentValue (الحالي)', style: roomTextStyle),
            ),
          );
        }
        items.addAll(
          availableRooms.map(
            (room) => DropdownMenuItem(
              value: room.roomNumber,
              child: Text(
                '${room.roomNumber} • ${room.type}',
                style: roomTextStyle,
              ),
            ),
          ),
        );

        if (items.isEmpty) {
          return TextFormField(
            controller: _roomNumber,
            readOnly: widget.existing == null,
            style: roomTextStyle,
            decoration: const InputDecoration(
              labelText: 'رقم الغرفة *',
              helperText: 'لا توجد غرف شاغرة متاحة حالياً',
            ),
            validator: _req,
          );
        }

        return DropdownButtonFormField<String>(
          initialValue: currentValue.isNotEmpty ? currentValue : null,
          items: items,
          style: roomTextStyle,
          onChanged: (value) {
            setState(() {
              _roomNumber.text = value ?? '';
            });
          },
          decoration: const InputDecoration(labelText: 'رقم الغرفة *'),
          validator: (value) =>
              value == null || value.trim().isEmpty ? 'مطلوب' : null,
        );
      },
    );
  }

  Future<void> _refreshRoomOccupancy({
    required RoomsRepository roomsRepo,
    required CentralSyncCoordinator centralSyncCoordinator,
  }) async {
    try {
      // استخدام المستودع الموحد لتحديث حالة الغرف بناءً على الحجوزات النشطة
      await roomsRepo.refreshAllRoomOccupancy();

      // إشعار أنظمة المزامنة والنسخ الاحتياطي بالتغييرات (method واحد موحد)
      await centralSyncCoordinator.notifyTableChange(
        table: 'rooms',
        operation: 'batch_update_status',
      );
    } catch (e) {
      dlog(() => 'Error refreshing room occupancy: $e');
    }
  }

  DateTime? _parseDateTime(String value) {
    if (value.isEmpty) {
      return null;
    }
    final normalized = value.contains('T') ? value : value.replaceAll(' ', 'T');
    final withSeconds = normalized.length == 16 ? '$normalized:00' : normalized;
    try {
      return DateTime.parse(withSeconds);
    } catch (_) {
      return null;
    }
  }

  String _formatDateTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$y-$m-$d $h:$min:$s';
  }

  String _normalizePhone(String value) {
    final digitsOnly = value.replaceAll(RegExp('[^0-9]'), '');
    if (digitsOnly.isEmpty) {
      return value.trim();
    }
    var normalized = digitsOnly;
    if (normalized.startsWith('00') && normalized.length > 2) {
      normalized = normalized.substring(2);
    }
    if (normalized.startsWith('0') && normalized.length == 10) {
      normalized = normalized.substring(1);
    }
    if (normalized.startsWith('967')) {
      return normalized;
    }
    return '967$normalized';
  }

  String? _optionalText(String text) =>
      text.trim().isEmpty ? null : text.trim();
  String? _req(String? v) => (v == null || v.trim().isEmpty) ? 'مطلوب' : null;

  // ignore: unused_element
  void _showDiscardDialog(BuildContext context) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            title: const Text('تأكيد'),
            content: const Text('هل تريد المغادرة بدون حفظ التغييرات؟'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('لا'),
              ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(ctx);
                  unawaited(syncNow());
                  if (mounted) {
                    Navigator.pop(context);
                  }
                },
                child: const Text('نعم'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
