// زر «إنشاء دين» من متبقٍ موجب في تبويب إجراءات شاشة الدفع
// ببوابة debts.create — نفس بوابة المستودع (insertFromRemaining)
// ومطابقة Kotlin BookingPaymentTabs (hasRemainingBalance &&
// canCreateDebt): إخفاء كامل لغير المخوّل، لا زر معطّل يصل إلى
// حوار التأكيد ثم يصطدم برفض المستودع.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:marina_hotel_mobile/models/payment_models.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/screens/payments/widgets/actions_tab.dart';
import 'package:marina_hotel_mobile/services/local_db.dart' as db;

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(AuthUser user) : super(restoreSessionOnCreate: false) {
    state = AuthState(isAuthenticated: true, currentUser: user);
  }
}

const _booking = db.Booking(
  localUuid: 'booking-debt-gate',
  createdAt: 0,
  updatedAt: 0,
  lastModified: 0,
  createdAtEpoch: 0,
  lastModifiedEpoch: 0,
  version: 1,
  origin: 'test',
  vectorClock: '{}',
  deviceId: 'test',
  syncTimestamp: 0,
  id: 1,
  roomNumber: '101',
  guestName: 'نزيل الاختبار',
  guestPhone: '',
  guestIdType: '',
  guestIdNumber: '',
  guestNationality: '',
  checkinDate: '2026-12-25',
  checkoutDate: '2026-12-27',
  status: 'checked_in',
  discount: 0,
  discountType: 'fixed',
  expectedNights: 2,
  calculatedNights: 2,
  totalNightsCached: 2,
  isOverdue: false,
  needsCheckoutReview: false,
  totalDueCached: 50000,
  totalPaidCached: 35000,
  remainingBalanceCached: 15000,
  isFullyPaid: false,
);

Future<void> _pumpActionsTab(
  WidgetTester tester,
  AuthUser user, {
  required VoidCallback onCreateDebt,
}) async {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [authProvider.overrideWith((ref) => _FakeAuthNotifier(user))],
      child: MaterialApp(
        home: Scaffold(
          body: ActionsTab(
            summary: BookingPaymentSummary(
              bookingId: _booking.localUuid,
              totalAmount: 50000,
              paidAmount: 35000,
              remainingAmount: 15000,
              payments: const [],
              overallStatus: PaymentStatus.pending,
            ),
            booking: _booking,
            nights: const [],
            currencyFmt: NumberFormat.decimalPattern('en'),
            debtAmount: 0,
            unsettledDebts: const [],
            onGenerateInvoice: () {},
            onShowPaymentHistory: () {},
            onShowCheckoutConfirmation: (_, _, _) {},
            onShowEarlyCheckout: (_) {},
            onShowCancelTodayPayment: (_) {},
            onSendAccountStatement: (_) {},
            onCreateDebtFromRemaining: (_, _) => onCreateDebt(),
            onShowDiscountDialog: (_, _) {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('يُخفى زر إنشاء الدين بلا debts.create رغم متبقٍ موجب', (
    tester,
  ) async {
    var createTaps = 0;
    await _pumpActionsTab(
      tester,
      const AuthUser(
        id: 2,
        username: 'employee',
        fullName: 'موظف',
        userType: 'employee',
        // دخول المدفوعات وحده لا يمنح إنشاء دين.
        permissions: ['payments.create'],
      ),
      onCreateDebt: () => createTaps++,
    );

    // المتبقي ظاهر، والزر مخفي كلياً.
    expect(find.textContaining('متبقي'), findsOneWidget);
    expect(find.text('إنشاء دين'), findsNothing);
    expect(createTaps, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('يظهر زر إنشاء الدين بصاحب debts.create ويستدعي الإجراء', (
    tester,
  ) async {
    var createTaps = 0;
    await _pumpActionsTab(
      tester,
      const AuthUser(
        id: 3,
        username: 'collector',
        fullName: 'محصّل',
        userType: 'employee',
        permissions: ['payments.create', 'debts.create'],
      ),
      onCreateDebt: () => createTaps++,
    );

    expect(find.text('إنشاء دين'), findsOneWidget);
    await tester.tap(find.text('إنشاء دين'));
    await tester.pump();
    expect(createTaps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('يظهر زر إنشاء الدين للمدير/الأدمن الكامل ولو بلا مفاتيح', (
    tester,
  ) async {
    await _pumpActionsTab(
      tester,
      const AuthUser(
        id: 1,
        username: 'admin',
        fullName: 'المدير',
        userType: 'admin',
      ),
      onCreateDebt: () {},
    );

    expect(find.text('إنشاء دين'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
