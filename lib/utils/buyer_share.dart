// lib/utils/buyer_share.dart
// Pure-Dart helpers for sharing one order's buyer handover data over WhatsApp.
// No Flutter dependency — unit-testable. Used by the seller orders screen.
//
// Contract:
// - Coordinates come ONLY from the buyer's saved order data, never from the
//   seller device location.
// - [buyerMapsUrl] returns null when coordinates are missing/invalid so the
//   caller can explain that instead of fabricating a link.
// - [buildBuyerShareMessage] always describes the SAME single order whose
//   name/phone/coords were passed in.

/// Parses a Firestore coordinate value (num or numeric String) to double.
/// Returns null for anything else (null, booleans, garbage strings).
double? parseBuyerCoord(dynamic value) {
  if (value is num) return value.toDouble();
  if (value is String) {
    final parsed = double.tryParse(value.trim());
    return parsed;
  }
  return null;
}

/// True only for real, usable buyer coordinates.
/// Rejects null, NaN/infinite, out-of-range values, and the (0, 0) default
/// that models use when no location was saved.
bool isValidBuyerCoords(double? lat, double? lng) {
  if (lat == null || lng == null) return false;
  if (lat.isNaN || lng.isNaN || lat.isInfinite || lng.isInfinite) return false;
  if (lat < -90.0 || lat > 90.0) return false;
  if (lng < -180.0 || lng > 180.0) return false;
  if (lat == 0.0 && lng == 0.0) return false;
  return true;
}

/// Tappable Google Maps link for the BUYER's saved coordinates.
/// Returns null when there are no valid coordinates — never a fake link.
String? buyerMapsUrl(double? lat, double? lng) {
  if (!isValidBuyerCoords(lat, lng)) return null;
  return 'https://www.google.com/maps/search/?api=1&query=$lat,$lng';
}

/// Placeholder texts used across the app when a buyer phone was never saved.
const List<String> _missingPhoneMarkers = <String>[
  '',
  'null',
  'هاتف غير متوفر',
  'غير متوفر',
  'غير معروف',
];

/// True when [phone] is a real buyer number worth sharing.
bool hasUsableBuyerPhone(String phone) {
  final trimmed = phone.trim();
  if (_missingPhoneMarkers.contains(trimmed)) return false;
  // A lone '+' or non-digit garbage is not a dialable number.
  final digits = trimmed.replaceAll(RegExp(r'\D'), '');
  return digits.isNotEmpty;
}

/// Builds a dialable `tel:` URI for the BUYER's order phone.
/// Returns null when the phone is missing or unusable, so the caller can
/// hide/disable the call button instead of dialing nothing.
Uri? buyerTelUri(String phone) {
  if (!hasUsableBuyerPhone(phone)) return null;
  final dialable = phone.trim().replaceAll(RegExp(r'[^\d+]'), '');
  if (dialable.replaceAll('+', '').isEmpty) return null;
  return Uri(scheme: 'tel', path: dialable);
}

/// Builds the exact Arabic handover message for ONE order.
/// When coordinates are missing/invalid, the location section explains that
/// instead of carrying a link — never a wrong location.
String buildBuyerShareMessage({
  required String name,
  required String phone,
  double? lat,
  double? lng,
}) {
  final url = buyerMapsUrl(lat, lng);
  final locationSection =
      url ?? 'غير متوفر — لا توجد إحداثيات محفوظة لهذا الطلب';
  return 'بيانات المشتري\n\n'
      'الاسم: $name\n\n'
      'رقم الهاتف: $phone\n\n'
      'موقع الاستلام:\n$locationSection';
}
