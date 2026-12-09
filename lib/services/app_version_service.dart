// lib/services/app_version_service.dart
//
// Installed-app version helpers for the force-update gate.
//
// The single source of truth for the installed build number is the OS
// package itself (read via package_info_plus), never a hand-maintained
// constant: a stale constant either forces the new build to update itself
// or lets old builds slip by.

import 'package:package_info_plus/package_info_plus.dart';

/// Parses an installed build-number string into a positive int.
/// Returns 0 for missing/malformed values; callers treat 0 as "unknown".
int parseBuildNumber(String raw) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed <= 0) return 0;
  return parsed;
}

/// Installed build number, or null when it cannot be determined
/// (fail-open: an unknown build must never trigger a forced update).
Future<int?> installedBuildNumber() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final parsed = parseBuildNumber(info.buildNumber);
    return parsed == 0 ? null : parsed;
  } catch (_) {
    return null;
  }
}

/// Installed `version+build` label for display/telemetry, e.g. `1.1.4+36`.
/// Falls back to `'unknown'` when the platform values are unavailable.
Future<String> installedAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final version = info.version.trim();
    final build = parseBuildNumber(info.buildNumber);
    if (version.isEmpty || build == 0) return 'unknown';
    return '$version+$build';
  } catch (_) {
    return 'unknown';
  }
}
