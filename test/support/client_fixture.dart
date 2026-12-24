import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Resolves the generated client's Spry dependency from the checkout under test.
Future<void> writeLocalSpryOverride(String pkgDir) async {
  final file = File(p.join(pkgDir, 'pubspec_overrides.yaml'));
  await file.parent.create(recursive: true);
  await file.writeAsString('''
dependency_overrides:
  spry:
    path: ${jsonEncode(p.normalize(p.absolute('.')))}
''');
}
