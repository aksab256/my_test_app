import 'package:flutter_test/flutter_test.dart';

import 'package:my_test_app/controllers/checkout_controller.dart';

// P0-3 client contract (pure unit tests — no Firebase, no network):
// every secure checkout payload carries an idempotencyKey the server binds
// to exactly one committed result.
void main() {
  group('checkout attempt key', () {
    test('format matches the server validator', () {
      final keys = {for (var i = 0; i < 50; i++) newCheckoutAttemptKey()};
      expect(keys.length, greaterThan(40),
          reason: 'keys must be unique per attempt');
      for (final k in keys) {
        expect(k.length, inInclusiveRange(8, 128));
        expect(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(k), isTrue,
            reason: 'key $k must match the server charset');
      }
    });

    test('cart signature is order-stable and change-sensitive', () {
      final a = [
        {
          'sellerId': 's2',
          'items': [
            {'offerId': 'A', 'quantity': 1, 'price': 50.0}
          ]
        },
        {
          'sellerId': 's1',
          'items': [
            {'offerId': 'B', 'quantity': 2, 'price': 30.0}
          ]
        },
      ];
      final b = [
        {
          'sellerId': 's1',
          'items': [
            {'offerId': 'B', 'quantity': 2, 'price': 30.0}
          ]
        },
        {
          'sellerId': 's2',
          'items': [
            {'offerId': 'A', 'quantity': 1, 'price': 50.0}
          ]
        },
      ];
      expect(checkoutCartSignature(a), checkoutCartSignature(b));
      final changed = [
        {
          'sellerId': 's1',
          'items': [
            {'offerId': 'B', 'quantity': 3, 'price': 30.0}
          ]
        },
      ];
      expect(checkoutCartSignature(changed),
          isNot(checkoutCartSignature(a.sublist(1))));
      expect(checkoutCartSignature([]), isEmpty);
    });
  });
}
