// Pure-Dart regression test for the companies filter.
// Covers: show-all keeps legacy products, specific company filters by
// manufacturerId, and null/missing manufacturerId never crashes.
import 'package:flutter_test/flutter_test.dart';
import 'package:my_test_app/utils/manufacturer_filter.dart';

void main() {
  group('manufacturer filter', () {
    test('show-all (null) keeps products with and without company', () {
      expect(matchesManufacturerFilter({'manufacturerId': 'm1'}, null), isTrue);
      expect(matchesManufacturerFilter({'manufacturerId': null}, null), isTrue);
      expect(matchesManufacturerFilter({}, null), isTrue);
      expect(matchesManufacturerFilter({'manufacturerId': ''}, null), isTrue);
    });

    test('show-all (ALL token) keeps legacy products', () {
      expect(matchesManufacturerFilter({}, 'ALL'), isTrue);
      expect(
        matchesManufacturerFilter({'manufacturerId': null}, 'ALL'),
        isTrue,
      );
      expect(
        matchesManufacturerFilter({'manufacturerId': 'm1'}, 'ALL'),
        isTrue,
      );
    });

    test('specific company matches only its products', () {
      expect(
        matchesManufacturerFilter({'manufacturerId': 'm1'}, 'm1'),
        isTrue,
      );
      expect(
        matchesManufacturerFilter({'manufacturerId': 'm2'}, 'm1'),
        isFalse,
      );
    });

    test('products without company are hidden under a specific company', () {
      expect(matchesManufacturerFilter({}, 'm1'), isFalse);
      expect(
        matchesManufacturerFilter({'manufacturerId': null}, 'm1'),
        isFalse,
      );
      expect(matchesManufacturerFilter({'manufacturerId': ''}, 'm1'), isFalse);
    });
  });
}
