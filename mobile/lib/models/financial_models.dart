/// مبلغ وارد غير منتهٍ (NaN/Infinity) صفر لا انهيار toInt.
int _finiteInt(Object? value) =>
    value is num && value.isFinite ? value.toInt() : 0;

class AppliedAdjustment {
  const AppliedAdjustment({
    required this.uuid,
    required this.type,
    required this.amount,
    this.reason,
    this.appliedBy,
  });

  factory AppliedAdjustment.fromJson(Map<String, dynamic> json) {
    return AppliedAdjustment(
      uuid: (json['uuid'] as String?) ?? '',
      type: (json['type'] as String?) ?? '',
      amount: _finiteInt(json['amount']),
      reason: json['reason'] as String?,
      appliedBy: json['appliedBy'] as String?,
    );
  }
  final String uuid;
  final String type;
  final int amount;
  final String? reason;
  final String? appliedBy;

  Map<String, dynamic> toJson() => {
    'uuid': uuid,
    'type': type,
    'amount': amount,
    'reason': reason,
    'appliedBy': appliedBy,
  };
}

class NightlyBreakdown {
  const NightlyBreakdown({
    required this.hotelDayKey,
    required this.nightStart,
    required this.nightEnd,
    required this.baseRate,
    required this.adjustmentAmount,
    required this.finalRate,
    required this.appliedAdjustments,
    this.baseKnown = true,
  });

  factory NightlyBreakdown.fromJson(Map<String, dynamic> json) {
    return NightlyBreakdown(
      hotelDayKey: (json['hotelDayKey'] as String?) ?? '',
      nightStart: _parseDateTime(json['nightStart']),
      nightEnd: _parseDateTime(json['nightEnd']),
      baseRate: _finiteInt(json['baseRate']),
      adjustmentAmount: _finiteInt(json['adjustmentAmount']),
      finalRate: _finiteInt(json['finalRate']),
      appliedAdjustments:
          (json['appliedAdjustments'] as List<dynamic>?)
              ?.map(
                (e) => AppliedAdjustment.fromJson(
                  Map<String, dynamic>.from(e as Map),
                ),
              )
              .toList() ??
          [],
    );
  }
  final String hotelDayKey;
  final DateTime nightStart;
  final DateTime nightEnd;
  final int baseRate;
  final int adjustmentAmount;
  final int finalRate;
  final List<AppliedAdjustment> appliedAdjustments;

  /// أساس مخزن معروف؛ false = ليلة ماضية بلا أساس مخزن فلا
  /// تُقدَّم بسعر الغرفة الحالية كحقيقة.
  final bool baseKnown;

  Map<String, dynamic> toJson() => {
    'hotelDayKey': hotelDayKey,
    'nightStart': nightStart.toIso8601String(),
    'nightEnd': nightEnd.toIso8601String(),
    'baseRate': baseRate,
    'adjustmentAmount': adjustmentAmount,
    'finalRate': finalRate,
    'appliedAdjustments': appliedAdjustments.map((a) => a.toJson()).toList(),
  };
}

class FinancialSummary {
  const FinancialSummary({
    required this.subtotal,
    required this.totalAdjustments,
    required this.totalDue,
    required this.totalPaid,
    required this.remainingBalance,
    required this.totalNights,
    required this.isFullyPaid,
    this.excessDiscount = 0,
  });

  factory FinancialSummary.fromJson(Map<String, dynamic> json) {
    return FinancialSummary(
      subtotal: _finiteInt(json['subtotal']),
      totalAdjustments: _finiteInt(json['totalAdjustments']),
      totalDue: _finiteInt(json['totalDue']),
      totalPaid: _finiteInt(json['totalPaid']),
      remainingBalance: _finiteInt(json['remainingBalance']),
      totalNights: _finiteInt(json['totalNights']),
      isFullyPaid: (json['isFullyPaid'] as bool?) ?? false,
      excessDiscount: _finiteInt(json['excessDiscount']),
    );
  }
  final int subtotal;
  final int totalAdjustments;
  final int totalDue;
  final int totalPaid;
  final int remainingBalance;
  final int totalNights;
  final bool isFullyPaid;

  /// فائض خصم لا يقاصّ مستحقاً قائماً: مرئي محفوظ، لا نقدي
  /// بلا مدفوع.
  final int excessDiscount;

  Map<String, dynamic> toJson() => {
    'subtotal': subtotal,
    'totalAdjustments': totalAdjustments,
    'totalDue': totalDue,
    'totalPaid': totalPaid,
    'remainingBalance': remainingBalance,
    'totalNights': totalNights,
    'isFullyPaid': isFullyPaid,
    'excessDiscount': excessDiscount,
  };
}

/// مساعد لتحليل التواريخ من JSON (يدعم String و DateTime)
DateTime _parseDateTime(dynamic value) {
  if (value == null) {
    return DateTime(1970);
  }
  if (value is DateTime) {
    return value;
  }
  if (value is String) {
    try {
      return DateTime.parse(value);
    } catch (_) {
      return DateTime(1970);
    }
  }
  return DateTime(1970);
}
