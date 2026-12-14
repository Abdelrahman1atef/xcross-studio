import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:studio_ext/src/shared/plugins/podspec.dart';
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_resolver.dart';
import 'package:studio_ext/src/shared/pods/pod_version.dart';
import 'package:studio_ext/src/shared/pods/podfile_lock.dart';

/// A resolved project-wide view of the pods requested by Flutter plugins.
final class PodConversionPlan {
  const PodConversionPlan({required this.pods, required this.fingerprint});

  final Map<String, PlannedConversionPod> pods;
  final String fingerprint;
}

final class PlannedConversionPod {
  const PlannedConversionPod({
    required this.name,
    required this.requiredBy,
    required this.classification,
    this.version,
    this.kind,
    this.reason,
    this.packagePath,
    this.module,
  });

  final String name;
  final Set<String> requiredBy;
  final String classification;
  final String? version;
  final String? kind;
  final String? reason;
  final String? packagePath;
  final String? module;
}

typedef PodPackageMaterializer =
    Future<({String path, String module})> Function({
      required String pod,
      required String version,
      required String kind,
      required Map<String, Object?> spec,
      required Set<String> subspecs,
      required bool distribution,
    });

/// Resolves all plugin pod requirements together, then delegates supported pod
/// materialization to the host's configured source/package generators.
final class PodConversionCoordinator {
  const PodConversionCoordinator({
    required this.cdn,
    required this.config,
    required this.materialize,
    required this.fileFactory,
    this.resolver = const PodResolver(),
  });

  final PodsCdn cdn;
  final PodConverterConfig config;
  final PodPackageMaterializer materialize;
  final PodResolver resolver;
  final File Function(String) fileFactory;

  Future<PodConversionPlan> prepare({
    required String projectRoot,
    required String iosDeploymentTarget,
    required Map<String, String> pluginPodspecs,
    bool distribution = false,
    bool offline = false,
  }) async {
    final requirements = <String, List<PodConstraint>>{};
    final owners = <String, Set<String>>{};
    final subspecs = <String, Set<String>>{};
    for (final entry in pluginPodspecs.entries) {
      final plugin = entry.key;
      final file = fileFactory(entry.value);
      if (!file.existsSync()) continue;
      final spec = Podspec.parse(file.readAsStringSync());
      for (final dependency in spec.dependencies) {
        final base = dependency.name.split('/').first;
        if (base == 'Flutter') continue;
        requirements
            .putIfAbsent(base, () => [])
            .add(
              PodConstraint(
                dependency.name,
                dependency.requirement ?? '',
                plugin,
              ),
            );
        owners.putIfAbsent(base, () => <String>{}).add(plugin);
        final segments = dependency.name.split('/');
        if (segments.length > 1) {
          subspecs.putIfAbsent(base, () => <String>{}).addAll(segments.skip(1));
        }
      }
    }
    if (requirements.isEmpty || !config.enabled) {
      return const PodConversionPlan(pods: {}, fingerprint: '');
    }
    final rootConstraints = requirements.values
        .expand((items) => items)
        .toList();

    final lockFile = fileFactory(p.join(projectRoot, 'Podfile.lock'));
    final lock = lockFile.existsSync()
        ? PodfileLock.parse(lockFile.readAsStringSync())
        : null;
    final available = <String, List<PodCandidate>>{};
    final jsonByKey = <String, Map<String, Object?>>{};
    final pendingPods = <String>{
      ...requirements.keys.where((pod) => !config.skipped.contains(pod)),
      ...?lock?.pods.keys.where((pod) => !config.skipped.contains(pod)),
    };
    final loadedPods = <String>{};
    while (pendingPods.isNotEmpty) {
      final pod = pendingPods.first;
      pendingPods.remove(pod);
      if (!loadedPods.add(pod)) continue;
      final versions = offline
          ? cdn.cachedVersions(pod)
          : await cdn.versions(pod);
      if (versions == null) continue;
      final constraints = requirements[pod] ?? const <PodConstraint>[];
      final pin = lock?.pods[pod]?.version;
      final candidates = versions.where((version) {
        if (pin != null && version == pin) return true;
        final parsed = PodVersion(version);
        return constraints.every(
          (constraint) => PodRequirement(constraint.requirement).allows(parsed),
        );
      });
      for (final version in candidates) {
        final cached = offline
            ? cdn.cachedSpec(pod, version)
            : await cdn.spec(pod, version);
        if (cached == null) continue;
        final decoded = jsonDecode(cached.json);
        if (decoded is! Map<String, Object?>) continue;
        jsonByKey['$pod@$version'] = decoded;
        final ios = decoded['ios'];
        final min = ios is Map
            ? ios['deployment_target']?.toString() ?? '0'
            : '0';
        final deps = <PodConstraint>[];
        final raw = decoded['dependencies'];
        if (raw is Map) {
          for (final entry in raw.entries) {
            final dependencyName = entry.key.toString().split('/').first;
            if (!loadedPods.contains(dependencyName) &&
                !config.skipped.contains(dependencyName)) {
              pendingPods.add(dependencyName);
            }
            final requirement = entry.value is List
                ? (entry.value as List).join(', ')
                : entry.value.toString();
            final constraint = PodConstraint(
              entry.key.toString(),
              requirement,
              pod,
            );
            deps.add(constraint);
            requirements
                .putIfAbsent(dependencyName, () => <PodConstraint>[])
                .add(constraint);
          }
        }
        available
            .putIfAbsent(pod, () => [])
            .add(
              PodCandidate(
                version: version,
                iosMinimum: min,
                dependencies: deps,
              ),
            );
      }
    }
    final roots = rootConstraints
        .where((root) => !config.skipped.contains(root.name.split('/').first))
        .toList();
    final lockPins = {
      for (final entry in lock?.pods.entries ?? <MapEntry<String, LockedPod>>[])
        entry.key: entry.value.version,
    };
    final failedResolution = <String, String>{};
    var resolution = const PodResolution({}, [], {}, {}, {});
    var remainingRoots = roots;
    while (remainingRoots.isNotEmpty) {
      try {
        resolution = resolver.resolve(
          roots: remainingRoots,
          available: available,
          iosTarget: iosDeploymentTarget,
          lockPins: lockPins,
        );
        break;
      } on PodIosMinimum catch (error) {
        failedResolution[error.pod] = 'ios_minimum';
        remainingRoots = remainingRoots
            .where((root) => root.name.split('/').first != error.pod)
            .toList();
      } on PodResolveConflict catch (error) {
        final implicated = error.constraints
            .map((constraint) => constraint.name.split('/').first)
            .where(
              (name) => remainingRoots.any(
                (root) => root.name.split('/').first == name,
              ),
            )
            .toSet();
        final failed = implicated.isEmpty
            ? remainingRoots.map((root) => root.name.split('/').first).toSet()
            : implicated;
        if (failed.isEmpty) rethrow;
        for (final pod in failed) {
          failedResolution[pod] = 'resolve_conflict';
        }
        remainingRoots = remainingRoots
            .where((root) => !failed.contains(root.name.split('/').first))
            .toList();
      }
    }
    final result = <String, PlannedConversionPod>{
      for (final pod in config.skipped.where(owners.containsKey))
        pod: PlannedConversionPod(
          name: pod,
          requiredBy: owners[pod]!,
          classification: 'unsupported',
          reason: 'skipped_by_user',
        ),
    };
    for (final entry in failedResolution.entries) {
      final implicatedBy = <String>{...?owners[entry.key]};
      for (final constraint in roots) {
        if (constraint.name.split('/').first == entry.key) {
          implicatedBy.add(constraint.source);
        }
      }
      result[entry.key] = PlannedConversionPod(
        name: entry.key,
        requiredBy: implicatedBy,
        classification: 'unsupported',
        version: lockPins[entry.key],
        reason: entry.value,
      );
    }
    for (final entry in resolution.pods.entries) {
      final name = entry.key;
      final version = entry.value.version;
      final rawSpec = jsonByKey['$name@$version'];
      final requiredBy = {...?owners[name], ...?resolution.requiredBy[name]};
      if (rawSpec == null) {
        result[name] = PlannedConversionPod(
          name: name,
          requiredBy: requiredBy,
          classification: 'unsupported',
          reason: 'podspec_unread',
        );
        continue;
      }
      final selected = subspecs[name];
      final consumer = const PodConsumer().build(
        rawSpec,
        selected: selected?.toList(),
      );
      final kind = _kind(consumer.attributes);
      if (!config.kinds.contains(kind)) {
        result[name] = PlannedConversionPod(
          name: name,
          requiredBy: requiredBy,
          classification: 'unsupported',
          version: version,
          kind: kind,
          reason: 'not_yet_supported',
        );
        continue;
      }
      try {
        final output = await materialize(
          pod: name,
          version: version,
          kind: kind,
          spec: rawSpec,
          subspecs: selected ?? {},
          distribution: distribution,
        );
        result[name] = PlannedConversionPod(
          name: name,
          requiredBy: requiredBy,
          classification: 'converted',
          version: version,
          kind: kind,
          packagePath: output.path,
          module: output.module,
        );
      } on Object catch (error) {
        result[name] = PlannedConversionPod(
          name: name,
          requiredBy: requiredBy,
          classification: 'unsupported',
          version: version,
          kind: kind,
          reason: 'conversion_failed: $error',
        );
      }
    }
    String stableSubspecs(String pod) {
      final selected = subspecs[pod]?.toList() ?? <String>[];
      selected.sort();
      return selected.join(',');
    }

    final identity = <String>[
      'ios=$iosDeploymentTarget',
      'distribution=$distribution',
      'enabled=${config.enabled}',
      'kinds=${config.kinds.toList()..sort()}',
      'skipped=${config.skipped.toList()..sort()}',
      for (final pin
          in lockPins.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
        'lock=${pin.key}@${pin.value}',
      for (final entry
          in result.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
        '${entry.key}@${entry.value.version}:${entry.value.classification}:${entry.value.reason ?? ''}:${stableSubspecs(entry.key)}',
    ].join('|');
    final fingerprint = sha256.convert(utf8.encode(identity)).toString();
    return PodConversionPlan(pods: result, fingerprint: fingerprint);
  }

  String _kind(Map<String, Object?> attributes) {
    final source = attributes['source_files']?.toString().toLowerCase() ?? '';
    final binary =
        attributes['vendored_frameworks'] != null ||
        attributes['vendored_libraries'] != null;
    final swift = source.contains('.swift');
    final native = RegExp(r'\.(m|mm|c|cc|cpp)\b').hasMatch(source);
    if (swift && native) return 'mixed';
    if (swift) return 'swift';
    if (native || source.isNotEmpty) return 'objc';
    return binary ? 'binary' : 'binary';
  }
}
