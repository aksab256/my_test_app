// المسار: lib/screens/checkout/checkout_screen.dart

import 'package:flutter/material.dart';
import 'dart:convert';
import 'dart:math';
import 'package:shared_preferences/shared_preferences.dart';
// استيراد الـ Controller الجديد
import 'package:my_test_app/controllers/checkout_controller.dart';
import 'package:my_test_app/providers/cart_provider.dart';
import 'package:my_test_app/providers/buyer_data_provider.dart';
import 'package:my_test_app/utils/seller_geo.dart';
import 'package:provider/provider.dart';
import 'package:my_test_app/services/analytics_service.dart';

// استيراد الأجزاء الأخرى
import 'widgets/customer_info_widget.dart';
import 'widgets/order_summary_widget.dart';
import 'widgets/payment_and_final_widget.dart';


// 🎨 تعريف الألوان بناءً على CSS
const Color kPrimaryColor = Color(0xFF4CAF50);
const Color kErrorColor = Color(0xFFE74C3C);

class CheckoutScreen extends StatefulWidget {

  static const String routeName = '/checkout';

  const CheckoutScreen({super.key});

  @override
  State<CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends State<CheckoutScreen> {

  List<Map<String, dynamic>> _checkoutOrders = []; // قائمة الأصناف المسطحة من SharedPreferences
  // 🟢🟢 New: هيكل بيانات لتخزين الطلبات المجمعة حسب البائع 🟢🟢
  List<Map<String, dynamic>> _groupedSellerOrders = [];

  Map<String, dynamic> _loggedUser = {};
  double _currentCashback = 0.0;
  double _originalOrderTotal = 0.0;
  String _selectedPaymentMethod = 'cash_on_delivery';
  String _customerNotes = '';
  bool _isConsumer = false;
  bool _useCashback = false;
  bool _isLoading = true;
  // P0-3: one idempotency key per checkout attempt. Reused across retries
  // of the SAME cart (server returns the original result instead of a
  // duplicate); rotated whenever the cart content changes.
  String? _attemptKey;
  String? _attemptSig;
  bool _checkoutStartedLogged = false;

  @override
  void initState() {
    super.initState();
    _loadInitialData();
  }

  // 🟢🟢 دالة مساعدة جديدة: تجميع الأصناف حسب البائعين 🟢🟢
  List<Map<String, dynamic>> _groupOrdersBySeller(List<Map<String, dynamic>> orders) {
    // 💡 هذا المنطق يفترض أن كل CartItem يحمل sellerId و sellerName
    final Map<String, List<Map<String, dynamic>>> grouped = {};
    final Map<String, String> sellerNames = {};

    for (var item in orders) {
      final sellerId = item['sellerId'] as String?;
      if (sellerId != null && sellerId.isNotEmpty) {
        if (!grouped.containsKey(sellerId)) {
          grouped[sellerId] = [];
          sellerNames[sellerId] = item['sellerName'] ?? 'بائع غير معروف';
        }
        grouped[sellerId]!.add(item);
      }
    }

    // تحويل الخريطة إلى قائمة مهيكلة (List of Orders)
    return grouped.entries.map((entry) {
      // نفترض أن رسوم التوصيل (deliveryFee) مخزنة في أول عنصر بالبائع (افتراض غير مثالي، لكن للتبسيط)
      final double deliveryFee = entry.value.first['deliveryFee'] as double? ?? 0.0;

      // حساب إجمالي الطلب لهذا البائع
      double sellerTotal = 0.0;
      for (var item in entry.value) {
        if (!(item['isGift'] ?? false)) {
          final price = (item['price'] as num?)?.toDouble() ?? 0.0;
          final quantity = (item['quantity'] as num?)?.toDouble() ?? 0.0;
          sellerTotal += (price * quantity);
        }
      }

      return {
        'sellerId': entry.key,
        'sellerName': sellerNames[entry.key],
        'items': entry.value,
        'subTotal': sellerTotal,
        'deliveryFee': deliveryFee,
        'orderTotal': sellerTotal + deliveryFee,
      };
    }).toList();
  }

  // دالة لحساب الإجمالي المبدئي (الأصناف المدفوعة ورسوم التوصيل المدفوعة)
  double _calculateOriginalTotal(List<Map<String, dynamic>> items) {
    double total = 0.0;
    for (var item in items) {
      if (!(item['isGift'] ?? false)) {
        final price = (item['price'] as num?)?.toDouble() ?? 0.0;
        final quantity = (item['quantity'] as num?)?.toDouble() ?? 0.0;
        total += (price * quantity);
      }
    }
    return total;
  }

  double get _finalTotalAmount {
    double finalAmount = _originalOrderTotal;
    final double discountAmount = _useCashback
        ? min(_originalOrderTotal, _currentCashback)
        : 0.0;
    return max(0.0, _originalOrderTotal - discountAmount);
  }

  Future<void> _loadInitialData() async {
    final prefs = await SharedPreferences.getInstance();
    final userJson = prefs.getString('loggedUser');

    if (userJson != null) {
      _loggedUser = json.decode(userJson);
      _isConsumer = (_loggedUser['role'] == 'consumer');
    }

    final ordersJson = prefs.getString('checkoutOrders');

    if (ordersJson != null) {
      _checkoutOrders = List<Map<String, dynamic>>.from(json.decode(ordersJson));
    }

    // 🟢🟢 New: تجميع الطلبات وحساب الإجمالي بعد التحميل 🟢🟢
    _groupedSellerOrders = _groupOrdersBySeller(_checkoutOrders);
    _originalOrderTotal = _calculateOriginalTotal(_checkoutOrders);

    if (_checkoutOrders.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا توجد منتجات في سلة الدفع.'), backgroundColor: kErrorColor)
        );
      });
      return;
    }

    // 📊 سلوكي: بدء Checkout (مرة واحدة لكل فتح شاشة، بعد التأكد من وجود أصناف).
    if (!_checkoutStartedLogged) {
      _checkoutStartedLogged = true;
      AnalyticsService.logEvent(
        eventName: AnalyticsEvents.checkoutStarted,
        eventData: AnalyticsEventBuilder.checkoutStarted(
          itemsCount: _checkoutOrders.length,
          totalAmount: _originalOrderTotal,
          sellerIds: _groupedSellerOrders
              .map((g) => (g['sellerId'] ?? '').toString())
              .where((s) => s.isNotEmpty)
              .toList(),
          role: _loggedUser['role']?.toString(),
        ),
      );
    }

    await _fetchCashback(_loggedUser['id'] ?? '');


    if (mounted) {
      setState(() {
        _isLoading = false;
      });
    }
  }

  // ----------------------------------------------------
  // 🔥🔥 الدالة المعدلة: جلب الكاش باك من Controller 🔥🔥
  // ----------------------------------------------------
  Future<void> _fetchCashback(String userId) async {
    if (userId.isEmpty) return;

    // 🎯 الاستدعاء من CheckoutController لجلب الرصيد الحقيقي
    final fetchedAmount = await CheckoutController.fetchCashback(
        userId,
        _loggedUser['role'] ?? 'user' // تمرير الدور لتحديد اسم المجموعة
    );

    if (mounted) {
      setState(() {
        _currentCashback = fetchedAmount; // ✅ تعيين القيمة الحقيقية
      });
    }
  }
  // ----------------------------------------------------


  // ----------------------------------------------------
  // 🎯 دالة _placeOrder المعدلة: تمرير _groupedSellerOrders 🎯
  // ----------------------------------------------------
  Future<void> _placeOrder(BuildContext context) async {
    if (_isLoading) return;

    setState(() {
      _isLoading = true;
    });

    // آخر client-side gate: إعادة التحقق من المخزون والحدود لكل صنف
    // (لا نعتمد على snapshot الـSharedPreferences) + حد التاجر الإجمالي.
    double? gateLat; double? gateLng;
    if (!_isConsumer) {
      try {
        final bp = Provider.of<BuyerDataProvider>(context, listen: false);
        await SellerGeo.ensureLoaded(); gateLat = bp.effectiveLat; gateLng = bp.effectiveLng;
      } catch (_) {}
    }
    final gateErrors =
        await Provider.of<CartProvider>(context, listen: false)
            .validateCheckoutQuantities(
                _groupedSellerOrders, _isConsumer ? 'consumer' : 'buyer', buyerLat: gateLat, buyerLng: gateLng);
    if (gateErrors.isNotEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(gateErrors.first), backgroundColor: kErrorColor),
        );
        setState(() {
          _isLoading = false;
        });
      }
      return;
    }

    // 🟢🟢 Modification: تمرير _groupedSellerOrders بدلاً من _checkoutOrders 🟢🟢
    // Phase 1 telemetry: idempotency key for this checkout attempt.
    final String checkoutAttemptId = 'co-${DateTime.now().millisecondsSinceEpoch}';
    // P0-3: stable attempt key — same cart retries reuse it, cart edits rotate it.
    final String cartSig = checkoutCartSignature(_groupedSellerOrders);
    if (_attemptKey == null || _attemptSig != cartSig) {
      _attemptKey = newCheckoutAttemptKey();
      _attemptSig = cartSig;
    }
    final success = await CheckoutController.placeOrder(
        context: context,
        // _checkoutOrders كانت قائمة مسطحة، الآن نمرر الهيكل المجمع
        checkoutOrders: _groupedSellerOrders, // 🟢 تم التعديل هنا 🟢
        loggedUser: _loggedUser,
        customerNotes: _customerNotes,
        idempotencyKey: _attemptKey,
        originalOrderTotal: _originalOrderTotal,
        currentCashback: _currentCashback,
        finalTotalAmount: _finalTotalAmount,
        useCashback: _useCashback,
        selectedPaymentMethod: _selectedPaymentMethod,
    );

    if (mounted) {
        // Phase 1 telemetry: checkout failure (fire-and-forget, never blocks UI).
        if (!success) {
          AnalyticsService.logEvent(
            eventName: AnalyticsEvents.orderFailed,
            eventData: AnalyticsEventBuilder.orderFailed(
              stage: 'checkout_failed',
              role: _isConsumer ? 'consumer' : 'buyer',
            ),
            clientEventId: checkoutAttemptId,
          );
        }
        if (success) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.remove('checkoutOrders'); // إفراغ سلة الدفع بعد النجاح

            ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('✅ تم تأكيد الطلبات بنجاح! شكراً لك.'), backgroundColor: kPrimaryColor)
            );
            // توجيه المستخدم إلى الصفحة الرئيسية
            Navigator.of(context).popUntil((route) => route.isFirst);
        } else {
            // ملاحظة: الـ SnackBar الخاص بالخطأ يتم إظهاره داخل الـ Controller
        }
        setState(() {
            _isLoading = false;
        });
    }
  }
  // ----------------------------------------------------


  @override
  Widget build(BuildContext context) {

    if (_isLoading || _checkoutOrders.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('إتمام الطلب', style: TextStyle(fontWeight: FontWeight.bold))),

        body: Center(child: _checkoutOrders.isEmpty
            ? const Text('لا يوجد طلب لعرضه.', style: TextStyle(color: Colors.grey))
            : const CircularProgressIndicator(color: kPrimaryColor)),

      );
    }


    return Scaffold(
      appBar: AppBar(
        title: const Text('إتمام الطلب', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white)),
        backgroundColor: kPrimaryColor,
        iconTheme: const IconThemeData(color: Colors.white),

      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(15.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,

          children: <Widget>[
            CustomerInfoWidget(loggedUser: _loggedUser),

            const SizedBox(height: 20),
            OrderSummaryWidget(
              // 🟢🟢 التعديل الذي يحل المشكلة: تغيير اسم المعلمة إلى sellerOrders 🟢🟢
              sellerOrders: _groupedSellerOrders, // ✅ تم تصحيح اسم المعلمة هنا
              originalOrderTotal: _originalOrderTotal,
            ),

            const SizedBox(height: 20),
            TextField(
              onChanged: (v) => _customerNotes = v,
              maxLines: 2,
              textDirection: TextDirection.rtl,
              decoration: const InputDecoration(
                labelText: 'ملاحظات (اختياري)',
                hintText: 'اكتب أي ملاحظة للبائع أو المورد...',
                border: OutlineInputBorder(),
              ),
            ),

            const SizedBox(height: 20),
            PaymentAndFinalWidget(
              originalOrderTotal: _originalOrderTotal,

              currentCashback: _currentCashback,
              finalTotalAmount: _finalTotalAmount,
              useCashback: _useCashback,
              selectedPaymentMethod: _selectedPaymentMethod,

              onPaymentMethodChanged: (method) {
                setState(() => _selectedPaymentMethod = method);
              },
              onCashbackToggle: (use) {
                setState(() => _useCashback = use);
              },
              onPlaceOrder: () => _placeOrder(context),
            ),
            const SizedBox(height: 50),
          ],
        ),
      ),
    );
  }
}

