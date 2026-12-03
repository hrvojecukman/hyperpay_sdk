import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperpay_sdk/tua_checkout.dart';

const _channel = MethodChannel('com.hyperpay.sdk/channel');

/// Minimal backend: one checkout `chk-main`, payment reads succeed.
class _FakeBackend implements TuaCheckoutBackend {
  final log = <String>[];
  int _gets = 0;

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

  @override
  Future<TuaPayment> getPayment(
    String paymentId, {
    String? locale,
    bool withTransaction = false,
  }) async {
    // First read is the load (lines); then always succeeded.
    final status = _gets++ == 0 ? 'pending' : 'succeeded';
    return TuaPayment(paymentId: paymentId, status: status);
  }

  @override
  Future<TuaCheckout> retryPayment(String paymentId) async =>
      throw UnimplementedError();

  @override
  Future<void> cancelPayment(String paymentId) async {}

  @override
  Future<void> paymentSubmitted(
    String paymentId, {
    required String checkoutId,
    String? brand,
  }) async {}
}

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

  /// [tokens] is what `getCheckoutInfo` returns (or `throws` to simulate an
  /// error). `payWithToken` / `payCustomUI` answer success.
  void mockSdk({
    List<Map<String, Object?>>? tokens,
    bool checkoutInfoThrows = false,
  }) {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      sdkCalls.add(call);
      switch (call.method) {
        case 'validateCard':
          return {'numberValid': true, 'holderValid': true};
        case 'getCheckoutInfo':
          if (checkoutInfoThrows) {
            throw PlatformException(code: 'ERR');
          }
          return {'tokens': tokens ?? const []};
        case 'payWithToken':
        case 'payCustomUI':
          return {
            'isSuccess': true,
            'isCanceled': false,
            'transactionType': 'sync',
          };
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
                allowSaveCard: true,
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  const visaToken = {
    'tokenId': 'tok-1',
    'paymentBrand': 'VISA',
    'cardLast4Digits': '4242',
    'cardExpiryMonth': '12',
    'cardExpiryYear': '2028',
  };

  testWidgets('tokens present → saved card shown, new-card fields hidden', (
    tester,
  ) async {
    mockSdk(tokens: [visaToken]);
    await openScreen(tester);

    expect(find.text('Saved cards'), findsOneWidget);
    expect(find.textContaining('4242'), findsOneWidget);
    expect(find.text('Use a new card'), findsOneWidget);
    // New-card fields are hidden while a saved card is selected.
    expect(
      find.widgetWithText(TextField, '0000 0000 0000 0000'),
      findsNothing,
    );
  });

  testWidgets('pay with a saved card → payWithToken(tokenId, brand, cvv)', (
    tester,
  ) async {
    final logs = <String>[];
    final original = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) {
      if (m != null) logs.add(m);
    };

    mockSdk(tokens: [visaToken]);
    await openScreen(tester);

    await tester.enterText(find.widgetWithText(TextField, '123'), '321');
    await tester.pump();
    final pay = find.text('Donate 10.00 JOD');
    await tester.ensureVisible(pay);
    await tester.tap(pay);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();

    // Restore before the test body ends (framework checks the invariant).
    debugPrint = original;

    final tokenCalls = sdkCalls.where((c) => c.method == 'payWithToken');
    expect(tokenCalls, isNotEmpty);
    final args = tokenCalls.first.arguments as Map;
    expect(args['tokenId'], 'tok-1');
    expect(args['brand'], 'VISA');
    expect(args['cvv'], '321');
    expect(args['checkoutId'], 'chk-main');
    // No payCustomUI when paying with a saved card.
    expect(sdkCalls.where((c) => c.method == 'payCustomUI'), isEmpty);
    expect(result?.isPaid, isTrue);

    // Privacy: the token id and CVV are never logged (SEC-01).
    expect(logs.any((l) => l.contains('tok-1') || l.contains('321')), isFalse);
  });

  testWidgets('"use a new card" reveals the new-card form', (tester) async {
    mockSdk(tokens: [visaToken]);
    await openScreen(tester);

    await tester.tap(find.text('Use a new card'));
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(TextField, '0000 0000 0000 0000'),
      findsOneWidget,
    );
  });

  testWidgets('no tokens → the new-card form shows, no saved-cards header', (
    tester,
  ) async {
    mockSdk(tokens: const []);
    await openScreen(tester);

    expect(find.text('Saved cards'), findsNothing);
    expect(
      find.widgetWithText(TextField, '0000 0000 0000 0000'),
      findsOneWidget,
    );
  });

  testWidgets('getCheckoutInfo error → falls back to the new-card form', (
    tester,
  ) async {
    mockSdk(checkoutInfoThrows: true);
    await openScreen(tester);

    expect(find.text('Saved cards'), findsNothing);
    expect(
      find.widgetWithText(TextField, '0000 0000 0000 0000'),
      findsOneWidget,
    );
  });
}
