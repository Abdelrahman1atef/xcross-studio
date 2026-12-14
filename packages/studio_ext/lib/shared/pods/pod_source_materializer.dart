import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_file_selector.dart';
import 'package:studio_ext/src/shared/pods/pod_source_layout.dart';
import 'package:studio_ext/src/shared/pods/pod_source_package.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_package.dart';

/// Turns a downloaded source tree into a local Swift package.
///
/// Binary and mixed pods use their specialized generators and are rejected
/// here so callers cannot accidentally emit an incomplete source package.
final class PodSourceMaterializer {
  const PodSourceMaterializer({
    required this.directoryFactory,
    required this.fileFactory,
    required this.linkFactory,
  });

  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;
  final Link Function(String) linkFactory;

  String materialize({
    required String pod,
    required String version,
    required String kind,
    required Map<String, Object?> spec,
    required Set<String> selectedSubspecs,
    required String iosDeploymentTarget,
    required Directory source,
    required Directory destination,
    List<String> dependencies = const [],
    Map<String, String> dependencyModules = const {},
  }) {
    if (kind != 'objc' && kind != 'swift') {
      throw UnsupportedError(
        'Source materializer does not support $kind pods.',
      );
    }
    final consumer = const PodConsumer().build(
      spec,
      selected: selectedSubspecs.isEmpty ? null : selectedSubspecs.toList(),
    );
    final attributes = consumer.attributes;
    final allFiles = <String, File>{};
    for (final entity in source.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = p
          .relative(entity.path, from: source.path)
          .replaceAll(r'\', '/');
      allFiles[relative] = entity;
    }
    const selector = PodFileSelector();
    final sourcePatterns = _strings(attributes['source_files']);
    final publicPatterns = _strings(attributes['public_header_files']);
    final privatePatterns = _strings(attributes['private_header_files']);
    final selection = selector.selectFiles(
      allRelativePaths: allFiles.keys,
      sourceFilesPatterns: sourcePatterns,
      publicHeadersPatterns: publicPatterns,
      privateHeadersPatterns: privatePatterns,
      preservePathsPatterns: _strings(attributes['preserve_paths']),
      excludeFilesPatterns: _strings(attributes['exclude_files']),
    );
    final module =
        (attributes['module_name'] ?? spec['module_name'])?.toString() ??
        PodSourceLayout.c99Identifier(pod);

    if (kind == 'swift') {
      final sources = directoryFactory(
        p.join(destination.path, 'Sources', module),
      );
      sources.createSync(recursive: true);
      for (final relative in selection.sources.where(
        (path) => path.endsWith('.swift'),
      )) {
        final output = fileFactory(p.join(sources.path, relative));
        output.parent.createSync(recursive: true);
        allFiles[relative]!.copySync(output.path);
      }
      PodSwiftPackage(
        directoryFactory: directoryFactory,
        fileFactory: fileFactory,
      ).generate(
        packageDir: destination,
        pod: pod,
        module: module,
        iosDeploymentTarget: iosDeploymentTarget,
        dependencies: dependencies,
      );
      return module;
    }

    final headers = selection.headers;
    final publicHeaderSet = publicPatterns.isEmpty
        ? headers
        : selector
              .selectFiles(
                allRelativePaths: allFiles.keys,
                sourceFilesPatterns: sourcePatterns,
                publicHeadersPatterns: publicPatterns,
                excludeFilesPatterns: _strings(attributes['exclude_files']),
              )
              .headers;
    final privateHeaderSet = privatePatterns.isEmpty
        ? headers.difference(publicHeaderSet)
        : selector
              .selectFiles(
                allRelativePaths: allFiles.keys,
                sourceFilesPatterns: sourcePatterns,
                privateHeadersPatterns: privatePatterns,
                excludeFilesPatterns: _strings(attributes['exclude_files']),
              )
              .headers
              .difference(publicHeaderSet);
    final publicHeaders = <String, File>{
      for (final relative in publicHeaderSet) relative: allFiles[relative]!,
    };
    final privateHeaders = <String, File>{
      for (final relative in privateHeaderSet) relative: allFiles[relative]!,
    };
    final sources = <String, File>{
      for (final relative in selection.sources) relative: allFiles[relative]!,
    };
    final headerDir = attributes['header_dir']?.toString();
    final mappingsDir = attributes['header_mappings_dir']?.toString();
    PodSourceLayout(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
      linkFactory: linkFactory,
    ).layOutPod(
      packageDir: destination,
      podName: pod,
      version: version,
      moduleName: module,
      sourceFiles: sources,
      publicHeaders: publicHeaders,
      privateHeaders: privateHeaders,
      headerDir: headerDir,
      headerMappingsDir: mappingsDir,
      customModuleMap: attributes['module_map']?.toString(),
      moduleMapDisabled: attributes['module_map'] == false,
    );
    PodSourcePackage(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
    ).generate(
      packageDir: destination,
      pod: pod,
      module: module,
      iosDeploymentTarget: iosDeploymentTarget,
      dependencies: dependencies,
      dependencyModules: dependencyModules,
      hasCxx: sources.keys.any(
        (path) =>
            path.endsWith('.mm') ||
            path.endsWith('.cc') ||
            path.endsWith('.cpp'),
      ),
    );
    return module;
  }

  List<String> _strings(Object? value) => switch (value) {
    final String string => [string],
    final List<Object?> values =>
      values.map((value) => value.toString()).toList(),
    _ => const [],
  };
}
