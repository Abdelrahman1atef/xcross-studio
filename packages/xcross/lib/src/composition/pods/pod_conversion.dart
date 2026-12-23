// studio: 046 — composition of the CocoaPods converter (plan §2–§9, §13).
import 'dart:io';

import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:cli_kit/shared/process/process.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/assets/asset_catalog_compiler.dart';
import 'package:studio_ext/shared/pods/pod_cache.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pod_package_factory.dart';
import 'package:studio_ext/shared/pods/pod_source_materializer.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:xcross/src/shared/flutter/build/pod_package_build.dart';

/// The pod cache folder under a host cache root (`xcross cache` lists it).
@internal
String podsCacheRoot(String cacheRoot) => p.join(cacheRoot, 'xcross', 'pods');

/// The production CocoaPods converter, or `null` unless
/// `XCROSS_POD_CONVERTER=on`: a build without the switch behaves exactly as
/// before (AC-046-23). `xcross ios prepare` and Flutter build/run use it;
/// `plugin status` and `plugin check` never do, so they stay cache-only.
@internal
PodConversionCoordinator? podConversionFromEnvironment({
  required Map<String, String> environment,
  required String cacheRoot,
  http.Client? client,
  HostFileSystemInterface? fileSystem,
  bool simulator = false,
}) {
  final config = PodConverterConfig.fromEnvironment(environment);
  if (!config.enabled) return null;
  final root = Directory(podsCacheRoot(cacheRoot));
  final http = client ?? proxiedClient(environment);
  return PodConversionCoordinator(
    cdn: PodsCdn(
      cacheRoot: root,
      client: http,
      environment: environment,
      fileFactory: File.new,
    ),
    config: config,
    fileFactory: File.new,
    materialize: PodPackageFactory.standard(
      cache: PodCache(
        root: root,
        fileFactory: File.new,
        directoryFactory: Directory.new,
        processAlive: processAlive,
        processId: pid,
      ),
      fetchSource: podSourceFetcher(
        client: http,
        directoryFactory: Directory.new,
        fileFactory: File.new,
        git: runGit,
        githubToken: environment['GITHUB_TOKEN'],
      ),
      directoryFactory: Directory.new,
      fileFactory: File.new,
      linkFactory: Link.new,
      compileCatalogs: fileSystem == null
          ? null
          : podCatalogCompiler(fileSystem),
      simulator: simulator,
    ).call,
  );
}

/// The build's [PodPackageProvider], or `null` when the converter is off.
/// [simulator] picks binary slices for the iOS simulator.
@internal
PodPackageProvider? podPackageProviderFor<T extends PlatformHostInterface>(
  ProcessRunner<T> runner, {
  required bool simulator,
}) {
  final coordinator = podConversionFromEnvironment(
    environment: runner.effectiveEnvironment,
    cacheRoot: runner.host.paths.cacheRoot,
    fileSystem: runner.host.fileSystem,
    simulator: simulator,
  );
  return coordinator == null
      ? null
      : CoordinatedPodPackageProvider(
          coordinator: coordinator,
          buildTarget: simulator ? 'simulator' : 'device',
        );
}

/// The engine's `.xcassets` compiler, for image catalogs inside pods.
@internal
PodCatalogCompiler podCatalogCompiler(HostFileSystemInterface fileSystem) =>
    (catalogs, iosDeploymentTarget) {
      final compiled = AssetCatalogCompiler(
        fileSystem: fileSystem,
        paths: p.context,
      ).compile(catalogs, deploymentTarget: iosDeploymentTarget);
      return (
        car: compiled.car,
        issues: [for (final issue in compiled.issues) '$issue'],
      );
    };

/// An HTTP client that honours the proxy variables of [environment].
@internal
http.Client proxiedClient(Map<String, String> environment) => IOClient(
  HttpClient()
    ..findProxy = (url) =>
        HttpClient.findProxyFromEnvironment(url, environment: environment),
);

/// `git` for pods whose source is a repository.
@internal
Future<({int exitCode, String stdout, String stderr})> runGit(
  List<String> arguments,
  String workingDirectory,
) async {
  try {
    final result = await Process.run(
      'git',
      arguments,
      workingDirectory: workingDirectory,
    );
    return (
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
    );
  } on ProcessException catch (error) {
    // Plan §12: a missing Git is a download failure with a clear cause.
    return (
      exitCode: 127,
      stdout: '',
      stderr: 'git is not installed: ${error.message}',
    );
  }
}

/// Whether process [id] still runs, so a lock left by a crashed build is
/// taken over instead of waited on forever.
@internal
bool processAlive(int id) {
  if (id == pid) return true;
  try {
    if (Platform.isWindows) {
      final result = Process.runSync('tasklist', [
        '/FI',
        'PID eq $id',
        '/NH',
        '/FO',
        'CSV',
      ]);
      return '${result.stdout}'.contains('"$id"');
    }
    return Process.runSync('kill', ['-0', '$id']).exitCode == 0;
  } on Object {
    // Unknown: assume alive, the safe choice for a shared cache.
    return true;
  }
}
