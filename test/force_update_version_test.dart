import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_test_app/services/app_version_service.dart';
import 'package:package_info_plus/package_info_plus.dart';

// Guards the force-update gate against build-number drift: the comparison
// value must always come from the installed OS package (never a
// hand-maintained constant), and pubspec must carry a parseable `+N` suffix
// so release tooling stays in sync with what the gate will report.
int _pubspecBuildNumber() {
  final lines = File('pubspec.yaml').readAsLinesSync();
  final versionLine = lines.firstWhere(
    (line) => line.trim().startsWith('version:'),
    orElse: () => throw StateError('version: line missing in pubspec.yaml'),
  );
  final match = RegExp(r'version:\s*\S+\+(\d+)').firstMatch(versionLine);
  if (match == null) {
    throw StateError('cannot parse build number from "$versionLine"');
  }
  return int.parse(match.group(1)!);
}

String _mainSource() => File('lib/main.dart').readAsStringSync();

void main() {
  group('parseBuildNumber', () {
    test('parses plain build numbers', () {
      expect(parseBuildNumber('36'), 36);
      expect(parseBuildNumber(' 36 '), 36);
    });

    test('maps missing/malformed values to 0 (unknown)', () {
      expect(parseBuildNumber(''), 0);
      expect(parseBuildNumber('abc'), 0);
      expect(parseBuildNumber('1.1.4'), 0);
      expect(parseBuildNumber('0'), 0);
      expect(parseBuildNumber('-3'), 0);
    });
  });

  group('installedBuildNumber', () {
    test('reads the build number from the OS package', () async {
      PackageInfo.setMockInitialValues(
        appName: 'my_test_app',
        packageName: 'com.example.my_test_app',
        version: '1.1.4',
        buildNumber: '36',
        buildSignature: 'test',
      );
      expect(await installedBuildNumber(), 36);
    });

    test('unknown when the platform value is malformed', () async {
      PackageInfo.setMockInitialValues(
        appName: 'my_test_app',
        packageName: 'com.example.my_test_app',
        version: '1.1.4',
        buildNumber: 'not-a-number',
        buildSignature: 'test',
      );
      // Fail-open: the gate must skip the update instead of forcing it.
      expect(await installedBuildNumber(), isNull);
    });
  });

  group('no hardcoded build constant', () {
    test('main.dart no longer pins a manual build number', () {
      final src = _mainSource();
      expect(
        RegExp(r'static const int currentBuildNumber\s*=\s*\d+')
            .hasMatch(src),
        isFalse,
        reason:
            'force-update must read the installed build at runtime, not a const',
      );
      expect(src.contains('installedBuildNumber()'), isTrue);
    });

    test('pubspec carries the release build number', () {
      expect(_pubspecBuildNumber(), 36);
    });
  });
}
