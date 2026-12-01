import 'dart:async';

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

/// CR-01 (contracts/plugin-tua-backend.md §4): the screen reports
/// `paymentSubmitted` once per non-cancelled SDK return, before it confirms the
/// payment with the backend, and never lets the report change the flow.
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

  /// Mocks the native SDK: card validation passes; `payCustomUI` answers
  /// [payAnswer] (null = the platform returned nothing, i.e. cancelled).
  void mockSdk(Map<String, Object?>? payAnswer) {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      sdkCalls.add(call);
      switch (call.method) {
        case 'validateCard':
          return {'numberValid': true, 'holderValid': true};
        case 'payCustomUI':
          return payAnswer;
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

  int firstGet() => backend.log.indexWhere((e) => e.startsWith('get '));

  testWidgets('(a) SDK success: submitted once, main checkout, before the '
      'status read', (tester) async {
    mockSdk({
      'isSuccess': true,
      'isCanceled': false,
      'transactionType': 'sync',
    });
    await openScreen(tester);
    await payWithCard(tester);

    final submitted = backend.log.where((e) => e.startsWith('submitted'));
    expect(submitted, ['submitted pay-1 chk-main VISA']);
    expect(
      backend.log.indexOf('submitted pay-1 chk-main VISA'),
      lessThan(firstGet()),
    );
    expect(result?.isPaid, isTrue);
  });

  testWidgets('(b) an Amex card reports the AMEX checkout', (tester) async {
    mockSdk({
      'isSuccess': true,
      'isCanceled': false,
      'transactionType': 'sync',
    });
    await openScreen(tester);
    await payWithCard(tester, number: '378282246310005', cvv: '1234');

    expect(backend.log.where((e) => e.startsWith('submitted')), [
      'submitted pay-1 chk-amex AMEX',
    ]);
    final pay = sdkCalls.singleWhere((c) => c.method == 'payCustomUI');
    expect((pay.arguments as Map)['checkoutId'], 'chk-amex');
  });

  testWidgets('(c) async (3-D Secure): submitted before the status polls', (
    tester,
  ) async {
    mockSdk({
      'isSuccess': true,
      'isCanceled': false,
      'transactionType': 'async',
    });
    backend.statuses = ['processing', 'processing', 'succeeded'];
    await openScreen(tester);
    await payWithCard(tester);

    expect(backend.log.first, 'submitted pay-1 chk-main VISA');
    expect(backend.log.where((e) => e.startsWith('submitted')), hasLength(1));
    expect(firstGet(), 1);
  });

  testWidgets('(d) SDK error: submitted once, the form stays open', (
    tester,
  ) async {
    mockSdk({
      'isSuccess': false,
      'isCanceled': false,
      'errorCode': 'DECLINED',
      'errorMessage': 'Declined',
    });
    backend.statuses = ['pending'];
    await openScreen(tester);
    await payWithCard(tester);

    expect(backend.log.where((e) => e.startsWith('submitted')), [
      'submitted pay-1 chk-main VISA',
    ]);
    expect(result, isNull); // still on the card form
    expect(find.text('Donate 10.00 JOD'), findsOneWidget);
  });

  testWidgets('(e) a cancelled SDK return never reports submitted', (
    tester,
  ) async {
    mockSdk({'isSuccess': false, 'isCanceled': true});
    await openScreen(tester);
    await payWithCard(tester);

    expect(backend.log.where((e) => e.startsWith('submitted')), isEmpty);
    expect(firstGet(), -1); // nothing to confirm
  });

  testWidgets('(f) a throwing paymentSubmitted changes nothing', (
    tester,
  ) async {
    mockSdk({
      'isSuccess': true,
      'isCanceled': false,
      'transactionType': 'sync',
    });
    backend.submittedBehaviour = () async => throw Exception('offline');
    await openScreen(tester);
    await payWithCard(tester);

    expect(firstGet(), greaterThan(0));
    expect(result?.isPaid, isTrue);
  });

  testWidgets('(f) a never-completing paymentSubmitted is not awaited', (
    tester,
  ) async {
    mockSdk({
      'isSuccess': true,
      'isCanceled': false,
      'transactionType': 'sync',
    });
    final never = Completer<void>();
    backend.submittedBehaviour = () => never.future;
    await openScreen(tester);
    await payWithCard(tester);

    expect(firstGet(), greaterThan(0));
    expect(result?.isPaid, isTrue);
  });
}
