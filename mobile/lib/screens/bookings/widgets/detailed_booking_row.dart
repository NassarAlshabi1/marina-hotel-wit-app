import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../services/local_db.dart';
import '../../../utils/status_utils.dart';

/// صف الحجز في الوضع التفصيلي (غير المضغوط).
///
/// استُخرج من `_BookingRow.build` لتقليل عدد الفروع فيه: كل الفروع البصرية
/// محصورة هنا، والقيم المشتقة تُحسب مرة واحدة وتُمرَّر جاهزة عبر
/// [_BookingRowData] كي يبقى للمكوّن مسار عرض واحد واضح.
class DetailedBookingRow extends StatelessWidget {
  const DetailedBookingRow({super.key, required this.data});

  final BookingRowData data;

  @override
  Widget build(BuildContext context) {
    final booking = data.booking;
    return InkWell(
      onTap: data.onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Color(0xFFE0E0E0))),
        ),
        child: Row(
          children: [
            _indexCell(),
            _guestCell(),
            _centered(Text(booking.roomNumber, style: data.baseTextStyle)),
            _centered(
              Text(
                data.currencyFmt.format(data.pricePerNight),
                style: data.baseTextStyle,
              ),
            ),
            _datesCell(),
            _centered(Text(data.nightsLabel, style: data.baseTextStyle)),
            _centered(
              Text(
                data.currencyFmt.format(data.paid),
                style: data.baseTextStyle,
              ),
            ),
            _centered(
              Text(
                data.currencyFmt.format(data.remaining),
                style: data.baseTextStyle,
              ),
            ),
            _centered(_paymentStatusChip()),
            _centered(
              BookingStatusChip(
                status: booking.status,
                baseTextStyle: data.baseTextStyle,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// خلية عرض موحّدة بعرض متساوٍ ومحتوى موسّط.
  Widget _centered(Widget child) => Expanded(child: Center(child: child));

  Widget _indexCell() {
    return SizedBox(
      width: 40,
      child: Text(
        data.index.toString(),
        textAlign: TextAlign.center,
        style: data.baseTextStyle,
      ),
    );
  }

  Widget _guestCell() {
    final booking = data.booking;
    return Expanded(
      flex: 2,
      child: Align(
        alignment: Alignment.centerRight,
        child: Tooltip(
          message: data.guestTooltip,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                booking.guestName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: data.boldTextStyle.copyWith(fontSize: 16),
              ),
              if (booking.guestPhone.isNotEmpty)
                Text(booking.guestPhone, style: data.smallTextStyle),
              const SizedBox(height: 2),
              Text(
                booking.guestIdNumber.isEmpty
                    ? booking.guestIdType
                    : '${booking.guestIdType} • ${booking.guestIdNumber}',
                style: data.smallTextStyle,
              ),
              if (booking.guestNationality.isNotEmpty)
                Text(booking.guestNationality, style: data.smallTextStyle),
            ],
          ),
        ),
      ),
    );
  }

  Widget _datesCell() {
    return Expanded(
      flex: 2,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              formatBookingDate(data.booking.checkinDate),
              style: data.baseTextStyle,
            ),
            if (data.plannedText != null)
              Text('حتى ${data.plannedText}', style: data.smallTextStyle),
            if (data.actualText != null)
              Text('خروج فعلي ${data.actualText}', style: data.smallTextStyle),
          ],
        ),
      ),
    );
  }

  Widget _paymentStatusChip() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: data.statusColor.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: data.statusColor),
      ),
      child: Text(
        data.statusText,
        style: data.baseTextStyle.copyWith(
          fontWeight: FontWeight.bold,
          fontSize: 12,
        ),
      ),
    );
  }
}

/// شارة حالة الحجز (مؤقت/محجوزة/مكتمل/ملغي).
class BookingStatusChip extends StatelessWidget {
  const BookingStatusChip({
    super.key,
    required this.status,
    required this.baseTextStyle,
  });

  final String status;
  final TextStyle baseTextStyle;

  @override
  Widget build(BuildContext context) {
    final appearance = _resolve(status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: appearance.background,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Text(
        appearance.label,
        style: baseTextStyle.copyWith(
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }

  /// تحديد خلفية الشارة ونصها من حالة الحجز.
  static _StatusAppearance _resolve(String status) {
    if (StatusUtils.isProvisional(status)) {
      return _StatusAppearance(Colors.orange.shade100, 'مؤقت');
    }
    if (StatusUtils.isActiveBooking(status)) {
      return _StatusAppearance(Colors.green.shade100, 'محجوزة');
    }
    switch (status.toLowerCase()) {
      case 'completed':
      case 'مكتمل':
        return _StatusAppearance(Colors.blue.shade100, 'مكتمل');
      case 'cancelled':
      case 'ملغي':
        return _StatusAppearance(Colors.red.shade100, 'ملغي');
      default:
        return _StatusAppearance(Colors.grey.shade100, status);
    }
  }
}

/// خلفية شارة الحالة ونصها.
class _StatusAppearance {
  const _StatusAppearance(this.background, this.label);

  final Color background;
  final String label;
}

/// تنسيق تاريخ الحجز بصيغة dd/MM/yyyy مع رجوع آمن للنص الأصلي.
String formatBookingDate(String rawDate) {
  try {
    final parsedDate = DateTime.parse(rawDate);
    return '${parsedDate.day.toString().padLeft(2, '0')}/'
        '${parsedDate.month.toString().padLeft(2, '0')}/${parsedDate.year}';
  } catch (_) {
    return rawDate;
  }
}

/// كل القيم المشتقة لعرض صف حجز — تُحسب مرة واحدة خارج `build`.
class BookingRowData {
  const BookingRowData({
    required this.booking,
    required this.index,
    required this.baseTextStyle,
    required this.smallTextStyle,
    required this.boldTextStyle,
    required this.nightsLabel,
    required this.plannedText,
    required this.actualText,
    required this.guestTooltip,
    required this.remaining,
    required this.statusColor,
    required this.statusText,
    required this.paid,
    required this.currencyFmt,
    required this.pricePerNight,
    required this.onTap,
  });

  /// يبني القيم المشتقة من بيانات الحجز والدفعات وموضع الصف.
  factory BookingRowData.build({
    required BuildContext context,
    required Booking booking,
    required int index,
    required int expectedNights,
    required int actualNights,
    required double pricePerNight,
    required double totalAmount,
    required NumberFormat currencyFmt,
    required DateTime? plannedCheckout,
    required DateTime? actualCheckout,
    required double paid,
    required VoidCallback onTap,
  }) {
    final baseTextStyle = TextStyle(
      color: Theme.of(context).textTheme.bodyMedium?.color ?? Colors.black,
    );
    // ✅ لا قصّ للرصيد: المتبقي السالب رصيد دائن للنزيل ويجب أن يظهر كما هو
    // (اتساقاً مع شاشة الدفع وشاشة المغادرة والاشتقاق — نفس الثابت المالي).
    final remaining = totalAmount - paid;
    final hasGuestCredit = remaining < -0.005;

    return BookingRowData(
      booking: booking,
      index: index,
      baseTextStyle: baseTextStyle,
      smallTextStyle: baseTextStyle.copyWith(fontSize: 12),
      boldTextStyle: baseTextStyle.copyWith(fontWeight: FontWeight.w600),
      nightsLabel: actualNights == expectedNights
          ? expectedNights.toString()
          : '$expectedNights ($actualNights فعلي)',
      plannedText: plannedCheckout == null
          ? null
          : formatBookingDate(plannedCheckout.toIso8601String()),
      actualText: actualCheckout == null
          ? null
          : formatBookingDate(actualCheckout.toIso8601String()),
      guestTooltip: _guestTooltip(booking),
      remaining: remaining,
      statusColor: _statusColor(
        hasGuestCredit: hasGuestCredit,
        remaining: remaining,
        paid: paid,
      ),
      statusText: _statusText(
        hasGuestCredit: hasGuestCredit,
        remaining: remaining,
        paid: paid,
      ),
      paid: paid,
      currencyFmt: currencyFmt,
      pricePerNight: pricePerNight,
      onTap: onTap,
    );
  }

  final Booking booking;
  final int index;
  final TextStyle baseTextStyle;
  final TextStyle smallTextStyle;
  final TextStyle boldTextStyle;
  final String nightsLabel;
  final String? plannedText;
  final String? actualText;
  final String guestTooltip;
  final double remaining;
  final Color statusColor;
  final String statusText;
  final double paid;
  final NumberFormat currencyFmt;
  final double pricePerNight;
  final VoidCallback onTap;

  /// لون شارة حالة السداد.
  static Color _statusColor({
    required bool hasGuestCredit,
    required double remaining,
    required double paid,
  }) {
    if (hasGuestCredit) {
      return Colors.orange;
    }
    if (remaining <= 0.0) {
      return Colors.green;
    }
    return paid > 0 ? Colors.orange : Colors.red;
  }

  /// نص شارة حالة السداد.
  static String _statusText({
    required bool hasGuestCredit,
    required double remaining,
    required double paid,
  }) {
    if (hasGuestCredit) {
      return 'دائن';
    }
    if (remaining <= 0.0) {
      return 'مسددة';
    }
    return paid > 0 ? 'جزئياً' : 'غير مسددة';
  }

  /// نص التلميح المفصّل لبيانات النزيل.
  static String _guestTooltip(Booking booking) {
    final lines = <String>[
      'الاسم: ${booking.guestName}',
      if (booking.guestPhone.isNotEmpty) 'الهاتف: ${booking.guestPhone}',
      if (booking.guestIdNumber.isNotEmpty)
        'الهوية: ${booking.guestIdType} ${booking.guestIdNumber}',
      if (booking.guestNationality.isNotEmpty)
        'الجنسية: ${booking.guestNationality}',
      if (booking.guestEmail != null && booking.guestEmail!.isNotEmpty)
        'البريد: ${booking.guestEmail}',
      if (booking.guestAddress != null && booking.guestAddress!.isNotEmpty)
        'العنوان: ${booking.guestAddress}',
    ];
    return lines.join('\n');
  }
}
