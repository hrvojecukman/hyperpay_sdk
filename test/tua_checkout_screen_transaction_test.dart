import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperpay_sdk/tua_checkout.dart';

const _channel = MethodChannel('com.hyperpay.sdk/channel');

/// Records every backend call, in order, in [log].
class _FakeBackend implements TuaCheckoutBackend {
  final log = <String>[];

  /// Statuses `getPayment` answers after the screen's first (load) read.
  List<String> statuses = ['succeeded'];
  int _gets = 0;

  /// What `paymentSubmitted` does after logging: `null` returns at once.
  Future<void> Function()? submittedBehaviour;

  @override
  Future<TuaCheckout> createCheckout({required String idempotencyKey}) async {
    log.add('create');
    return const TuaCheckout(
      checkoutId: 'chk-main',
      brands: ['VISA', 'MASTER'],
      amexCheckoutId: 'chk-amex',
      paymentId: 'pay-1',
      amount: 10,
      currency: 'JOD',
    );
  }

  /// What the post-error check (`withTransaction`) answers; `'none'` keeps
  /// the form open as before 2.9.0.
  String? transaction = 'none';
  bool throwOnTransactionRead = false;

  @override
  Future<TuaPayment> getPayment(
    String paymentId, {
    String? locale,
    bool withTransaction = false,
  }) async {
    if (withTransaction) {
      log.add('get tx');
      if (throwOnTransactionRead) {
        throw TuaBackendException(503, 'unavailable');
      }
      return TuaPayment(
        paymentId: paymentId,
        status: 'processing',
        hyperpayTransaction: transaction,
      );
    }
    // The first read is the screen's load (program lines), always open.
    final status = _gets++ == 0
        ? 'pending'
        : statuses[(_gets - 2).clamp(0, statuses.length - 1)];
    log.add('get $status');
    return TuaPayment(paymentId: paymentId, status: status);
  }

  @override
  Future<TuaCheckout> retryPayment(String paymentId) async =>
      throw UnimplementedError();

  @override
  Future<void> cancelPayment(String paymentId) async =>
      log.add('cancel $paymentId');

  @override
  Future<void> paymentSubmitted(
    String paymentId, {
    required String checkoutId,
    String? brand,
  }) async {
    log.add('submitted $paymentId $checkoutId $brand');
    final behaviour = submittedBehaviour;
    if (behaviour != null) await behaviour();
  }
}

/// CR-02 (contracts/plugin-tua-backend-2.9.md §2–3): after an SDK error with an
/// open payment, the screen asks whether HyperPay holds a transaction. Only
/// `none` keeps the card form (same checkout); anything else closes the screen
/// with a non-paid result so the app shows the payment's result.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late _FakeBackend backend;
  late List<MethodCall> sdkCalls;
  TuaCheckoutResult? result;

  setUp(() {
    backend = _FakeBackend();
    sdkCalls = [];
    result = null;
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  /// Mocks the native SDK: card validation passes; each `payCustomUI` call
  /// answers the next of [payAnswers] (the last one repeats).
  void mockSdk(List<Map<String, Object?>> payAnswers) {
    var pays = 0;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      sdkCalls.add(call);
      switch (call.method) {
        case 'validateCard':
          return {'numberValid': true, 'holderValid': true};
        case 'payCustomUI':
          return payAnswers[(pays++).clamp(0, payAnswers.length - 1)];
      }
      return null;
    });
  }

  Future<void> openScreen(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await TuaCheckoutScreen.open(
                context,
                backend: backend,
                shopperResultUrl: 'test.scheme',
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    backend.log.clear(); // drop the load's create + read
  }

  Future<void> payWithCard(
    WidgetTester tester, {
    String number = '4111111111111111',
    String cvv = '123',
  }) async {
    await tester.enterText(
      find.widgetWithText(TextField, '0000 0000 0000 0000'),
      number,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'As printed on the card'),
      'Test Donor',
    );
    await tester.enterText(find.widgetWithText(TextField, 'MM / YY'), '1240');
    await tester.enterText(
      find.widgetWithText(TextField, number.length == 15 ? '1234' : '123'),
      cvv,
    );
    await tester.pump();
    final pay = find.text('Donate 10.00 JOD');
    await tester.ensureVisible(pay);
    await tester.tap(pay);
    // Covers the session's 2 s polls and the 1.6 s "paid" pause.
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
  }

  const sdkError = {
    'isSuccess': false,
    'isCanceled': false,
    'transactionType': 'sync',
    'errorCode': 'NETWORK',
    'errorMessage': 'Connection lost',
  };
  const sdkSuccess = {
    'isSuccess': true,
    'isCanceled': false,
    'transactionType': 'sync',
  };
  const failedCopy =
      'The payment didn\'t go through. Check the card details or try another card.';

  Future<void> tapPay(WidgetTester tester) async {
    final pay = find.text('Donate 10.00 JOD');
    await tester.ensureVisible(pay);
    await tester.tap(pay);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
  }

  List<String> checkoutIdsPaid() => [
    for (final c in sdkCalls.where((c) => c.method == 'payCustomUI'))
      (c.arguments as Map)['checkoutId'] as String,
  ];

  testWidgets('none: the form stays with "payment failed", then paying again '
      'uses the same checkout', (tester) async {
    mockSdk([sdkError, sdkSuccess]);
    backend
      ..statuses = ['processing', 'succeeded']
      ..transaction = 'none';
    await openScreen(tester);
    await payWithCard(tester);

    expect(backend.log, contains('get tx'));
    expect(result, isNull); // still on the card form
    expect(find.text(failedCopy), findsOneWidget);

    await tapPay(tester);

    expect(result?.isPaid, isTrue);
    expect(checkoutIdsPaid(), ['chk-main', 'chk-main']);
    expect(backend.log.where((e) => e == 'create'), isEmpty);
  });

  for (final answer in [
    'in_flight',
    'done',
    'unknown',
    null,
    'something_new',
  ]) {
    testWidgets('$answer: the screen closes with a non-paid result', (
      tester,
    ) async {
      mockSdk([sdkError]);
      backend
        ..statuses = ['processing']
        ..transaction = answer;
      await openScreen(tester);
      await payWithCard(tester);

      expect(backend.log, contains('get tx'));
      expect(result, isNotNull);
      expect(result!.isPaid, isFalse);
      expect(result!.awaitResult, isTrue);
      expect(result!.paymentId, 'pay-1');
      expect(find.text('Donate 10.00 JOD'), findsNothing); // popped
    });
  }

  testWidgets('a failed transaction read also closes the screen', (
    tester,
  ) async {
    mockSdk([sdkError]);
    backend
      ..statuses = ['processing']
      ..throwOnTransactionRead = true;
    await openScreen(tester);
    await payWithCard(tester);

    expect(result?.awaitResult, isTrue);
    expect(result?.isPaid, isFalse);
    expect(result?.paymentId, 'pay-1');
  });

  testWidgets('a successful payment never asks for the transaction state', (
    tester,
  ) async {
    mockSdk([sdkSuccess]);
    backend.statuses = ['succeeded'];
    await openScreen(tester);
    await payWithCard(tester);

    expect(result?.isPaid, isTrue);
    expect(backend.log, isNot(contains('get tx')));
  });
}
