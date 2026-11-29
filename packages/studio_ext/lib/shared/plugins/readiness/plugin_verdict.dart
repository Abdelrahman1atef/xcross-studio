// studio: 052 — apply Flutter's Package.swift rule to a locked package.
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/locked_plugin_resolver.dart';
import 'package:yaml/yaml.dart';

final class PluginVerdict {
  const PluginVerdict({
    required this.spm,
    required this.reason,
    this.frameworkDependency,
    this.iosMinimum,
    this.podAliases,
  });

  final String spm;
  final String reason;
  final bool? frameworkDependency;
  final int? iosMinimum;
  final List<String>? podAliases;

  Map<String, Object?> toJson() => {
    'spm': spm,
    'reason': reason,
    'frameworkDependency': frameworkDependency,
    'iosMinimum': iosMinimum == null ? null : 'iOS $iosMinimum',
  };
}

/// Determines whether Flutter can consume the package through SwiftPM.
PluginVerdict inspectPluginPackage(
  HostFileSystemInterface fileSystem,
  p.Context paths,
  LockedPackage package,
) => _inspect(fileSystem, paths, package);

/// Whether the package declares native iOS code, without reading its manifest.
bool declaresNativeIosPlugin(
  HostFileSystemInterface fileSystem,
  p.Context paths,
  LockedPackage package,
) => _inspect(fileSystem, paths, package, declarationOnly: true).spm == 'yes';

PluginVerdict _inspect(
  HostFileSystemInterface fileSystem,
  p.Context paths,
  LockedPackage package, {
  bool declarationOnly = false,
}) {
  if (package.root == null) {
    return const PluginVerdict(
      spm: 'unknown',
      reason: 'package is not in the local pub cache',
    );
  }
  final pubspecFile = fileSystem.file(
    paths.join(package.root!, 'pubspec.yaml'),
  );
  if (!pubspecFile.existsSync()) {
    return const PluginVerdict(
      spm: 'unknown',
      reason: 'cached package has no pubspec.yaml',
    );
  }
  final pubspec = _asMap(loadYaml(pubspecFile.readAsStringSync()));
  final flutter = pubspec['flutter'];
  if (flutter is! Map || flutter['plugin'] is! Map) {
    return const PluginVerdict(
      spm: 'no',
      reason: 'package does not declare an iOS plugin',
    );
  }
  final plugin = flutter['plugin'] as Map;
  final platforms = plugin['platforms'];
  if (platforms is! Map || platforms['ios'] == null) {
    return const PluginVerdict(
      spm: 'no',
      reason: 'no iOS platform is declared',
    );
  }
  final ios = platforms['ios'];
  if (ios is! Map || (ios['pluginClass'] == null && ios['ffiPlugin'] != true)) {
    return const PluginVerdict(
      spm: 'no',
      reason: 'iOS platform has no native plugin implementation',
    );
  }
  if (declarationOnly) {
    return const PluginVerdict(spm: 'yes', reason: 'declares native iOS code');
  }
  final platformFolder = package.sharedDarwinSource ? 'darwin' : 'ios';
  final manifest = paths.join(
    package.root!,
    platformFolder,
    package.name,
    'Package.swift',
  );
  if (!fileSystem.file(manifest).existsSync()) {
    return PluginVerdict(
      spm: 'no',
      reason: 'no $platformFolder/${package.name}/Package.swift',
    );
  }
  final contents = fileSystem.file(manifest).readAsStringSync();
  return PluginVerdict(
    spm: 'yes',
    reason: 'has $platformFolder/${package.name}/Package.swift',
    frameworkDependency: swiftManifestUsesFlutterFramework(contents),
    podAliases: swiftManifestPodAliases(contents),
    iosMinimum: swiftManifestIosMinimum(contents),
  );
}

bool swiftManifestUsesFlutterFramework(String contents) =>
    RegExp(r'\.product\s*\(\s*name:\s*"FlutterFramework"').hasMatch(contents);

int? swiftManifestIosMinimum(String contents) {
  final minimum = RegExp(
    r'\.iOS\s*\(\s*(?:\.v(\d+)|"(\d+)"|"(\d+)\.\d+")\s*\)',
  ).firstMatch(contents);
  return minimum == null
      ? null
      : int.tryParse(minimum.group(1) ?? minimum.group(2) ?? minimum.group(3)!);
}

Map<String, Object?> _asMap(Object? value) => value is Map
    ? {for (final entry in value.entries) entry.key.toString(): entry.value}
    : const {};

List<String> swiftManifestPodAliases(String contents) => [
  for (final match in RegExp(
    r'''\.package\s*\(\s*name:\s*["']pod-([^"']+)["']''',
  ).allMatches(contents))
    match.group(1)!,
];
