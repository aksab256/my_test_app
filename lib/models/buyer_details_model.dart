// lib/models/buyer_details_model.dart
import 'package:my_test_app/utils/buyer_share.dart';

class BuyerDetailsModel {
  final String name;
  final String phone;
  final String address; // يُستخدم كـ 'عنوان التوصيل' في الـ HTML

  /// Buyer pickup coordinates saved with the order (B2B: buyer.lat/lng,
  /// B2C: deliveryLocation.lat/lng). Null when the order has none —
  /// never fall back to the seller device location.
  final double? lat;
  final double? lng;

  BuyerDetailsModel({
    required this.name,
    required this.phone,
    required this.address,
    this.lat,
    this.lng,
  });

  factory BuyerDetailsModel.fromMap(Map<String, dynamic> data) {
    return BuyerDetailsModel(
      // ⭐️ يتم استخدام حقل 'name' في الجافاسكريبت ⭐️
      name: data['name'] ?? 'اسم غير متوفر',
      // ⭐️ يتم استخدام حقل 'phone' في الجافاسكريبت ⭐️
      phone: data['phone'] ?? 'هاتف غير متوفر',
      // ⭐️ يتم استخدام حقل 'address' في الجافاسكريبت ⭐️
      address: data['address'] ?? 'عنوان غير متوفر',
      lat: parseBuyerCoord(data['lat'] ?? data['latitude']),
      lng: parseBuyerCoord(data['lng'] ?? data['longitude']),
    );
  }
}
