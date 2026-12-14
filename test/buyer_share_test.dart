import 'package:flutter_test/flutter_test.dart';

import 'package:my_test_app/models/buyer_details_model.dart';
import 'package:my_test_app/utils/buyer_share.dart';

void main() {
  group('parseBuyerCoord', () {
    test('accepts num values', () {
      expect(parseBuyerCoord(30.0444), 30.0444);
      expect(parseBuyerCoord(31), 31.0);
    });

    test('accepts numeric strings', () {
      expect(parseBuyerCoord(' 30.0444 '), 30.0444);
    });

    test('rejects garbage', () {
      expect(parseBuyerCoord(null), isNull);
      expect(parseBuyerCoord('Cairo'), isNull);
      expect(parseBuyerCoord(true), isNull);
      expect(parseBuyerCoord(''), isNull);
    });
  });

  group('isValidBuyerCoords', () {
    test('accepts real buyer coordinates', () {
      expect(isValidBuyerCoords(30.0444, 31.2357), isTrue);
    });

    test('rejects missing and default coordinates', () {
      expect(isValidBuyerCoords(null, 31.2357), isFalse);
      expect(isValidBuyerCoords(30.0444, null), isFalse);
      expect(isValidBuyerCoords(0.0, 0.0), isFalse);
    });

    test('rejects out-of-range and non-finite values', () {
      expect(isValidBuyerCoords(91.0, 31.0), isFalse);
      expect(isValidBuyerCoords(30.0, 181.0), isFalse);
      expect(isValidBuyerCoords(double.nan, 31.0), isFalse);
      expect(isValidBuyerCoords(30.0, double.infinity), isFalse);
    });
  });

  group('buyerMapsUrl', () {
    test('builds an openable Google Maps link from buyer coords', () {
      final url = buyerMapsUrl(30.0444, 31.2357);
      expect(url, isNotNull);
      expect(url, startsWith('https://www.google.com/maps/search/?api=1&query='));
      expect(url, contains('30.0444'));
      expect(url, contains('31.2357'));
      expect(Uri.tryParse(url!)?.hasAbsolutePath, isTrue);
    });

    test('returns null instead of a fake link when coords are missing', () {
      expect(buyerMapsUrl(null, null), isNull);
      expect(buyerMapsUrl(0.0, 0.0), isNull);
      expect(buyerMapsUrl(91.0, 31.0), isNull);
    });
  });

  group('hasUsableBuyerPhone', () {
    test('accepts real buyer numbers', () {
      expect(hasUsableBuyerPhone('01001234567'), isTrue);
      expect(hasUsableBuyerPhone('+201001234567'), isTrue);
      expect(hasUsableBuyerPhone(' 01001234567 '), isTrue);
    });

    test('rejects placeholders and garbage', () {
      expect(hasUsableBuyerPhone(''), isFalse);
      expect(hasUsableBuyerPhone('هاتف غير متوفر'), isFalse);
      expect(hasUsableBuyerPhone('غير متوفر'), isFalse);
      expect(hasUsableBuyerPhone('null'), isFalse);
      expect(hasUsableBuyerPhone('+'), isFalse);
    });
  });

  group('buyerTelUri', () {
    test('dials the order buyer number via tel:', () {
      final uri = buyerTelUri('01001234567');
      expect(uri, isNotNull);
      expect(uri!.scheme, 'tel');
      expect(uri.path, '01001234567');
    });

    test('keeps the country-code plus and strips separators', () {
      expect(buyerTelUri('+201001234567')!.toString(), 'tel:+201001234567');
      expect(buyerTelUri(' 0100 123 4567 ')!.path, '01001234567');
    });

    test('returns null for a missing buyer phone (button stays off)', () {
      expect(buyerTelUri(''), isNull);
      expect(buyerTelUri('هاتف غير متوفر'), isNull);
      expect(buyerTelUri('غير متوفر'), isNull);
      expect(buyerTelUri('null'), isNull);
      expect(buyerTelUri('+'), isNull);
    });

    test('call and WhatsApp use the same order phone (no cross-order leak)', () {
      const firstPhone = '01001234567';
      const secondPhone = '01117654321';
      final firstUri = buyerTelUri(firstPhone)!;
      final secondUri = buyerTelUri(secondPhone)!;
      expect(firstUri.path, firstPhone);
      expect(secondUri.path, secondPhone);
      expect(firstUri == secondUri, isFalse);
      expect(
        buildBuyerShareMessage(name: 'أحمد', phone: firstPhone),
        contains(firstPhone),
      );
    });
  });

  group('buildBuyerShareMessage', () {
    test('matches the buyer-data template with a Maps link', () {
      final message = buildBuyerShareMessage(
        name: 'أحمد',
        phone: '01001234567',
        lat: 30.0444,
        lng: 31.2357,
      );
      expect(message, contains('بيانات المشتري'));
      expect(message, contains('الاسم: أحمد'));
      expect(message, contains('رقم الهاتف: 01001234567'));
      expect(message, contains('موقع الاستلام:'));
      expect(message, contains('https://www.google.com/maps/search/?api=1&query='));
      expect(message.contains('حمولة جاهزة'), isFalse);
    });

    test('explains missing coords instead of faking a link', () {
      final message = buildBuyerShareMessage(
        name: 'أحمد',
        phone: '01001234567',
      );
      expect(message, contains('موقع الاستلام:'));
      expect(message.contains('google.com/maps'), isFalse);
      expect(message, contains('لا توجد إحداثيات محفوظة لهذا الطلب'));
    });

    test('each order keeps its own buyer data (no cross-order leak)', () {
      final first = buildBuyerShareMessage(
        name: 'أحمد',
        phone: '01001234567',
        lat: 30.0444,
        lng: 31.2357,
      );
      final second = buildBuyerShareMessage(
        name: 'منى',
        phone: '01117654321',
        lat: 29.9792,
        lng: 31.1342,
      );
      expect(first, contains('أحمد'));
      expect(first.contains('منى'), isFalse);
      expect(second, contains('منى'));
      expect(second.contains('01001234567'), isFalse);
      expect(first == second, isFalse);
    });
  });

  group('BuyerDetailsModel buyer coords (B2B buyer map)', () {
    test('keeps lat/lng saved with the order', () {
      final buyer = BuyerDetailsModel.fromMap({
        'name': 'أحمد',
        'phone': '01001234567',
        'address': 'القاهرة',
        'lat': 30.0444,
        'lng': 31.2357,
      });
      expect(buyer.lat, 30.0444);
      expect(buyer.lng, 31.2357);
      expect(buyerMapsUrl(buyer.lat, buyer.lng), isNotNull);
    });

    test('leaves coords null when the order has none', () {
      final buyer = BuyerDetailsModel.fromMap({
        'name': 'أحمد',
        'phone': '01001234567',
        'address': 'القاهرة',
      });
      expect(buyer.lat, isNull);
      expect(buyer.lng, isNull);
      expect(buyerMapsUrl(buyer.lat, buyer.lng), isNull);
    });
  });
}
