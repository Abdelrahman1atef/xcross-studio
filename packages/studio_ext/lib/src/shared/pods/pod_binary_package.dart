import 'dart:io';

import 'package:cli_kit/shared/logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:studio_ext/src/shared/pods/pod_binary_manifest.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_slices.dart';
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_file_selector.dart';
import 'package:studio_ext/src/shared/pods/pod_legacy_framework.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_binary_check.dart';
import 'package:studio_ext/src/shared/pods/pod_xcconfig.dart';

/// Stages unchanged vendor xcframework files beside a local Swift manifest.
@internal
final class PodBinaryPackage {
  const PodBinaryPackage({
    required this.manifest,
    required this.directoryFactory,
    required this.fileFactory,
    required this.slices,
    required this.swiftBinaryCheck,
    this.events,
  });

  final PodBinaryManifest manifest;
  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;
  final PodBinarySlices slices;
  final PodSwiftBinaryCheck swiftBinaryCheck;
  final LogEvents? events;

  void writeFromSpec({
    required String pod,
    required Map<String, Object?> spec,
    required PodBuildContext context,
    required Directory source,
    required Directory destination,
    List<String>? selectedSubspecs,
    String? iosDeploymentTarget,
    Map<String, String> dependencies = const {},
  }) {
    final consumer = const PodConsumer().build(
      spec,
      selected: selectedSubspecs,
    );
    final module =
        (consumer.attributes['module_name'] ?? spec['module_name'])
            ?.toString() ??
        _c99Identifier(pod);
    final vendored = _vendored(
      pod: pod,
      attributes: consumer.attributes,
      context: context,
      source: source,
      destination: destination,
    );
    write(
      pod: pod,
      module: module,
      source: source,
      destination: destination,
      frameworks: [...vendored.sources.keys, ...vendored.legacy],
      sourceFrameworks: vendored.sources,
      staged: vendored.legacy,
      iosDeploymentTarget: iosDeploymentTarget,
      dependencies: dependencies,
      linker: PodBinaryLinkSettings.fromConsumer(
        consumer.attributes,
        context: context,
        pod: pod,
        module: module,
      ),
    );
  }

  /// Stages the vendored frameworks of a pod that also has sources
  /// (Braintree's PPRiskMagnes) under `Frameworks/` of [destination], for the
  /// source package's manifest. Returns their names.
  List<String> stageFrameworks({
    required String pod,
    required Map<String, Object?> attributes,
    required PodBuildContext context,
    required Directory source,
    required Directory destination,
  }) {
    final vendored = _vendored(
      pod: pod,
      attributes: attributes,
      context: context,
      source: source,
      destination: destination,
    );
    _copyFrameworks(
      pod: pod,
      source: source,
      destination: destination,
      frameworks: vendored.sources.keys.toSet(),
      sourceFrameworks: vendored.sources,
    );
    return [
      for (final relative in [...vendored.sources.keys, ...vendored.legacy])
        path.basenameWithoutExtension(relative),
    ];
  }

  /// Checks a pod's vendored frameworks. `sources` maps each package path to
  /// the xcframework to copy there; `legacy` are the paths of plain
  /// `.framework`s, already wrapped in [destination].
  ({Map<String, String> sources, Set<String> legacy}) _vendored({
    required String pod,
    required Map<String, Object?> attributes,
    required PodBuildContext context,
    required Directory source,
    required Directory destination,
  }) {
    final raw = attributes['vendored_frameworks'];
    final patterns = switch (raw) {
      final String value => [value],
      final List<Object?> value =>
        value.map((part) => part.toString()).toList(),
      _ => <String>[],
    };
    if (attributes['vendored_libraries'] != null) {
      // Left out with a reason: without them the app would not link.
      throw UnsupportedError(
        'vendored static libraries (.a) are not converted yet: '
        '${attributes['vendored_libraries']}',
      );
    }
    final vendored = _expand(patterns, source);
    final sources = <String, String>{};
    final legacy = <String, String>{};
    for (final original in vendored) {
      final name = path.basenameWithoutExtension(original);
      final relative = 'Frameworks/$name.xcframework';
      if (path.extension(original) == '.framework') {
        if (sources.containsKey(relative) || legacy.containsKey(relative)) {
          throw UnsupportedError('two vendored frameworks are named $name');
        }
        legacy[relative] = original;
        continue;
      }
      if (path.extension(original) != '.xcframework') {
        throw UnsupportedError('unknown vendored framework: $original');
      }
      if (sources.containsKey(relative) && sources[relative] != original) {
        throw ArgumentError.value(
          original,
          'vendored_frameworks',
          'Name clash',
        );
      }
      sources[relative] = original;
    }
    for (final original in sources.values) {
      final framework = directoryFactory(path.join(source.path, original));
      final identifier = slices.requireArm64(
        pod: pod,
        framework: framework,
        variant: context.simulator ? 'simulator' : null,
        needed: context.simulator ? 'ios-arm64-simulator' : 'ios-arm64',
      );
      final slice = directoryFactory(path.join(framework.path, identifier));
      if (slice.existsSync()) {
        for (final entity
            in slice.listSync(followLinks: false).whereType<Directory>()) {
          if (entity.path.endsWith('.framework')) {
            swiftBinaryCheck.requireInterface(
              entity,
              simulator: context.simulator,
            );
          }
        }
      }
    }
    for (final MapEntry(key: relative, value: original) in legacy.entries) {
      final wrapped = directoryFactory(path.join(destination.path, relative));
      PodLegacyFramework(
        directoryFactory: directoryFactory,
        fileFactory: fileFactory,
      ).wrap(
        pod: pod,
        framework: directoryFactory(path.join(source.path, original)),
        destination: wrapped,
        simulator: context.simulator,
      );
      swiftBinaryCheck.requireInterface(
        directoryFactory(
          path.join(
            wrapped.path,
            context.simulator ? 'ios-arm64-simulator' : 'ios-arm64',
            path.basename(original),
          ),
        ),
        simulator: context.simulator,
      );
    }
    return (sources: sources, legacy: legacy.keys.toSet());
  }

  /// `*.xcframework`-style patterns as the framework folders they match.
  List<String> _expand(List<String> patterns, Directory source) {
    if (!patterns.any((pattern) => pattern.contains(RegExp(r'[*?{\[]')))) {
      return patterns;
    }
    final folders = <String>[];
    void collect(Directory directory) {
      for (final entity in directory.listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        if (RegExp(r'\.(xc)?framework$').hasMatch(entity.path)) {
          folders.add(
            path.relative(entity.path, from: source.path).replaceAll(r'\', '/'),
          );
        } else {
          collect(entity);
        }
      }
    }

    collect(source);
    folders.sort();
    return {
      for (final pattern in patterns)
        if (pattern.contains(RegExp(r'[*?{\[]')))
          ...PodFileSelector.matching(folders, pattern)
        else
          pattern,
    }.toList();
  }

  String _c99Identifier(String name) {
    final collapsed = name
        .replaceAll(RegExp('[^A-Za-z0-9_]'), '_')
        .replaceAll(RegExp('_+'), '_');
    return RegExp(r'^\d').hasMatch(collapsed) ? '_$collapsed' : collapsed;
  }

  void write({
    required String pod,
    required String module,
    required Directory source,
    required Directory destination,
    required List<String> frameworks,
    Map<String, String> sourceFrameworks = const {},
    PodBinaryLinkSettings linker = const PodBinaryLinkSettings(),
    Set<String> staged = const {},
    String? iosDeploymentTarget,
    Map<String, String> dependencies = const {},
  }) {
    final text = manifest.write(
      pod: pod,
      module: module,
      frameworks: frameworks,
      linker: linker,
      iosDeploymentTarget: iosDeploymentTarget,
      dependencies: dependencies,
    );
    _copyFrameworks(
      pod: pod,
      source: source,
      destination: destination,
      frameworks: frameworks.toSet().difference(staged),
      sourceFrameworks: sourceFrameworks,
    );
    final wrapper = '${module}_xcross';
    final anchor = fileFactory(
      path.join(destination.path, 'Sources', wrapper, 'anchor.c'),
    );
    anchor.createSync(recursive: true);
    anchor.writeAsStringSync(manifest.placeholder(module));
    // SwiftPM 6.4 refuses a C target whose public headers folder (default
    // `include`) is missing (found building TensorFlowLiteC, 2026-12-21).
    directoryFactory(
      path.join(destination.path, 'Sources', wrapper, 'include'),
    ).createSync(recursive: true);
    fileFactory(
      path.join(destination.path, 'Package.swift'),
    ).writeAsStringSync(text);
  }

  void _copyFrameworks({
    required String pod,
    required Directory source,
    required Directory destination,
    required Set<String> frameworks,
    required Map<String, String> sourceFrameworks,
  }) {
    final copies = <(Directory, Directory, List<FileSystemEntity>)>[];
    var total = 0;
    for (final relative in frameworks) {
      final sourceRelative = sourceFrameworks[relative] ?? relative;
      if (path.isAbsolute(sourceRelative) ||
          path.split(path.normalize(sourceRelative)).contains('..') ||
          RegExp('^[A-Za-z]:').hasMatch(sourceRelative)) {
        throw ArgumentError.value(sourceRelative, 'sourceFrameworks');
      }
      final from = directoryFactory(path.join(source.path, sourceRelative));
      if (!from.existsSync()) {
        throw FileSystemException('Missing vendored xcframework', from.path);
      }
      final to = directoryFactory(path.join(destination.path, relative));
      final entities = from.listSync(recursive: true, followLinks: false);
      for (final entity in entities) {
        if (entity is File) total += entity.lengthSync();
      }
      copies.add((from, to, entities));
    }
    var done = 0;
    events?.event('step', {
      'name': 'pod_convert',
      'status': 'start',
      'pod': pod,
      'bytesDone': done,
      'bytesTotal': total,
    });
    for (final (from, to, entities) in copies) {
      for (final entity in entities) {
        final remainder = path.relative(entity.path, from: from.path);
        final target = path.join(to.path, remainder);
        if (entity is Directory) {
          directoryFactory(target).createSync(recursive: true);
        } else if (entity is File) {
          fileFactory(target).parent.createSync(recursive: true);
          entity.copySync(target);
          done += entity.lengthSync();
          events?.event('step', {
            'name': 'pod_convert',
            'status': 'progress',
            'pod': pod,
            'bytesDone': done,
            'bytesTotal': total,
          });
        } else {
          throw FileSystemException(
            'Unsupported xcframework link',
            entity.path,
          );
        }
      }
    }
    events?.event('step', {
      'name': 'pod_convert',
      'status': 'done',
      'pod': pod,
      'bytesDone': done,
      'bytesTotal': total,
    });
  }
}
