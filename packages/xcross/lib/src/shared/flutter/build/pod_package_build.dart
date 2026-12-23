import 'package:meta/meta.dart';
import 'package:xcross/src/shared/diagnostics/xcross_diagnostics.dart';
import 'package:xcross/src/shared/errors/errors.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_report.dart';
import 'package:xcross/src/shared/flutter/build/ios_deployment_target.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugins.dart';

/// The converted pod packages prepared for one Flutter build.
@internal
final class PodPackageBuild {
  const PodPackageBuild({
    required this.packages,
    required this.modules,
    required this.fingerprint,
    this.reports = const [],
    this.warnings = const [],
  });

  /// Pod name to local Swift package directory.
  final Map<String, String> packages;

  /// Pod name to Swift module name, used while drafting plugin packages.
  final Map<String, String> modules;

  /// Stable identity of resolved pod versions, converter settings and output.
  final String fingerprint;

  /// One report per plugin a pod leaves out (plan §12.1).
  final List<PodReport> reports;

  /// Resolver notes such as `pod.lock_stale`.
  final List<String> warnings;
}

/// Plan §3.5: what a failed `swift build` means for converted pods.
@internal
abstract final class PodBuildFallback {
  /// The converted pod [output] names: through its staged alias
  /// (`Packages/pod-<Pod>/`) or its cache folder; null when none is named.
  static String? failedPod(String output, Map<String, String> podPackages) {
    if (podPackages.isEmpty) return null;
    final text = output.replaceAll(r'\', '/');
    for (final match in RegExp(r'/pod-([A-Za-z0-9_.+-]+)/').allMatches(text)) {
      if (podPackages.containsKey(match.group(1))) return match.group(1);
    }
    for (final MapEntry(key: pod, value: path) in podPackages.entries) {
      if (text.contains('${path.replaceAll(r'\', '/')}/')) return pod;
    }
    // SwiftPM names a package by its lowercased identity: 'pod-objectbox'.
    final lower = text.toLowerCase();
    for (final pod in podPackages.keys) {
      if (lower.contains("'pod-${pod.toLowerCase()}'")) return pod;
    }
    return null;
  }

  /// [pod] and every converted pod whose manifest ([read] by package
  /// folder) depends on it, directly or through other pods.
  static Set<String> podsNeeding(
    String pod,
    Map<String, String> podPackages,
    String? Function(String packagePath) read,
  ) {
    final needing = {pod};
    var grew = true;
    while (grew) {
      grew = false;
      for (final MapEntry(key: other, value: path) in podPackages.entries) {
        if (needing.contains(other)) continue;
        final manifest = read(path);
        if (manifest != null && usesAny(manifest, needing)) {
          needing.add(other);
          grew = true;
        }
      }
    }
    return needing;
  }

  /// Whether a manifest depends on any of [pods].
  static bool usesAny(String manifest, Set<String> pods) =>
      pods.any((pod) => manifest.contains('"pod-$pod"'));

  /// Plan §3.5 step 3: a distribution build does not leave plugins out; it
  /// stops with the pod, the first compiler error and the skip hint. Null
  /// when the build may fall back.
  static XcrossError? strictStop(
    String pod,
    String firstError, {
    required bool distribution,
  }) => distribution
      ? codedError(
          XcrossCodes.podCompileFailed,
          'Pod "$pod" failed to compile: $firstError',
          hint:
              'Distribution builds do not leave plugins out. Fix the pod, or '
              'set XCROSS_POD_SKIP=$pod to build without it.',
        )
      : null;

  /// The first compiler error line of [output].
  static String firstError(String output) => output
      .split('\n')
      .map((line) => line.trim())
      .firstWhere(
        (line) => line.contains('error:'),
        orElse: () => 'see the compiler output above',
      );
}

/// Studio or another host application may provide CocoaPods conversion while
/// the XCross engine owns build ordering and SwiftPM staging.
@internal
abstract interface class PodPackageProvider {
  Future<PodPackageBuild?> prepare({
    required String projectRoot,
    required List<IosPlugin> plugins,
    required IosDeploymentTarget deploymentTarget,
    required bool distribution,
  });
}

/// Adapts the studio_ext project coordinator to the build engine's package
/// graph contract. Host composition supplies the coordinator and its source
/// materializer so the engine remains unaware of CocoaPods and host tooling.
@internal
final class CoordinatedPodPackageProvider implements PodPackageProvider {
  const CoordinatedPodPackageProvider({
    required this.coordinator,
    this.offline = false,
    this.buildTarget,
  });

  final PodConversionCoordinator coordinator;
  final bool offline;
  final String? buildTarget;

  @override
  Future<PodPackageBuild?> prepare({
    required String projectRoot,
    required List<IosPlugin> plugins,
    required IosDeploymentTarget deploymentTarget,
    required bool distribution,
  }) async {
    final plan = await coordinator.prepare(
      projectRoot: projectRoot,
      iosDeploymentTarget: deploymentTarget.version,
      // Plan §3.1: a plugin's own Package.swift wins over its podspec.
      pluginPodspecs: {
        for (final plugin in plugins)
          if (plugin.usesCocoaPods && !plugin.usesSwiftPackageManager)
            plugin.name: plugin.podspecPath,
      },
      distribution: distribution,
      offline: offline,
    );
    final packages = <String, String>{};
    final modules = <String, String>{};
    for (final pod in plan.pods.values) {
      if (pod.classification != 'converted' ||
          pod.packagePath == null ||
          pod.module == null) {
        continue;
      }
      packages[pod.name] = pod.packagePath!;
      modules[pod.name] = pod.module!;
    }
    final reports = plan.reports(
      buildTarget: buildTarget,
      mode: distribution ? 'distribution' : 'debug',
    );
    if (packages.isEmpty && reports.isEmpty && plan.warnings.isEmpty) {
      return null;
    }
    return PodPackageBuild(
      packages: packages,
      modules: modules,
      fingerprint: plan.fingerprint,
      reports: reports,
      warnings: plan.warnings,
    );
  }
}
