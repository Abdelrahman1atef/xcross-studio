import 'package:meta/meta.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:xcross/src/shared/flutter/build/ios_deployment_target.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugins.dart';

/// The converted pod packages prepared for one Flutter build.
@internal
final class PodPackageBuild {
  const PodPackageBuild({
    required this.packages,
    required this.modules,
    required this.fingerprint,
  });

  /// Pod name to local Swift package directory.
  final Map<String, String> packages;

  /// Pod name to Swift module name, used while drafting plugin packages.
  final Map<String, String> modules;

  /// Stable identity of resolved pod versions, converter settings and output.
  final String fingerprint;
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
  });

  final PodConversionCoordinator coordinator;
  final bool offline;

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
      pluginPodspecs: {
        for (final plugin in plugins) plugin.name: plugin.podspecPath,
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
    if (packages.isEmpty) return null;
    return PodPackageBuild(
      packages: packages,
      modules: modules,
      fingerprint: plan.fingerprint,
    );
  }
}
