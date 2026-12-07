// lib/utils/manufacturer_filter.dart
//
// Pure-Dart helper for the companies filter on product lists.
// Firestore `products` docs link to `manufacturers` via `manufacturerId`.
// Old / Excel-imported products may have a null or missing `manufacturerId`:
// they must stay visible under "ALL" and be excluded only when a specific
// company is selected. Centralizing the rule here keeps the grid crash-free
// (no `doc['manufacturerId']` throw on missing fields) and testable.

/// Returns the raw `manufacturerId` or null when absent/empty.
String? manufacturerIdOf(Map<String, dynamic> data) {
  final v = data['manufacturerId'];
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

/// True when [filter] is "show all" (null, empty, or 'ALL').
bool isShowAllManufacturers(String? filter) {
  if (filter == null) return true;
  final s = filter.trim();
  return s.isEmpty || s == 'ALL';
}

/// Whether a product row passes the companies filter.
/// - show-all -> always true (keeps legacy products without a company).
/// - specific id -> true only when the product's manufacturerId equals it.
bool matchesManufacturerFilter(
  Map<String, dynamic> productData,
  String? manufacturerFilter,
) {
  if (isShowAllManufacturers(manufacturerFilter)) return true;
  return manufacturerIdOf(productData) == manufacturerFilter!.trim();
}
