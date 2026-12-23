import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_cache.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_source_materializer.dart';
import 'package:studio_ext/src/shared/pods/pod_archive.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_manifest.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_package.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_slices.dart';
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_header_only_package.dart';
import 'package:studio_ext/src/shared/pods/pod_source_downloader.dart';
import 'package:studio_ext/src/shared/pods/pod_source_layout.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_binary_check.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_package_twin.dart';
import 'package:studio_ext/src/shared/pods/pod_xcconfig.dart';

/// Downloads a podspec's `source` into an empty directory.
typedef PodSourceFetcher =
    Future<void> Function(Map<String, Object?> spec, Directory destination);

/// Runs `git` for repository sources.
typedef PodGitCommand =
    Future<({int exitCode, String stdout, String stderr})> Function(
      List<String> arguments,
      String workingDirectory,
    );

/// The production [PodSourceFetcher] (plan §6): HTTP archives with checksum
/// checks and retries, and Git repositories through [git].
PodSourceFetcher podSourceFetcher({
  required http.Client client,
  required Directory Function(String) directoryFactory,
  required File Function(String) fileFactory,
  PodGitCommand? git,
  String? githubToken,
}) {
  final downloader = PodSourceDownloader(
    client: client,
    archive: PodArchive(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
    ),
    gitRunner: git == null
        ? null
        : (arguments, workingDirectory) async {
            final result = await git(arguments, workingDirectory);
            return PodGitResult(result.exitCode, result.stderr, result.stdout);
          },
    directoryFactory: directoryFactory,
    fileFactory: fileFactory,
    githubToken: githubToken,
  );
  return (spec, destination) async {
    await downloader.fetchFromSpec(spec, destination);
  };
}

/// The production [PodPackageMaterializer] (plan §7): reuses a finished
/// package from the pod cache, otherwise fetches the pod's source once into
/// the cache and generates its local Swift package for the pod's kind.
///
/// Offline, only cached sources and packages are used. A failed generation
/// leaves no partial package behind, so the next build starts clean.
final class PodPackageFactory {
  const PodPackageFactory({
    required this.cache,
    required this.fetchSource,
    required this.sourceMaterializer,
    required this.directoryFactory,
    required this.fileFactory,
    this.binaryPackage,
    this.simulator = false,
  });

  /// The engine's generators for every kind: binary, Objective-C/C/C++,
  /// Swift and mixed.
  factory PodPackageFactory.standard({
    required PodCache cache,
    required PodSourceFetcher fetchSource,
    required Directory Function(String) directoryFactory,
    required File Function(String) fileFactory,
    required Link Function(String) linkFactory,
    PodCatalogCompiler? compileCatalogs,
    bool simulator = false,
  }) => PodPackageFactory(
    cache: cache,
    fetchSource: fetchSource,
    sourceMaterializer: PodSourceMaterializer(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
      linkFactory: linkFactory,
      compileCatalogs: compileCatalogs,
    ),
    binaryPackage: PodBinaryPackage(
      manifest: const PodBinaryManifest(),
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
      slices: PodBinarySlices(fileFactory),
      swiftBinaryCheck: PodSwiftBinaryCheck(
        directoryFactory: directoryFactory,
        fileFactory: fileFactory,
      ),
    ),
    directoryFactory: directoryFactory,
    fileFactory: fileFactory,
    simulator: simulator,
  );

  /// Bump when generated packages change shape, so cached ones are rebuilt.
  static const converterVersion = 'pod-converter v1.19';
  static const _complete = '.xcross-complete';

  final PodCache cache;
  final PodSourceFetcher fetchSource;
  final PodSourceMaterializer sourceMaterializer;

  /// Generator for pods with vendored binaries; `null` reports them as
  /// `not_yet_supported`.
  final PodBinaryPackage? binaryPackage;
  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;

  /// Whether binaries are staged for the iOS simulator instead of a device.
  final bool simulator;

  /// Matches [PodPackageMaterializer].
  Future<({String path, String module})> call({
    required String pod,
    required String version,
    required String kind,
    required Map<String, Object?> spec,
    required Set<String> subspecs,
    required bool distribution,
    required String iosDeploymentTarget,
    required Map<String, String> dependencies,
    required bool offline,
  }) async {
    final key = cache.key12(
      [
        converterVersion,
        pod,
        version,
        kind,
        (subspecs.toList()..sort()).join(','),
        iosDeploymentTarget,
        'distribution=$distribution',
        'simulator=$simulator',
        ([
          for (final entry in dependencies.entries)
            '${entry.key}=${entry.value}',
        ]..sort()).join(','),
        jsonEncode(spec),
      ].join('|'),
    );
    final package = cache.package(pod, version, key);
    final marker = fileFactory(p.join(package.path, _complete));
    ({String path, String module})? reuse() => marker.existsSync()
        ? (path: package.path, module: marker.readAsStringSync().trim())
        : null;

    if (reuse() case final hit?) return hit;
    final twin = PodSwiftPackageTwin.of(pod, version);
    final source = twin != null
        ? null
        : await _source(pod, version, spec, offline: offline);
    final built = await cache.withLock(key, () async {
      if (reuse() case final hit?) return hit;
      if (package.existsSync()) package.deleteSync(recursive: true);
      package.createSync(recursive: true);
      try {
        final module = source == null
            ? _twin(
                twin!,
                pod: pod,
                version: version,
                subspecs: subspecs,
                iosDeploymentTarget: iosDeploymentTarget,
                destination: package,
              )
            : kind == 'binary'
            ? _binary(
                pod: pod,
                spec: spec,
                subspecs: subspecs,
                distribution: distribution,
                iosDeploymentTarget: iosDeploymentTarget,
                dependencies: dependencies,
                source: source,
                destination: package,
              )
            : sourceMaterializer.materialize(
                pod: pod,
                version: version,
                kind: kind,
                spec: spec,
                selectedSubspecs: subspecs,
                iosDeploymentTarget: iosDeploymentTarget,
                source: source,
                destination: package,
                dependencies: dependencies.keys.toList()..sort(),
                dependencyModules: dependencies,
                distribution: distribution,
                simulator: simulator,
                vendoredFrameworks: _vendoredFrameworks(
                  pod: pod,
                  spec: spec,
                  subspecs: subspecs,
                  distribution: distribution,
                  source: source,
                  destination: package,
                ),
              );
        marker.writeAsStringSync(module);
        return (path: package.path, module: module);
      } on Object {
        if (package.existsSync()) package.deleteSync(recursive: true);
        rethrow;
      }
    });
    return built;
  }

  /// Plan §10.2: the library's own Swift package, instead of a second copy.
  String _twin(
    PodSwiftPackageTwin twin, {
    required String pod,
    required String version,
    required Set<String> subspecs,
    required String iosDeploymentTarget,
    required Directory destination,
  }) {
    final product = PodSwiftPackageTwin.productName(pod);
    final sources = p.join(destination.path, 'Sources', product);
    directoryFactory(p.join(sources, 'include')).createSync(recursive: true);
    fileFactory(
      p.join(sources, 'anchor.c'),
    ).writeAsStringSync('void ${product}_anchor(void) {}\n');
    fileFactory(p.join(destination.path, 'Package.swift')).writeAsStringSync(
      twin.manifest(
        pod: pod,
        version: version,
        subspecs: subspecs,
        iosDeploymentTarget: iosDeploymentTarget,
      ),
    );
    return product;
  }

  Future<Directory> _source(
    String pod,
    String version,
    Map<String, Object?> spec, {
    required bool offline,
  }) async {
    // Older entries are fetched again. v2: tarballs are flattened as CocoaPods
    // does; v3: Git keeps the vendor's line endings.
    final origin = spec['source'];
    final layout = origin is Map && origin['git'] != null ? 'v3' : 'v2';
    final key = cache.key12(
      'source-$layout|$pod@$version|${jsonEncode(spec['source'])}',
    );
    final directory = cache.source(key);
    // A marker beside the tree, so it never appears among the pod's files.
    final marker = fileFactory('${directory.path}$_complete');
    // An entry counts only with files in it: an empty one is fetched again.
    bool complete() =>
        marker.existsSync() &&
        directory.existsSync() &&
        directory.listSync().isNotEmpty;
    if (complete()) return directory;
    if (offline) {
      throw const PodDownloadFailed(
        'the source is not in the local pod cache and the build is offline',
      );
    }
    final fetched = await cache.withLock(key, () async {
      if (complete()) return directory;
      if (marker.existsSync()) marker.deleteSync();
      if (directory.existsSync()) directory.deleteSync(recursive: true);
      // The downloader stages elsewhere and renames into [directory]; it
      // treats a [directory] that already exists as another build's result.
      directory.parent.createSync(recursive: true);
      try {
        await fetchSource(spec, directory);
        if (!directory.existsSync() || directory.listSync().isEmpty) {
          throw const PodDownloadFailed('the download produced no files');
        }
      } on Object {
        if (directory.existsSync()) directory.deleteSync(recursive: true);
        rethrow;
      }
      marker.writeAsStringSync('$pod $version\n');
      return directory;
    });
    return fetched;
  }

  /// The own binaries of a pod with sources (Braintree's PPRiskMagnes),
  /// staged in [destination]; their names.
  List<String> _vendoredFrameworks({
    required String pod,
    required Map<String, Object?> spec,
    required Set<String> subspecs,
    required bool distribution,
    required Directory source,
    required Directory destination,
  }) {
    final attributes = const PodConsumer()
        .build(
          spec,
          selected: subspecs.isEmpty ? null : (subspecs.toList()..sort()),
        )
        .attributes;
    if (attributes['vendored_frameworks'] == null &&
        attributes['vendored_libraries'] == null) {
      return const [];
    }
    final binary = binaryPackage;
    if (binary == null) {
      throw const PodConversionUnsupported(
        'not_yet_supported',
        'no binary pod generator is configured',
      );
    }
    return binary.stageFrameworks(
      pod: pod,
      attributes: attributes,
      context: PodBuildContext(
        simulator: simulator,
        distribution: distribution,
      ),
      source: source,
      destination: destination,
    );
  }

  String _binary({
    required String pod,
    required Map<String, Object?> spec,
    required Set<String> subspecs,
    required bool distribution,
    required String iosDeploymentTarget,
    required Map<String, String> dependencies,
    required Directory source,
    required Directory destination,
  }) {
    final selected = subspecs.isEmpty ? null : (subspecs.toList()..sort());
    final attributes = const PodConsumer()
        .build(spec, selected: selected)
        .attributes;
    final module =
        (attributes['module_name'] ?? spec['module_name'])?.toString() ??
        PodSourceLayout.c99Identifier(pod);
    if (attributes['vendored_frameworks'] == null &&
        attributes['vendored_libraries'] == null) {
      // No files of its own: an aggregate pod that only pulls in others.
      PodHeaderOnlyPackage(
        directoryFactory: directoryFactory,
        fileFactory: fileFactory,
      ).generate(
        packageDir: destination,
        pod: pod,
        module: module,
        iosDeploymentTarget: iosDeploymentTarget,
        dependencies: dependencies.keys.toList()..sort(),
        dependencyModules: dependencies,
      );
      return module;
    }
    final binary = binaryPackage;
    if (binary == null) {
      throw const PodConversionUnsupported(
        'not_yet_supported',
        'no binary pod generator is configured',
      );
    }
    binary.writeFromSpec(
      pod: pod,
      spec: spec,
      context: PodBuildContext(
        simulator: simulator,
        distribution: distribution,
      ),
      source: source,
      destination: destination,
      selectedSubspecs: selected,
      iosDeploymentTarget: iosDeploymentTarget,
      dependencies: dependencies,
    );
    // Plan §8.7: the vendors' privacy manifests ship as resource bundles.
    sourceMaterializer.stageResourcesOf(
      pod: pod,
      spec: spec,
      selectedSubspecs: subspecs,
      source: source,
      destination: destination,
      iosDeploymentTarget: iosDeploymentTarget,
    );
    return module;
  }
}
