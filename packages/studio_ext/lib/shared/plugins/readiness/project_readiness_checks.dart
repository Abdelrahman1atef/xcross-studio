// studio: 052 — offline project-level Flutter/SwiftPM compatibility checks.
import 'dart:io';

import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/src/shared/plugins/package_swift_draft.dart';
import 'package:yaml/yaml.dart';

final class ReadinessCheck {
  const ReadinessCheck({
    required this.id,
    required this.level,
    required this.message,
    this.hint,
    this.command,
  });
  final String id;
  final String level;
  final String message;
  final String? hint;
  final String? command;

  Map<String, Object?> toJson() => {
    'id': id,
    'level': level,
    'message': message,
    'hint': hint,
    'command': command,
  };
}

final class ProjectReadinessChecks {
  const ProjectReadinessChecks({required this.fileSystem, required this.paths});
  final HostFileSystemInterface fileSystem;
  final p.Context paths;

  List<ReadinessCheck> inspect(
    String project, {
    String? flutterVersion,
    String? installedFlutterVersion,
    Iterable<int> pluginMinimums = const [],
  }) {
    final result = <ReadinessCheck>[];
    final pubspecFile = fileSystem.file(paths.join(project, 'pubspec.yaml'));
    final Map<Object?, Object?> pubspec;
    try {
      final decoded = pubspecFile.existsSync()
          ? loadYaml(pubspecFile.readAsStringSync())
          : const <Object?, Object?>{};
      pubspec = decoded is Map<Object?, Object?> ? decoded : const {};
    } on Object {
      return const [
        ReadinessCheck(
          id: 'pubspec',
          level: 'warning',
          message: 'pubspec.yaml could not be read',
        ),
      ];
    }
    final declared = declaredFlutterSdk(project)?.version;
    final version = flutterVersion ?? installedFlutterVersion ?? declared;
    if (version == null) {
      result.add(
        const ReadinessCheck(
          id: 'flutter_version',
          level: 'info',
          message: 'Flutter version is unknown',
        ),
      );
    } else {
      final majorMinor = _version(version);
      final level = majorMinor == null || majorMinor < 327
          ? 'warning'
          : majorMinor >= 344
          ? 'ok'
          : 'info';
      result.add(
        ReadinessCheck(
          id: 'flutter_version',
          level: level,
          message: majorMinor == null || majorMinor < 327
              ? 'SwiftPM is not available on Flutter $version.'
              : majorMinor >= 344
              ? 'SwiftPM is the default on Flutter $version.'
              : 'SwiftPM is opt-in on Flutter $version; it is the default from 3.44.',
        ),
      );
    }
    final flutterConfig = pubspec['flutter'];
    final config = flutterConfig is Map<Object?, Object?>
        ? flutterConfig['config']
        : null;
    final configMap = config is Map<Object?, Object?>
        ? config
        : const <Object?, Object?>{};
    if (configMap['enable-swift-package-manager'] == false) {
      result.add(
        const ReadinessCheck(
          id: 'spm_opt_out',
          level: 'warning',
          message: 'Swift Package Manager is disabled in pubspec.yaml',
        ),
      );
    }
    if ((configMap['disable-swift-package-manager'] == true ||
            (flutterConfig is Map &&
                flutterConfig['disable-swift-package-manager'] == true)) &&
        (_version(version ?? '') ?? 0) >= 335) {
      result.add(
        const ReadinessCheck(
          id: 'spm_opt_out',
          level: 'error',
          message:
              'Legacy SwiftPM opt-out is not supported on Flutter 3.35 or newer',
        ),
      );
    }
    if (flutterConfig is Map<Object?, Object?> &&
        flutterConfig['module'] is Map<Object?, Object?>) {
      result.add(
        const ReadinessCheck(
          id: 'add_to_app',
          level: 'warning',
          message:
              'This is a Flutter add-to-app module; iOS plugin integration has extra requirements',
        ),
      );
    }
    final podfile = fileSystem.file(paths.join(project, 'ios', 'Podfile'));
    if (podfile.existsSync()) {
      final pods = {
        for (final match in RegExp(
          r'''^[ \t]*pod[ \t]*(?:\([ \t]*|[ \t]+)['"]([^'"]+)['"]''',
          multiLine: true,
        ).allMatches(podfile.readAsStringSync()))
          match.group(1)!,
      };
      if (pods.isNotEmpty) {
        final unmapped = pods.where((pod) => knownPackageFor(pod) == null);
        result.add(
          ReadinessCheck(
            id: 'app_level_pods',
            level: unmapped.isEmpty ? 'info' : 'warning',
            message:
                'ios/Podfile declares ${pods.join(', ')}; Studio does not build app-level pods',
            hint: unmapped.isEmpty
                ? null
                : 'No known Swift package for ${unmapped.join(', ')}.',
          ),
        );
      }
    }
    final deployment = _deploymentTarget(project);
    final flutterMin = (_version(version ?? '') ?? 0) >= 347 ? 15 : null;
    final pluginMin = pluginMinimums.fold<int?>(
      null,
      (highest, current) =>
          highest == null || current > highest ? current : highest,
    );
    final requiredMin = [?flutterMin, ?pluginMin].fold<int?>(
      null,
      (highest, current) =>
          highest == null || current > highest ? current : highest,
    );
    if (requiredMin != null &&
        (deployment == null || deployment < requiredMin)) {
      result.add(
        ReadinessCheck(
          id: 'minimum_ios',
          level: 'warning',
          message:
              'iOS deployment target ${deployment ?? 'is unknown'} is below the required iOS $requiredMin',
        ),
      );
    }
    final pbx = fileSystem.file(
      paths.join(project, 'ios', 'Runner.xcodeproj', 'project.pbxproj'),
    );
    if (pbx.existsSync()) {
      final migrated = pbx.readAsStringSync().contains(
        'FlutterGeneratedPluginSwiftPackage',
      );
      result.add(
        ReadinessCheck(
          id: 'xcode_integration',
          level: migrated ? 'ok' : 'info',
          message: migrated
              ? 'Xcode project contains Flutter Swift package integration'
              : 'Xcode project has not recorded Flutter Swift package integration',
        ),
      );
    }
    if ((_version(version ?? '') ?? 0) >= 350 &&
        _usesLegacyDesignLibraries(project)) {
      result.add(
        const ReadinessCheck(
          id: 'design_libraries',
          level: 'info',
          message:
              'Flutter material.dart and cupertino.dart are deprecated; run dart fix to review migration.',
          command: 'dart fix --dry-run --code=migrate_design_widgets',
        ),
      );
    }
    return result;
  }

  bool _usesLegacyDesignLibraries(String project) {
    final lib = fileSystem.directory(paths.join(project, 'lib'));
    if (!lib.existsSync()) return false;
    return lib.listSync(recursive: true, followLinks: false).any((entity) {
      if (entity is! File || !entity.path.endsWith('.dart')) return false;
      return RegExp(
        r'''import\s+['"]package:flutter/(?:material|cupertino)\.dart['"]''',
      ).hasMatch(entity.readAsStringSync());
    });
  }

  ({String version, String source})? declaredFlutterSdk(String project) {
    final fvmrc = fileSystem.file(paths.join(project, '.fvmrc'));
    if (fvmrc.existsSync()) {
      try {
        final json = _yamlMap(loadYaml(fvmrc.readAsStringSync()));
        if (json['flutter'] case final String flutter) {
          return (version: flutter, source: '.fvmrc');
        }
        if (json['flutterSdkVersion'] case final String flutter) {
          return (version: flutter, source: '.fvmrc');
        }
      } on Object {
        /* ignore malformed local hint */
      }
      final match = RegExp(
        r'''"flutter"\s*:\s*"([^"]+)"''',
      ).firstMatch(fvmrc.readAsStringSync());
      if (match != null) return (version: match.group(1)!, source: '.fvmrc');
    }
    final config = fileSystem.file(
      paths.join(project, '.fvm', 'fvm_config.json'),
    );
    if (config.existsSync()) {
      try {
        final json = _yamlMap(loadYaml(config.readAsStringSync()));
        if (json['flutterSdkVersion'] case final String version) {
          return (version: version, source: '.fvm/fvm_config.json');
        }
      } on Object {
        /* ignore malformed local hint */
      }
    }
    return null;
  }

  int? _deploymentTarget(String project) {
    final pbx = fileSystem.file(
      paths.join(project, 'ios', 'Runner.xcodeproj', 'project.pbxproj'),
    );
    if (!pbx.existsSync()) return null;
    final match = RegExp(
      r'IPHONEOS_DEPLOYMENT_TARGET\s*=\s*(\d+)',
    ).firstMatch(pbx.readAsStringSync());
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  int? _version(String value) {
    final match = RegExp(r'^(\d+)\.(\d+)').firstMatch(value);
    if (match == null) return null;
    return int.parse(match.group(1)!) * 100 + int.parse(match.group(2)!);
  }

  Map<String, Object?> _yamlMap(Object? value) => value is Map
      ? {for (final entry in value.entries) entry.key.toString(): entry.value}
      : const {};
}
