import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_test_app/screens/delivery_intro_screen.dart';

Widget _testApp({required Widget home, Map<String, WidgetBuilder>? routes}) {
  return MaterialApp(
    home: home,
    routes: routes ?? const {},
  );
}

void main() {
  group('DeliveryIntroScreen', () {
    testWidgets('explains the service and the approval note', (tester) async {
      await tester.pumpWidget(_testApp(
        home: const DeliveryIntroScreen(),
        routes: {'/deliverySettings': (_) => const Scaffold()},
      ));

      expect(find.text('ما هي خدمة الدليفري؟'), findsOneWidget);
      expect(find.textContaining('سوبر ماركت'), findsWidgets);
      expect(find.textContaining('بأسعار'), findsOneWidget);
      expect(find.textContaining('تجهيزها وتوصيلها'), findsOneWidget);
      expect(find.textContaining('لا يعني القبول التلقائي'), findsOneWidget);
      expect(find.text('فهمت، ابدأ طلب الانضمام'), findsOneWidget);
      expect(find.text('رجوع'), findsOneWidget);
    });

    testWidgets('start button navigates to the unchanged form route',
        (tester) async {
      await tester.pumpWidget(_testApp(
        home: const DeliveryIntroScreen(),
        routes: {
          '/deliverySettings': (_) =>
              const Scaffold(body: Text('FORM_PLACEHOLDER')),
        },
      ));

      await tester.tap(find.text('فهمت، ابدأ طلب الانضمام'));
      await tester.pumpAndSettle();

      expect(find.text('FORM_PLACEHOLDER'), findsOneWidget);
    });

    testWidgets('back button returns to the previous screen', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => Navigator.of(context)
                  .pushNamed(DeliveryIntroScreen.routeName),
              child: const Text('GO_TO_INTRO'),
            ),
          ),
        ),
        routes: {
          DeliveryIntroScreen.routeName: (_) => const DeliveryIntroScreen(),
        },
      ));

      await tester.tap(find.text('GO_TO_INTRO'));
      await tester.pumpAndSettle();
      expect(find.text('ما هي خدمة الدليفري؟'), findsOneWidget);

      await tester.tap(find.text('رجوع'));
      await tester.pumpAndSettle();
      expect(find.text('GO_TO_INTRO'), findsOneWidget);
    });
  });
}
