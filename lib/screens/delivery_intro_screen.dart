// lib/screens/delivery_intro_screen.dart
import 'package:flutter/material.dart';

/// شاشة تعريفية تُعرض قبل نموذج طلب الانضمام لخدمة الدليفري.
/// لا تقرأ ولا تكتب أي بيانات — تشرح الخدمة فقط، ثم تنقل المستخدم
/// إلى نموذج التقديم الحالي دون تغيير محتواه أو طريقة حفظه.
class DeliveryIntroScreen extends StatelessWidget {
  static const routeName = '/deliveryIntro';
  static const formRouteName = '/deliverySettings';

  const DeliveryIntroScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: const Color(0xFFF5F7FA),
        appBar: AppBar(
          title: const Text('خدمة الدليفري',
              style: TextStyle(fontWeight: FontWeight.bold)),
          backgroundColor: const Color(0xFF2c3e50),
          foregroundColor: Colors.white,
          centerTitle: true,
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.06),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: const Column(
                  children: [
                    Icon(Icons.local_shipping_rounded,
                        size: 56, color: Color(0xFF4CAF50)),
                    SizedBox(height: 12),
                    Text(
                      'ما هي خدمة الدليفري؟',
                      style: TextStyle(
                          fontSize: 20, fontWeight: FontWeight.bold),
                    ),
                    SizedBox(height: 12),
                    _IntroPoint(
                        icon: '🏪',
                        text:
                            'تتيح لك — بعد قبول طلبك — تشغيل نشاط سوبر ماركت خاص بك داخل التطبيق.'),
                    _IntroPoint(
                        icon: '🏷️',
                        text: 'تعرض منتجاتك على المستهلكين بأسعارك الخاصة.'),
                    _IntroPoint(
                        icon: '🛵',
                        text:
                            'تستقبل طلبات الشراء وتدير تجهيزها وتوصيلها للعملاء.'),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber.shade300),
                ),
                child: const Text(
                  'ملاحظة: تقديم الطلب لا يعني القبول التلقائي، وتفعيل الخدمة مرتبط بموافقة الإدارة بعد مراجعة بياناتك.',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ElevatedButton(
                  onPressed: () =>
                      Navigator.of(context).pushNamed(formRouteName),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF4CAF50),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('فهمت، ابدأ طلب الانضمام',
                      style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('رجوع',
                      style: TextStyle(
                          fontSize: 15, fontWeight: FontWeight.bold)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _IntroPoint extends StatelessWidget {
  final String icon;
  final String text;

  const _IntroPoint({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(icon, style: const TextStyle(fontSize: 20)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: const TextStyle(fontSize: 15)),
          ),
        ],
      ),
    );
  }
}
