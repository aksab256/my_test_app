// المسار: lib/controllers/checkout_controller.dart
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart'; 
import 'package:provider/provider.dart';
import 'package:my_test_app/providers/buyer_data_provider.dart';
import 'package:my_test_app/utils/offer_geo_filter.dart';
import 'package:my_test_app/utils/seller_geo.dart';
import 'package:facebook_app_events/facebook_app_events.dart';
import 'package:my_test_app/services/analytics_service.dart';

// تعريف الألوان والثوابت البصرية للمنصة
const Color kPrimaryColor = Color(0xFF4CAF50);
const Color kErrorColor = Color(0xFFE74C3C);
const Color kDebugColor = Color(0xFFF39C12);

// ===================================================================
// دالة مساعدة لتنظيف الكائن (إزالة الحقول التي تحمل null) لضمان سلامة البيانات
// ===================================================================
/// P0-3: idempotency key for one checkout attempt. Random per attempt —
/// the server binds (uid, key) to exactly one committed result, so a retry
/// after an ambiguous failure (timeout, dropped connection) returns the
/// original orders instead of creating duplicates. Charset matches the
/// server validator: [A-Za-z0-9_-]{8,128}.
final Random _idemRandom = Random();
String newCheckoutAttemptKey() {
  final t = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  final r = _idemRandom.nextInt(1 << 32).toRadixString(36);
  return 'k$t$r';
}

/// Stable signature of the cart content driving one checkout attempt: the
/// screen rotates the attempt key whenever this changes, so a modified
/// cart never reuses a key bound to a different payload server-side.
String checkoutCartSignature(List<Map<String, dynamic>> orders) {
  final sorted = [...orders]
    ..sort((a, b) => '${a['sellerId']}'.compareTo('${b['sellerId']}'));
  final parts = <String>[];
  for (final o in sorted) {
    final items = (o['items'] as List? ?? []);
    final ip = items.map((e) {
      final m = Map<String, dynamic>.from(e as Map);
      return "${m['offerId'] ?? m['productId']}:${m['quantity']}:${m['price']}";
    }).toList()
      ..sort();
    parts.add("${o['sellerId']}|${ip.join(',')}");
  }
  return parts.join(';');
}

Map<String, dynamic> removeNullValues(Map<String, dynamic> obj) {
  final Map<String, dynamic> cleanObj = {};
  obj.forEach((key, value) {
    if (value != null) {
      if (value is Map) {
        final cleanedMap = removeNullValues(Map<String, dynamic>.from(value));
        if (cleanedMap.isNotEmpty) {
          cleanObj[key] = cleanedMap;
        }
      } else if (value is List) {
        final cleanedList = value.map((e) => e is Map ? removeNullValues(Map<String, dynamic>.from(e)) : e).toList();
        cleanObj[key] = cleanedList;
      } else {
        cleanObj[key] = value;
      }
    }
  });
  return cleanObj;
}

class CheckoutController {
    static final facebookAppEvents = FacebookAppEvents();

    static Future<String?> _getSellerPhone(FirebaseFirestore db, String id, bool isConsumer) async {
        try {
            final collectionName = isConsumer ? "deliverySupermarkets" : "sellers";
            final doc = await db.collection(collectionName).doc(id).get();
            if (doc.exists) {
                return doc.data()?['phone']?.toString() ?? doc.data()?['mobile']?.toString();
            }
        } catch (e) {
            debugPrint('❌ Error fetching seller phone: $e');
        }
        return null;
    }

    /// يعيد التحقق من سطور الهدايا لحظة إتمام الطلب (B2B فقط).
    /// يُسقط السطر الميت بدليل قاطع (عرض مقروء: غير active/منتهٍ/مستنفد،
    /// أو شروطه غير مستوفاة من الأصناف المدفوعة)، ويُبقي ما لا دليل عليه —
    /// الخادم (createOrdersWithPromos) هو المرجع النهائي. يُرجع عدد المسقط.
    /// يعمل in-place على قوائم الأصناف المشتركة مع processedCheckoutOrders.
    static Future<int> _dropStaleGiftItems(
      FirebaseFirestore db,
      Map<String, Map<String, dynamic>> groupedItems,
    ) async {
        var dropped = 0;
        final now = DateTime.now();
        for (final entry in groupedItems.entries) {
            final raw = entry.value['items'];
            if (raw is! List) continue;
            final items = raw.whereType<Map<String, dynamic>>().toList();
            if (!items.any((i) => i['isGift'] == true)) continue;
            List<Map<String, dynamic>> promos;
            try {
                final snap = await db
                    .collection('giftPromos')
                    .where('sellerId', isEqualTo: entry.key)
                    .where('status', isEqualTo: 'active')
                    .get();
                promos = snap.docs.map((d) => d.data()).toList();
            } catch (_) {
                continue; // بلا دليل: الخادم يقرر.
            }
            if (promos.isEmpty) continue;
            final paid = items.where((i) => i['isGift'] != true).toList();
            final paidTotal = paid.fold<double>(
                0.0,
                (s, i) => s +
                    ((i['price'] as num?)?.toDouble() ?? 0.0) *
                        ((i['quantity'] as num?)?.toInt() ?? 0));
            bool drop(Map<String, dynamic> item) {
                final giftOfferId =
                    (item['offerId'] ?? item['productId'] ?? '').toString();
                if (giftOfferId.isEmpty) return false;
                Map<String, dynamic>? promo;
                for (final p in promos) {
                    if ((p['giftOfferId']?.toString() ?? '') == giftOfferId) {
                        promo = p;
                        break;
                    }
                }
                if (promo == null) return false; // عرض مجهول: الخادم يقرر.
                if ((promo['status']?.toString() ?? '') != 'active') return true;
                final expRaw = promo['expiryDate'];
                if (expRaw != null) {
                    DateTime? exp;
                    if (expRaw is DateTime) {
                        exp = expRaw;
                    } else if (expRaw is Timestamp) {
                        exp = expRaw.toDate();
                    } else if (expRaw is String && expRaw.trim().isNotEmpty) {
                        exp = DateTime.tryParse(expRaw.trim());
                    }
                    if (exp == null || !exp.isAfter(now)) return true;
                }
                if (promo.containsKey('maxQuantity')) {
                    final max = (promo['maxQuantity'] as num?)?.toInt() ?? 0;
                    final used = (promo['usedQuantity'] as num?)?.toInt() ?? 0;
                    if (max <= 0 || max - used <= 0) return true;
                }
                final rawT = promo['triggers'];
                final List<Map<String, dynamic>> lines = (rawT is List && rawT.isNotEmpty)
                    ? rawT
                        .whereType<Map>()
                        .map((e) => Map<String, dynamic>.from(e))
                        .toList()
                    : (promo['trigger'] is Map
                        ? [Map<String, dynamic>.from(promo['trigger'] as Map)]
                        : const <Map<String, dynamic>>[]);
                if (lines.isEmpty) return false;
                if (lines.length == 1 && lines.first['type'] == 'min_order') {
                    final v = (lines.first['value'] as num?)?.toDouble() ?? 0.0;
                    return paidTotal < v;
                }
                for (final line in lines) {
                    if (line['type'] != 'specific_item') return true;
                    final oid = (line['offerId']?.toString() ?? '');
                    final uname = (line['unitName']?.toString() ?? '');
                    final base = (line['triggerQuantityBase'] as num?)?.toInt() ?? 0;
                    if (oid.isEmpty || base <= 0) return true;
                    var bought = 0;
                    for (final p in paid) {
                        if ((p['offerId']?.toString() ?? '') == oid &&
                            (p['unit']?.toString() ?? '') == uname) {
                            bought += (p['quantity'] as num?)?.toInt() ?? 0;
                        }
                    }
                    if (bought < base) return true;
                }
                return false;
            }
            final before = raw.length;
            raw.removeWhere(
                (e) => e is Map<String, dynamic> && e['isGift'] == true && drop(e));
            dropped += before - raw.length;
        }
        return dropped;
    }

    static bool isBundleCheckoutLine(Map<String, dynamic> item) {
      if (item['isBundle'] == true) return true;
      final offerId = (item['offerId'] ?? '').toString();
      return offerId.startsWith('bundle:');
    }

    static String bundleIdOfCheckoutLine(Map<String, dynamic> item) {
      final raw = (item['bundleId'] ?? '').toString().trim();
      if (raw.isNotEmpty) return raw;
      final offerId = (item['offerId'] ?? '').toString();
      if (offerId.startsWith('bundle:')) return offerId.substring('bundle:'.length);
      return '';
    }

    static int bundleCountOfCheckoutLine(Map<String, dynamic> item) {
      final bc = (item['bundleCount'] as num?)?.toInt() ?? 0;
      if (bc >= 1) return bc;
      return (item['quantity'] as num?)?.toInt() ?? 0;
    }

    static Future<void> holdBundleLines({
      required FirebaseFirestore db,
      required Map<String, String> orderIdBySeller,
      required Map<String, Map<String, dynamic>> groupedItems,
      Future<void> Function({required String bundleId, required String orderId, required int count})? bundleHoldCaller,
    }) async {
      for (final entry in groupedItems.entries) {
        final orderId = orderIdBySeller[entry.key];
        if (orderId == null || orderId.isEmpty) continue;
        final items = (entry.value['items'] as List?)?.whereType<Map<String, dynamic>>() ?? [];
        for (final item in items) {
          if (item['isGift'] == true) continue;
          if (!isBundleCheckoutLine(item)) continue;
          final bundleId = bundleIdOfCheckoutLine(item);
          final count = bundleCountOfCheckoutLine(item);
          if (bundleId.isEmpty || count < 1) continue;
          if (bundleHoldCaller != null) {
            await bundleHoldCaller(bundleId: bundleId, orderId: orderId, count: count);
          } else {
            final callable = FirebaseFunctions.instance.httpsCallable('holdBundleForOrder');
            await callable.call({'bundleId': bundleId, 'orderId': orderId, 'bundleCount': count});
          }
        }
      }
    }

    static Future<double> fetchCashback(String userId, String userRole, {FirebaseFirestore? firestore}) async {
        if (userId.isEmpty) return 0.0;
        final bool isConsumer = (userRole == 'consumer');
        final String usersCollectionName = isConsumer ? "consumers" : "users";
        final String cashbackFieldName = isConsumer ? "cashbackBalance" : "cashback";

        try {
            // Test seam: defaults preserve the production wiring exactly.
            final FirebaseFirestore db = firestore ?? FirebaseFirestore.instance;
            final userDoc = await db.collection(usersCollectionName).doc(userId).get();
            if (userDoc.exists) {
                return max(0.0, double.tryParse((userDoc.data()?[cashbackFieldName] ?? '0').toString()) ?? 0.0);
            }
        } catch (e) {
            debugPrint('❌ Error fetching cashback: $e');
        }
        return 0.0;
    }

    static Future<bool> placeOrder({
        required BuildContext context,
        required List<Map<String, dynamic>> checkoutOrders,
        required Map<String, dynamic> loggedUser,
        required double originalOrderTotal,
        required double currentCashback,
        required double finalTotalAmount,
        required bool useCashback,
        required dynamic selectedPaymentMethod,
        // ملاحظة العميل (اختيارية): تُحفظ فقط عند وجود نص، وإلا لا تُكتب إطلاقًا.
        String? customerNotes,
        // P0-3: attempt key owned by the caller (screen keeps one per cart
        // state so retries reuse it; falls back to a fresh key per call).
        String? idempotencyKey,
        // Test seams: defaults preserve the production wiring exactly.
        FirebaseFirestore? firestore,
        Future<List<String>> Function(Map<String, dynamic> payload)? secureOrdersHandler,
        Future<void> Function({required String bundleId, required String orderId, required int count})? bundleHoldCaller,
        }) async {

        final buyerProvider = Provider.of<BuyerDataProvider>(context, listen: false);
        final FirebaseFirestore db = firestore ?? FirebaseFirestore.instance;
        
        // التحقق من سلامة البيانات لمنع تمرير قيم null للسيرفر
        if (checkoutOrders.isEmpty || loggedUser['id'] == null) {
            ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('خطأ: قائمة الطلبات فارغة أو بيانات المستخدم ناقصة.'), backgroundColor: kErrorColor)
            );
            return false;
        }

        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        final String paymentMethodString = selectedPaymentMethod.toString();
        final String trimmedNotes = (customerNotes ?? '').trim();
        final Map<String, dynamic> safeLoggedUser = Map<String, dynamic>.from(loggedUser);

        final String? address = buyerProvider.effectiveAddress;
        final String? repCode = (safeLoggedUser['repCode']?.toString() == 'null') ? null : safeLoggedUser['repCode']?.toString();
        final String? repName = (safeLoggedUser['repName']?.toString() == 'null') ? null : safeLoggedUser['repName']?.toString();
        final String? customerPhone = (safeLoggedUser['phone']?.toString() == 'null') ? null : safeLoggedUser['phone']?.toString();
        final String? customerEmail = (safeLoggedUser['email']?.toString() == 'null') ? null : safeLoggedUser['email']?.toString();
        final String? customerFullname = (safeLoggedUser['fullname']?.toString() == 'null') ? null : safeLoggedUser['fullname']?.toString();
        
        if (address == null) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('الرجاء إكمال بيانات العنوان.'), backgroundColor: kErrorColor));
            return false;
        }

        final bool isConsumer = (safeLoggedUser['role'] == 'consumer');
        final String ordersCollectionName = isConsumer ? "consumerorders" : "orders";
        final String usersCollectionName = isConsumer ? "consumers" : "users";
        final String cashbackFieldName = isConsumer ? "cashbackBalance" : "cashback";

        final List<Map<String, dynamic>> processedCheckoutOrders = [];
        for (var order in checkoutOrders) {
            Map<String, dynamic> processedOrder = Map<String, dynamic>.from(order);
            final List<dynamic> rawItems = processedOrder['items'] as List? ?? [];

            final List<Map<String, dynamic>> processedItems = [];
            for (var item in rawItems) {
                Map<String, dynamic> processedItem = Map<String, dynamic>.from(item);
                final double price = (processedItem['price'] as num?)?.toDouble() ?? 0.0;
                final bool isDeliveryFee = (processedItem['productId'] == 'DELIVERY_FEE' || (processedItem['isDeliveryFee'] ?? false));
                
                if (price <= 0.0 && !isDeliveryFee) processedItem['isGift'] = true;
                if (!isConsumer && isDeliveryFee) continue;
                
                processedItems.add({
                    ...processedItem,
                    'mainId': processedItem['mainId'],
                    'subId': processedItem['subId'], 
                    'mainCategoryId': processedItem['mainId'],
                    'subCategoryId': processedItem['subId'],
                });
            }
            processedOrder['items'] = processedItems;
            processedCheckoutOrders.add(processedOrder);
        }

        final Map<String, Map<String, dynamic>> groupedItems = {
            for (var order in processedCheckoutOrders) order['sellerId'] as String: order
        };
        
        if (!isConsumer) {
            final double? orderLat = buyerProvider.effectiveLat;
            final double? orderLng = buyerProvider.effectiveLng;
            for (final sellerId in groupedItems.keys) {
              final sellerOrder = groupedItems[sellerId]!;
              final items = (sellerOrder['items'] as List?)?.whereType<Map<String, dynamic>>().toList() ?? [];
              for (final item in items) {
                if (item['isGift'] == true) continue;
                List<String> freshZones = const [];
                String? freshStatus;
                try {
                  if (isBundleCheckoutLine(item)) {
                    final bid = bundleIdOfCheckoutLine(item);
                    final bSnap = await db.collection('sellerBundles').doc(bid).get();
                    if (bSnap.exists) {
                      final Map<String, dynamic> bData = bSnap.data() ?? {};
                      freshStatus = bData['status']?.toString();
                      final int remaining = (bData['remainingCount'] as num?)?.toInt() ?? 0;
                      final int held = (bData['heldCount'] as num?)?.toInt() ?? 0;
                      final int sellable = remaining - held < 0 ? 0 : remaining - held;
                      if (sellable < bundleCountOfCheckoutLine(item)) {
                        freshStatus = 'sold-out';
                      }
                      // Seller-registered region is the truth for bundles.
                      try {
                        final sSnap = await db.collection('sellers').doc(sellerId).get();
                        final raw = sSnap.data()?['deliveryAreas'];
                        if (raw is List && raw.isNotEmpty) {
                          freshZones = raw.map((e) => e.toString()).toList();
                        } else {
                          freshZones = readOfferZones(bData);
                        }
                      } catch (_) {
                        freshZones = readOfferZones(bData);
                      }
                    } else {
                      freshStatus = 'missing';
                    }
                  } else {
                    final offerSnap = await db.collection('productOffers').doc((item['offerId'] ?? '').toString()).get();
                    if (offerSnap.exists) {
                      final Map<String, dynamic> freshData = offerSnap.data() ?? {};
                      freshZones = readOfferZones(freshData);
                      freshStatus = freshData['status']?.toString();
                    }
                  }
                } catch (_) {}
                if (offerBlockedReason({'status': freshStatus}) != null) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${item['name'] ?? 'صنف'} لم يعد متاحًا (تم إيقاف العرض).')));
                  return false;
                }
                if (!await SellerGeo.isOfferVisibleByCoords(offerData: {'deliveryZones': freshZones}, buyerLat: orderLat, buyerLng: orderLng, context: OfferListContext.productOffers)) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${item['name'] ?? 'صنف'} غير قابل للتوصيل لمنطقتك.'), backgroundColor: kErrorColor));
                  return false;
                }
              }
            }
        }
        // إعادة التحقق من الهدايا لحظة إتمام الطلب (B2B فقط): إسقاط السطر
        // الميت بدليل قاطع، وإبقاء ما لا دليل عليه — الخادم
        // (createOrdersWithPromos) هو المرجع النهائي للمنح.
        final int droppedGifts = isConsumer ? 0 : await _dropStaleGiftItems(db, groupedItems);
        if (droppedGifts > 0 && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم تحديث الهدايا حسب حالة العروض الحالية.'), backgroundColor: kPrimaryColor));
        }
        double actualOrderTotal = 0.0;
        for(var order in processedCheckoutOrders) {
            for(var item in (order['items'] as List)) {
                if (!(item['isGift'] ?? false) && !(item['isDeliveryFee'] ?? false)) {
                     actualOrderTotal += ((item['price'] as num).toDouble() * (item['quantity'] as num).toDouble());
                }
            }
        }

        final double discountUsed = useCashback ? min(actualOrderTotal, currentCashback) : 0.0;
        final bool isGiftEligible = processedCheckoutOrders.any((order) => (order['items'] as List).any((item) => item['isGift'] == true));
        
        // تفعيل المعالجة الآمنة للعهدة اللوجستية وتأمين نقاط التأمين للتاجر والتاجر بالتجزئة
        final bool needsSecureProcessing = !isConsumer && (discountUsed > 0 || isGiftEligible);
        
        try {
            List<String> successfulOrderIds = [];
            final Map<String, String> orderIdBySeller = {};
            final Map<String, double> commissionRatesCache = {};
            final Map<String, String?> sellerPhonesCache = {};
            
            for (final sellerId in groupedItems.keys) {
                if (!isConsumer) {
                    final sellerSnap = await db.collection("sellers").doc(sellerId).get();
                    commissionRatesCache[sellerId] = (sellerSnap.data()?['commissionRate'] as num?)?.toDouble() ?? 0.0;
                }
                sellerPhonesCache[sellerId] = await _getSellerPhone(db, sellerId, isConsumer);
            }

            if (needsSecureProcessing) {
                // استدعاء السيرفر الإقليمي والـ Cloud Function المعتمدة لخصم وضبط عهدة الطلبات وهداياها
                // Test seam: secureOrdersHandler replaces the Cloud Function call in tests.
                    // (Cloud Function invoked in the else branch below when no test handler is given.)

                final List<Map<String, dynamic>> allOrdersData = [];
                for (final sellerId in groupedItems.keys) {
                    final sellerOrder = groupedItems[sellerId]!;
                    final List<Map<String, dynamic>> safeItems = List<Map<String, dynamic>>.from(sellerOrder['items']);
                    final double subtotalPrice = safeItems.fold(0.0, (sum, item) => (item['isGift'] ?? false) ? sum : sum + ((item['price'] as num).toDouble() * (item['quantity'] as num).toDouble()));
                    double discountPortion = actualOrderTotal > 0 ? (subtotalPrice / actualOrderTotal) * discountUsed : 0.0;
                    
                    allOrdersData.add(removeNullValues({
                        'sellerId': sellerId,
                        'sellerPhone': sellerPhonesCache[sellerId],
                        'items': safeItems,
                        'total': subtotalPrice,
                        'paymentMethod': paymentMethodString,
                        'status': 'new-order',
                        'orderDate': DateTime.now().toUtc().toIso8601String(),
                        'commissionRateSnapshot': commissionRatesCache[sellerId] ?? 0.0,
                        'customerNotes': trimmedNotes.isNotEmpty ? trimmedNotes : null,
                        'insurance_points': discountPortion,
                        'cashbackApplied': discountPortion, // تخصيص نقاط أمان للعهدة بشكل لوجستي معتمد
                        'isCashbackUsed': discountUsed > 0,
                        'isFinancialSettled': false,
                        'isCommissionProcessed': false,
                        'deliveryHandled': false,
                        'buyer': {
                            'id': safeLoggedUser['id'], 
                            'name': customerFullname, 
                            'phone': customerPhone,
                            'email': customerEmail, 
                            'address': address,
                            'lat': buyerProvider.effectiveLat,
                            'lng': buyerProvider.effectiveLng,
                            'repCode': repCode, 
                            'repName': repName
                        },
                    }));
                }

                // تمرير المعرفات والمصفوفات بالأسماء المطابقة تماماً لكود الـ Cloud Function المسترجع لضمان النجاح المالي
                final Map<String, dynamic> securePayload = removeNullValues({
                    'userId': safeLoggedUser['id'],
                    'ordersData': allOrdersData,
                    'cashbackToReserve': discountUsed, // نقاط التأمين / الكاش باك المراد حجزها وإدارتها بالسيرفر
                    // P0-3: binds this attempt to one server-side result.
                    'idempotencyKey': idempotencyKey ?? newCheckoutAttemptKey(),
                    'total_insurance_points': discountUsed,
                    'action': 'lock_assets',
                    'checkoutId': 'CH-${safeLoggedUser['id']}-${DateTime.now().millisecondsSinceEpoch}',
                });

                if (secureOrdersHandler != null) {
                    final ids = await secureOrdersHandler(securePayload);
                    successfulOrderIds.addAll(ids);
                    for (int i = 0; i < ids.length && i < allOrdersData.length; i++) {
                      final sid = (allOrdersData[i]['sellerId'] ?? '').toString();
                      if (sid.isNotEmpty) orderIdBySeller[sid] = ids[i];
                    }
                } else {
                    final HttpsCallable callable = FirebaseFunctions.instanceFor(region: 'us-central1')
                        .httpsCallable('createOrdersWithPromos');

                    final result = await callable.call(securePayload);
                    if (result.data != null && result.data['orderIds'] is List) {
                    successfulOrderIds.addAll(List<String>.from(result.data['orderIds']));
                    for (int i = 0; i < successfulOrderIds.length && i < allOrdersData.length; i++) {
                      final sid = (allOrdersData[i]['sellerId'] ?? '').toString();
                      if (sid.isNotEmpty) orderIdBySeller.putIfAbsent(sid, () => successfulOrderIds[i]);
                    }
                    }
                }
            } else {
                // المعالجة المباشرة العادية للعمليات النقدية أو طلبات المستهلكين (Firebase Direct)
                for (final sellerId in groupedItems.keys) {
                    final sellerOrder = groupedItems[sellerId]!;
                    final List<Map<String, dynamic>> allPaidItems = List<Map<String, dynamic>>.from(sellerOrder['items']);
                    double subtotalPrice = allPaidItems.fold(0.0, (sum, item) => (item['isGift'] ?? false) ? sum : sum + ((item['price'] as num).toDouble() * (item['quantity'] as num).toDouble()));
                    double discountPortion = actualOrderTotal > 0 ? (subtotalPrice / actualOrderTotal) * discountUsed : 0.0;

                    Map<String, dynamic> orderData = isConsumer ? {
                        'customerId': safeLoggedUser['id'], 'customerName': customerFullname,
                        'customerPhone': customerPhone, 'customerAddress': address,
                        'deliveryLocation': {
                          'lat': buyerProvider.effectiveLat,
                          'lng': buyerProvider.effectiveLng,
                          'isGpsLocation': buyerProvider.isUsingSessionLocation,
                        },
                        'supermarketId': sellerId, 
                        'supermarketName': sellerOrder['sellerName'],
                        'supermarketPhone': sellerPhonesCache[sellerId],
                        'customerNotes': trimmedNotes.isNotEmpty ? trimmedNotes : null,
                        'items': allPaidItems,
                        'subtotalPrice': subtotalPrice,
                        'finalAmount': subtotalPrice - discountPortion,
                        'paymentMethod': paymentMethodString, 'status': 'new-order',
                        'orderDate': FieldValue.serverTimestamp(),
                    } : {
                        'buyer': {
                          'id': safeLoggedUser['id'], 'name': customerFullname, 'phone': customerPhone, 'address': address,
                          'lat': buyerProvider.effectiveLat, 'lng': buyerProvider.effectiveLng, 'repCode': repCode,
                          'repName': repName,
                        },
                        'sellerId': sellerId, 
                        'sellerPhone': sellerPhonesCache[sellerId],
                        'items': allPaidItems,
                        'total': subtotalPrice,
                        'paymentMethod': paymentMethodString,
                        'status': 'new-order', 'orderDate': FieldValue.serverTimestamp(),
                        'commissionRate': commissionRatesCache[sellerId] ?? 0.0,
                        'customerNotes': trimmedNotes.isNotEmpty ? trimmedNotes : null,
                        'insurance_points': discountPortion, // نقاط التأمين لضمان النقل الآمن
                        'isCashbackUsed': discountUsed > 0,
                        'isFinancialSettled': false,
                        'isCommissionProcessed': false,
                        'deliveryHandled': false,
                    };
                    
                    final docRef = await db.collection(ordersCollectionName).add(removeNullValues(orderData));
                    successfulOrderIds.add(docRef.id);
                    orderIdBySeller[sellerId] = docRef.id;
                    await docRef.update({'orderId': docRef.id});
                }

                if (discountUsed > 0 && successfulOrderIds.isNotEmpty) {
                    await db.collection(usersCollectionName).doc(safeLoggedUser['id']).update({
                        cashbackFieldName: currentCashback - discountUsed
                    });
                }
            }

            try {
              await holdBundleLines(
                db: db,
                orderIdBySeller: orderIdBySeller,
                groupedItems: groupedItems,
                bundleHoldCaller: bundleHoldCaller,
              );
            } catch (holdError) {
              for (final oid in orderIdBySeller.values) {
                try {
                  await db.collection(ordersCollectionName).doc(oid).update({'status': 'cancelled'});
                } catch (_) {}
              }
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حجز الباقة: $holdError'), backgroundColor: kErrorColor));
              return false;
            }

            if (successfulOrderIds.isNotEmpty) {
                // تتبع وتوثيق التحويلات عبر SDK الخاص بفيسبوك
                try {
                    facebookAppEvents.logPurchase(
                        amount: finalTotalAmount,
                        currency: "EGP",
                        parameters: {
                            'order_ids': successfulOrderIds.join(','),
                            'is_consumer': isConsumer.toString(),
                        },
                    );
                } catch (fbError) {
                    debugPrint('Facebook Event Error: $fbError');
                }

                // Phase 1 telemetry (fire-and-forget, never blocks checkout).
                AnalyticsService.logEvent(
                    eventName: AnalyticsEvents.orderPlaced,
                    eventData: AnalyticsEventBuilder.orderPlaced(
                        orderIds: successfulOrderIds,
                        itemsCount: processedCheckoutOrders.fold<int>(
                            0,
                            (sum, o) => sum + (o['items'] as List).fold<int>(0, (s, i) => s + (((i as Map)['quantity'] as num?)?.toInt() ?? 0))),
                        totalAmount: actualOrderTotal,
                        role: isConsumer ? 'consumer' : 'buyer'),
                    clientEventId: 'ord-${successfulOrderIds.first}');
                buyerProvider.clearSessionLocation();
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('✅ تم تأكيد العهدة وإرسال الطلب!'), backgroundColor: kPrimaryColor));
                return true;
            }
            return false;
        } catch (e) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('❌ فشل في تأمين العهدة: $e'), backgroundColor: kErrorColor));
            return false;
        }
    }
}
