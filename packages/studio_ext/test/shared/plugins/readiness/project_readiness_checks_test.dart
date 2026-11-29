// studio: 052 — project-level SwiftPM compatibility checks.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/project_readiness_checks.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

void main() {
  late Directory temp;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;

  setUp(() => temp = Directory.systemTemp.createTempSync('spm_checks_'));
  tearDown(() => temp.deleteSync(recursive: true));

  void write(String relative, String value) {
    File(paths.join(temp.path, relative))
      ..createSync(recursive: true)
      ..writeAsStringSync(value);
  }

  Set<String> ids(String? version) => {
    for (final check in ProjectReadinessChecks(
      fileSystem: fs,
      paths: paths,
    ).inspect(temp.path, flutterVersion: version))
      check.id,
  };

  test('AC-052-5 Flutter versions and FVM declarations', () {
    write('pubspec.yaml', 'name: sample\n');
    expect(ids('3.26.0'), contains('flutter_version'));
    expect(ids('3.44.0'), contains('flutter_version'));
    File(paths.join(temp.path, '.fvmrc'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{"flutter":"3.44.0"}');
    expect(
      ProjectReadinessChecks(
        fileSystem: fs,
        paths: paths,
      ).inspect(temp.path).single.message,
      contains('3.44.0'),
    );
  });

  test(
    'AC-052-5 opt-out, add-to-app, Podfile, minimum and Xcode integration',
    () {
      write('pubspec.yaml', '''name: sample
flutter:
  config:
    enable-swift-package-manager: false
    disable-swift-package-manager: true
  module:
    androidX: true
''');
      write('ios/Podfile', "pod 'AppPod'\n");
      write('ios/Runner.xcodeproj/project.pbxproj', '''
IPHONEOS_DEPLOYMENT_TARGET = 14;
/* FlutterGeneratedPluginSwiftPackage */
''');
      final checks = ProjectReadinessChecks(
        fileSystem: fs,
        paths: paths,
      ).inspect(temp.path, flutterVersion: '3.47.0', pluginMinimums: [16]);
      expect(
        checks.map((check) => check.id),
        containsAll([
          'spm_opt_out',
          'add_to_app',
          'app_level_pods',
          'minimum_ios',
          'xcode_integration',
        ]),
      );
      expect(
        checks
            .where((check) => check.id == 'spm_opt_out')
            .map((check) => check.level),
        ['warning', 'error'],
      );
    },
  );

  test(
    'AC-052-5 Flutter 3.50 legacy design libraries remain informational',
    () {
      write('pubspec.yaml', 'name: sample\n');
      write('lib/home.dart', "import 'package:flutter/material.dart';\n");
      final check = ProjectReadinessChecks(fileSystem: fs, paths: paths)
          .inspect(temp.path, flutterVersion: '3.50.0')
          .singleWhere((item) => item.id == 'design_libraries');
      expect(check.level, 'info');
      expect(check.command, contains('dart fix --dry-run'));
    },
  );

  test('AC-052-5 valid project settings avoid blocker checks', () {
    write(
      'pubspec.yaml',
      'name: sample\nflutter:\n  config:\n    enable-swift-package-manager: true\n',
    );
    write(
      'ios/Podfile',
      "flutter_install_all_ios_pods(File.dirname(__FILE__))\n# pod 'Example'\n",
    );
    write(
      'ios/Runner.xcodeproj/project.pbxproj',
      'IPHONEOS_DEPLOYMENT_TARGET = 16;\n',
    );
    final checks = ProjectReadinessChecks(fileSystem: fs, paths: paths);
    final clean = checks.inspect(
      temp.path,
      flutterVersion: '3.47.0',
      pluginMinimums: [16],
    );
    expect(
      {for (final item in clean) item.id: item.level},
      {'flutter_version': 'ok', 'xcode_integration': 'info'},
    );
    final older = checks.inspect(temp.path, flutterVersion: '3.26.0');
    expect(older.first.level, 'warning');
  });
}
