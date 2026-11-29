// test/manage_bundles_visibility_test.dart
//
// Seller Bundles list visibility (no Firebase, no network):
// - `active` and `disabled` bundles stay visible; `deleted` is hidden.
// - `disabled` cards carry a clear Arabic inactive badge.
// - Stream updates flow through the same client-side filter.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sizer/sizer.dart';

import 'package:my_test_app/models/bundle_model.dart';
import 'package:my_test_app/screens/seller/manage_bundles_screen.dart';

SellerBundleModel _bundle({required String id, required String status}) {
  return SellerBundleModel(
    id: id,
    sellerId: 's1',
    bundleName: 'Bundle $id',
    items: const [
      BundleItemModel(
        offerId: 'p1',
        productId: 'p1',
        productName: 'Product A',
        unitName: 'piece',
        qtyRequired: 1,
        priceSnapshot: 500.0,
      ),
    ],
    totalPrice: 900.0,
    originalTotal: 1000.0,
    status: status,
    remainingCount: 3,
  );
}

Future<void> _pumpList(
  WidgetTester tester,
  Stream<List<SellerBundleModel>> stream,
) async {
  await tester.pumpWidget(
    Sizer(
      builder: (context, orientation, screenType) => MaterialApp(
        home: ManageBundlesScreen(sellerId: 's1', bundlesStream: stream),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  group('visibleSellerBundles (list filter)', () {
    test('active bundle appears', () {
      final out = visibleSellerBundles([_bundle(id: 'b1', status: 'active')]);
      expect(out.map((b) => b.id), ['b1']);
    });

    test('disabled bundle appears', () {
      final out = visibleSellerBundles([_bundle(id: 'b1', status: 'disabled')]);
      expect(out.map((b) => b.id), ['b1']);
    });

    test('deleted bundle does not appear', () {
      final out = visibleSellerBundles([
        _bundle(id: 'keep', status: 'active'),
        _bundle(id: 'gone', status: 'deleted'),
      ]);
      expect(out.map((b) => b.id), ['keep']);
    });

    test('empty list stays empty', () {
      expect(visibleSellerBundles([]), isEmpty);
    });

    test('unknown status values retain existing behavior (visible)', () {
      final out = visibleSellerBundles([
        _bundle(id: 'b1', status: 'archived'),
        _bundle(id: 'b2', status: ''),
      ]);
      expect(out.map((b) => b.id), ['b1', 'b2']);
    });

    test('successive emissions mirror stream updates', () async {
      final controller = StreamController<List<SellerBundleModel>>();
      final visible = controller.stream.map(visibleSellerBundles);
      final seen = <List<String>>[];
      final sub = visible
          .map((list) => list.map((b) => '${b.id}:${b.status}').toList())
          .listen(seen.add);

      controller.add([_bundle(id: 'b1', status: 'active')]);
      await Future<void>.delayed(Duration.zero);
      controller.add([_bundle(id: 'b1', status: 'disabled')]);
      await Future<void>.delayed(Duration.zero);
      controller.add([_bundle(id: 'b1', status: 'deleted')]);
      await Future<void>.delayed(Duration.zero);

      await controller.close();
      await sub.cancel();

      expect(seen, [
        ['b1:active'],
        ['b1:disabled'],
        <String>[],
      ]);
    });
  });

  group('ManageBundlesScreen (injected stream)', () {
    testWidgets('active visible, disabled visible with badge, '
        'deleted hidden', (tester) async {
      final controller = StreamController<List<SellerBundleModel>>();
      await _pumpList(tester, controller.stream);

      controller.add([
        _bundle(id: 'b-active', status: 'active'),
        _bundle(id: 'b-disabled', status: 'disabled'),
        _bundle(id: 'b-deleted', status: 'deleted'),
      ]);
      await tester.pump();

      expect(find.text('Bundle b-active'), findsOneWidget);
      expect(find.byKey(const Key('bundle-card-b-active')), findsOneWidget);
      expect(
          find.byKey(const Key('bundle-inactive-badge-b-active')), findsNothing);

      expect(find.text('Bundle b-disabled'), findsOneWidget);
      expect(find.byKey(const Key('bundle-card-b-disabled')), findsOneWidget);
      expect(find.byKey(const Key('bundle-inactive-badge-b-disabled')),
          findsOneWidget);
      expect(find.text('غير نشط'), findsOneWidget);

      expect(find.text('Bundle b-deleted'), findsNothing);
      expect(find.byKey(const Key('bundle-card-b-deleted')), findsNothing);

      await controller.close();
    });

    testWidgets('empty list shows the empty state', (tester) async {
      final controller = StreamController<List<SellerBundleModel>>();
      await _pumpList(tester, controller.stream);

      controller.add([]);
      await tester.pump();

      expect(
          find.text('لا توجد بندلات بعد — أنشئ أول بندل.'), findsOneWidget);

      await controller.close();
    });

    testWidgets('all-deleted list shows the empty state', (tester) async {
      final controller = StreamController<List<SellerBundleModel>>();
      await _pumpList(tester, controller.stream);

      controller.add([_bundle(id: 'b1', status: 'deleted')]);
      await tester.pump();

      expect(find.text('Bundle b1'), findsNothing);
      expect(
          find.text('لا توجد بندلات بعد — أنشئ أول بندل.'), findsOneWidget);

      await controller.close();
    });

    testWidgets('active -> disabled keeps the card and adds the badge',
        (tester) async {
      final controller = StreamController<List<SellerBundleModel>>();
      await _pumpList(tester, controller.stream);

      controller.add([_bundle(id: 'b1', status: 'active')]);
      await tester.pump();
      expect(find.text('Bundle b1'), findsOneWidget);
      expect(find.byKey(const Key('bundle-inactive-badge-b1')), findsNothing);

      controller.add([_bundle(id: 'b1', status: 'disabled')]);
      await tester.pump();
      expect(find.text('Bundle b1'), findsOneWidget);
      expect(find.byKey(const Key('bundle-inactive-badge-b1')),
          findsOneWidget);

      await controller.close();
    });

    testWidgets('disabled -> deleted removes the card', (tester) async {
      final controller = StreamController<List<SellerBundleModel>>();
      await _pumpList(tester, controller.stream);

      controller.add([_bundle(id: 'b1', status: 'disabled')]);
      await tester.pump();
      expect(find.text('Bundle b1'), findsOneWidget);

      controller.add([_bundle(id: 'b1', status: 'deleted')]);
      await tester.pump();
      expect(find.text('Bundle b1'), findsNothing);
      expect(find.byKey(const Key('bundle-card-b1')), findsNothing);

      await controller.close();
    });
  });
}
