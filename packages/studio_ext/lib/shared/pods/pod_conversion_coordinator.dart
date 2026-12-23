import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pod_report.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:studio_ext/src/shared/plugins/package_swift_draft.dart';
import 'package:studio_ext/src/shared/plugins/podspec.dart';
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_kind.dart';
import 'package:studio_ext/src/shared/pods/pod_resolver.dart';
import 'package:studio_ext/src/shared/pods/pod_source_downloader.dart';
import 'package:studio_ext/src/shared/pods/pod_version.dart';
import 'package:studio_ext/src/shared/pods/podfile_lock.dart';
import 'package:studio_ext/src/shared/pods/xcross_pods_lock.dart';

/// A resolved project-wide view of the pods requested by Flutter plugins.
final class PodConversionPlan {
  const PodConversionPlan({
    required this.pods,
    required this.fingerprint,
    this.warnings = const [],
    this.plugins = const {},
  });

  final Map<String, PlannedConversionPod> pods;
  final String fingerprint;

  /// Non-fatal resolver notes, such as `pod.lock_stale`.
  final List<String> warnings;

  /// The plugins whose podspecs were read.
  final Set<String> plugins;

  /// Reasons with their own `pod.*` code (plan §12); the others are
  /// `build.pod_unsupported`.
  static const _ownCodes = {
    'resolve_conflict',
    'lock_stale',
    'download_failed',
    'no_slice',
    'bitcode',
    'swift_binary_incompatible',
    'duplicate_with_swift_package',
    'resource_clash',
    'header_clash',
    'converter_off',
    'conversion_failed',
    'compile_failed',
    'duplicate_symbols',
  };

  /// One report per plugin left out by an unsupported pod (plan §12.1), for
  /// the warning and `pods-report.json`.
  List<PodReport> reports({String? buildTarget, String? mode}) => [
    for (final pod
        in pods.values.toList()..sort((a, b) => a.name.compareTo(b.name)))
      if (pod.classification == 'unsupported')
        for (final plugin
            in pod.requiredBy.where(plugins.contains).toList()..sort())
          PodReport(
            code: _ownCodes.contains(pod.reason)
                ? 'pod.${pod.reason}'
                : 'build.pod_unsupported',
            reason: pod.reason ?? 'conversion_failed',
            plugin: plugin,
            pod: pod.name,
            podVersion: pod.version,
            kind: pod.kind,
            source: pod.source,
            requiredBy: [plugin, pod.name],
            detail: pod.detail,
            buildTarget: buildTarget,
            mode: mode,
          ),
  ];
}

final class PlannedConversionPod {
  const PlannedConversionPod({
    required this.name,
    required this.requiredBy,
    required this.classification,
    this.version,
    this.kind,
    this.reason,
    this.detail,
    this.source,
    this.packagePath,
    this.module,
  });

  final String name;

  /// The plugins and pods that need this pod (plan §12.1 `requiredBy`).
  final Set<String> requiredBy;

  /// `converted` or `unsupported`.
  final String classification;
  final String? version;
  final String? kind;

  /// A plan §12.2 reason code for `unsupported` pods.
  final String? reason;

  /// Plain details for the warning and report: the failing dependency, the
  /// versions in conflict or the converter error.
  final String? detail;

  /// Where the version came from: `lock` or `resolved`.
  final String? source;
  final String? packagePath;
  final String? module;
}

/// A conversion problem with a plan §12.2 reason code.
final class PodConversionUnsupported implements Exception {
  const PodConversionUnsupported(this.reason, [this.detail]);

  final String reason;
  final String? detail;

  @override
  String toString() => 'pod.$reason${detail == null ? '' : ': $detail'}';
}

typedef PodPackageMaterializer =
    Future<({String path, String module})> Function({
      required String pod,
      required String version,
      required String kind,
      required Map<String, Object?> spec,
      required Set<String> subspecs,
      required bool distribution,
      required String iosDeploymentTarget,

      /// Converted dependency pods (pod name to Swift module), in the
      /// resolved graph, already materialized.
      required Map<String, String> dependencies,
      required bool offline,
    });

/// Why a pod was left out before conversion, and the pod that caused it.
final class PodResolveFailure {
  const PodResolveFailure(this.reason, [this.detail, this.cause]);
  final String reason;
  final String? detail;

  /// The transitive pod whose failure caused this one.
  final String? cause;
}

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
    final pluginNames = pluginPodspecs.keys.toSet();
    final rootConstraints = <PodConstraint>[];
    final owners = <String, Set<String>>{};
    final pluginSubspecs = <String, Set<String>>{};
    // Pods a plugin asks for without a subspec: their default subspecs.
    final bare = <String>{};
    for (final MapEntry(key: plugin, value: path) in pluginPodspecs.entries) {
      final file = fileFactory(path);
      if (!file.existsSync()) continue;
      final spec = Podspec.parse(file.readAsStringSync());
      for (final dependency in spec.dependencies) {
        final segments = dependency.name.split('/');
        final base = segments.first;
        // Flutter, the plugin's own subspecs, sibling plugins and pods with a
        // known Swift package are handled by the existing plugin paths.
        if (base == 'Flutter' ||
            base == plugin ||
            pluginNames.contains(base) ||
            swiftPackageFor(dependency.name, dependency.requirement) != null) {
          continue;
        }
        rootConstraints.add(
          PodConstraint(dependency.name, dependency.requirement ?? '', plugin),
        );
        owners.putIfAbsent(base, () => <String>{}).add(plugin);
        if (segments.length == 1) bare.add(base);
        if (segments.length > 1) {
          pluginSubspecs
              .putIfAbsent(base, () => <String>{})
              .add(segments.skip(1).join('/'));
        }
      }
    }
    if (rootConstraints.isEmpty || !config.enabled) {
      return const PodConversionPlan(pods: {}, fingerprint: '');
    }

    // A Flutter project keeps it in ios/ (plan §4); the root is a fallback.
    // Without one, ios/xcross-pods.lock pins what an earlier build chose
    // (plan Q2), so every machine gets the same versions.
    final podfileLock = [
      fileFactory(p.join(projectRoot, 'ios', 'Podfile.lock')),
      fileFactory(p.join(projectRoot, 'Podfile.lock')),
    ].where((file) => file.existsSync()).firstOrNull;
    final xcrossLock = fileFactory(
      p.join(projectRoot, 'ios', XcrossPodsLock.defaultFileName),
    );
    final lockFile =
        podfileLock ?? (xcrossLock.existsSync() ? xcrossLock : null);
    final lock = lockFile == null
        ? null
        : PodfileLock.parse(lockFile.readAsStringSync());
    final lockPins = {
      for (final entry in lock?.pods.entries ?? <MapEntry<String, LockedPod>>[])
        entry.key: entry.value.version,
    };

    final failures = <String, PodResolveFailure>{
      for (final pod in config.skipped.where(owners.containsKey))
        pod: const PodResolveFailure('skipped_by_user'),
    };
    final roots = rootConstraints
        .where((root) => !config.skipped.contains(_base(root.name)))
        .toList();
    final rootRequirements = <String, List<String>>{};
    for (final root in roots) {
      rootRequirements
          .putIfAbsent(_base(root.name), () => [])
          .add(root.requirement);
    }

    // Load candidate versions for the roots and everything they can reach.
    // Only plugin (root) requirements filter candidates here: constraints of
    // a parent version the resolver may not pick must not hide versions.
    final available = <String, List<PodCandidate>>{};
    final specs = <String, Map<String, Object?>>{};
    final parents = <String, Set<String>>{};
    final pending = <String>[...rootRequirements.keys];
    final loaded = <String>{};
    while (pending.isNotEmpty) {
      final pod = pending.removeLast();
      if (!loaded.add(pod)) continue;
      final List<String>? versions;
      try {
        versions = offline ? cdn.cachedVersions(pod) : await cdn.versions(pod);
      } on PodNotOnCdn {
        failures[pod] = const PodResolveFailure('not_on_cdn');
        continue;
      } on Object catch (error) {
        failures[pod] = PodResolveFailure(
          'download_failed',
          'pod index: $error',
        );
        continue;
      }
      if (versions == null) {
        failures[pod] = const PodResolveFailure(
          'download_failed',
          'not in the local pod cache and the build is offline',
        );
        continue;
      }
      final pin = lockPins[pod];
      final requirements = rootRequirements[pod] ?? const <String>[];
      final candidates = versions.where((version) {
        // One odd entry in the public index must not stop the build.
        final parsed = PodVersion.tryParse(version);
        if (parsed == null) return false;
        return version == pin ||
            requirements.every(
              (requirement) => PodRequirement(requirement).allows(parsed),
            );
      });
      String? loadError;
      var candidateCount = 0;
      var noIos = 0;
      for (final version in candidates) {
        candidateCount++;
        final CachedPodSpec? cached;
        try {
          cached = offline
              ? cdn.cachedSpec(pod, version)
              : await cdn.spec(pod, version);
        } on Object catch (error) {
          loadError = 'podspec $version: $error';
          continue;
        }
        if (cached == null) {
          loadError = 'podspec $version is not in the local pod cache';
          continue;
        }
        final decoded = jsonDecode(cached.json);
        if (decoded is! Map) {
          loadError = 'podspec $version is not a JSON object';
          continue;
        }
        final spec = {
          for (final entry in decoded.entries) '${entry.key}': entry.value,
        };
        final minimum = _iosMinimum(spec);
        if (minimum == null) {
          noIos++;
          continue;
        }
        specs['$pod@$version'] = spec;
        final consumer = const PodConsumer().build(
          spec,
          selected: _selection(
            spec,
            pod,
            pluginSubspecs[pod] ?? const {},
            bare: bare.contains(pod),
          )?.toList(),
        );
        final dependencies = <PodConstraint>[];
        final raw = consumer.attributes['dependencies'];
        if (raw is Map) {
          for (final entry in raw.entries) {
            final name = '${entry.key}';
            final dependency = _base(name);
            if (dependency == pod) continue;
            final value = entry.value;
            dependencies.add(
              PodConstraint(
                name,
                value is List ? value.join(', ') : '${value ?? ''}',
                pod,
              ),
            );
            parents.putIfAbsent(dependency, () => <String>{}).add(pod);
            if (!loaded.contains(dependency) &&
                !config.skipped.contains(dependency)) {
              pending.add(dependency);
            }
          }
        }
        available
            .putIfAbsent(pod, () => [])
            .add(
              PodCandidate(
                version: version,
                iosMinimum: minimum,
                dependencies: dependencies,
              ),
            );
      }
      if (candidateCount > 0 && (available[pod]?.isEmpty ?? true)) {
        failures[pod] = noIos == candidateCount
            ? const PodResolveFailure('no_ios')
            : PodResolveFailure('download_failed', loadError);
      }
    }

    // Resolve the roots that can still be satisfied. A failure removes only
    // the roots that need the failing pod, directly or transitively; a
    // transitive pod that could not be loaded surfaces as a conflict naming it.
    var remaining = roots
        .where((root) => !failures.containsKey(_base(root.name)))
        .toList();
    var resolution = const PodResolution({}, [], {}, {}, {});
    while (remaining.isNotEmpty) {
      try {
        resolution = resolver.resolve(
          roots: remaining,
          available: available,
          iosTarget: iosDeploymentTarget,
          lockPins: lockPins,
        );
        break;
      } on PodIosMinimum catch (error) {
        final failed = _implicatedRoots({error.pod}, remaining, available);
        for (final pod in failed) {
          failures[pod] = PodResolveFailure(
            'ios_minimum',
            error.toString(),
            pod == error.pod ? null : error.pod,
          );
        }
        remaining = _without(remaining, failed);
      } on PodResolveConflict catch (error) {
        final named = error.constraints.map((c) => _base(c.name)).toSet();
        final failed = _implicatedRoots(named, remaining, available);
        final cause = named.firstWhere(failures.containsKey, orElse: () => '');
        for (final pod in failed) {
          failures[pod] = cause.isEmpty
              ? PodResolveFailure('resolve_conflict', error.toString())
              : PodResolveFailure(
                  failures[cause]!.reason,
                  'needs pod $cause: ${failures[cause]!.detail ?? failures[cause]!.reason}',
                  cause,
                );
        }
        remaining = _without(remaining, failed);
      }
    }

    if (podfileLock == null &&
        resolution.pods.isNotEmpty &&
        xcrossLock.parent.existsSync()) {
      final text = const XcrossPodsLock().serialize(
        pods: resolution.pods,
        subspecs: resolution.subspecs,
      );
      if (!xcrossLock.existsSync() || xcrossLock.readAsStringSync() != text) {
        xcrossLock.writeAsStringSync(text);
      }
    }

    final result = <String, PlannedConversionPod>{};
    final causes = failures.values.map((failure) => failure.cause).toSet();
    for (final MapEntry(key: pod, value: failure) in failures.entries) {
      // Report roots, and the transitive pods that caused a root to fail.
      if (!owners.containsKey(pod) && !causes.contains(pod)) continue;
      result[pod] = PlannedConversionPod(
        name: pod,
        requiredBy: {...?owners[pod], ...?parents[pod]},
        classification: 'unsupported',
        version: lockPins[pod],
        reason: failure.reason,
        detail: failure.detail,
      );
    }

    final converted = <String, String>{};
    final chosenSubspecs = <String, Set<String>>{};
    final bareResolved = {
      for (final constraint in [
        ...roots,
        for (final pod in resolution.pods.values) ...pod.dependencies,
      ])
        if (!constraint.name.contains('/')) constraint.name,
    };
    for (final name in _dependencyOrder(resolution)) {
      final candidate = resolution.pods[name]!;
      final version = candidate.version;
      final requiredBy = {...?owners[name], ...?resolution.requiredBy[name]};
      final source = resolution.sources[name];
      PlannedConversionPod unsupported(
        String reason, {
        String? kind,
        String? detail,
      }) => PlannedConversionPod(
        name: name,
        requiredBy: requiredBy,
        classification: 'unsupported',
        version: version,
        kind: kind,
        reason: reason,
        detail: detail,
        source: source,
      );

      final rawSpec = specs['$name@$version'];
      if (rawSpec == null) {
        result[name] = unsupported(
          'download_failed',
          detail: 'podspec $version is missing from the pod cache',
        );
        continue;
      }
      final selected =
          _selection(rawSpec, name, {
            ...?pluginSubspecs[name],
            ...?resolution.subspecs[name],
          }, bare: bare.contains(name) || bareResolved.contains(name)) ??
          <String>{};
      chosenSubspecs[name] = selected;
      final consumer = const PodConsumer().build(
        rawSpec,
        selected: selected.isEmpty ? null : selected.toList(),
      );
      final kind = podKindOf(consumer.attributes);
      if (rawSpec['prepare_command'] != null) {
        result[name] = unsupported('prepare_command', kind: kind);
        continue;
      }
      if (consumer.attributes['script_phases'] != null ||
          rawSpec['script_phases'] != null) {
        result[name] = unsupported('script_phases', kind: kind);
        continue;
      }
      if (!config.kinds.contains(kind)) {
        result[name] = unsupported('not_yet_supported', kind: kind);
        continue;
      }
      final dependencies = {
        for (final dependency in candidate.dependencies)
          if (_base(dependency.name) != name) _base(dependency.name),
      };
      final blocked = dependencies.where(
        (dependency) => !converted.containsKey(dependency),
      );
      if (blocked.isNotEmpty) {
        final first = blocked.first;
        final cause = result[first];
        result[name] = unsupported(
          cause?.reason ?? 'conversion_failed',
          kind: kind,
          detail:
              'needs pod $first: ${cause?.detail ?? cause?.reason ?? 'not converted'}',
        );
        continue;
      }
      try {
        final output = await materialize(
          pod: name,
          version: version,
          kind: kind,
          spec: rawSpec,
          subspecs: selected,
          distribution: distribution,
          iosDeploymentTarget: iosDeploymentTarget,
          dependencies: {
            for (final dependency in dependencies)
              dependency: converted[dependency]!,
          },
          offline: offline,
        );
        converted[name] = output.module;
        result[name] = PlannedConversionPod(
          name: name,
          requiredBy: requiredBy,
          classification: 'converted',
          version: version,
          kind: kind,
          source: source,
          packagePath: output.path,
          module: output.module,
        );
      } on PodConversionUnsupported catch (error) {
        result[name] = unsupported(
          error.reason,
          kind: kind,
          detail: error.detail,
        );
      } on PodDownloadFailed catch (error) {
        result[name] = unsupported(
          'download_failed',
          kind: kind,
          detail: error.reason,
        );
      } on Object catch (error) {
        result[name] = unsupported(
          'conversion_failed',
          kind: kind,
          detail: '$error',
        );
      }
    }

    String stableSubspecs(String pod) {
      final selected = (chosenSubspecs[pod] ?? const <String>{}).toList()
        ..sort();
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
        [
          '${entry.key}@${entry.value.version}',
          entry.value.kind,
          entry.value.classification,
          entry.value.reason ?? '',
          stableSubspecs(entry.key),
          entry.value.packagePath ?? '',
        ].join(':'),
    ].join('|');
    return PodConversionPlan(
      pods: result,
      fingerprint: sha256.convert(utf8.encode(identity)).toString(),
      warnings: resolution.warnings,
      plugins: pluginNames,
    );
  }

  static String _base(String name) => name.split('/').first;

  /// CocoaPods' subspec choice for [pod]: the [explicit] subspecs, its
  /// default subspecs too when the bare pod is also asked for ([bare]), and
  /// every subspec those depend on inside the pod (TensorFlowLiteC/CoreML
  /// needs TensorFlowLiteC/Core). Null means "the defaults".
  static Set<String>? _selection(
    Map<String, Object?> spec,
    String pod,
    Set<String> explicit, {
    required bool bare,
  }) {
    if (explicit.isEmpty) return null;
    final selected = {...explicit, if (bare) ..._defaultSubspecs(spec)};
    var grew = true;
    while (grew) {
      grew = false;
      for (final name in selected.toList()) {
        for (final dependency in _subspecDependencies(spec, name)) {
          if (dependency.startsWith('$pod/') &&
              selected.add(dependency.substring(pod.length + 1))) {
            grew = true;
          }
        }
      }
    }
    return selected;
  }

  static List<Map<Object?, Object?>> _children(Map<Object?, Object?> node) => [
    if (node['subspecs'] case final List<Object?> list)
      for (final child in list)
        if (child is Map) child,
  ];

  static List<String> _defaultSubspecs(Map<String, Object?> spec) {
    final defaults = spec['default_subspecs'] ?? spec['default_subspec'];
    if (defaults is String) {
      return defaults == ':none' || defaults == 'none' ? const [] : [defaults];
    }
    if (defaults is List) return [for (final name in defaults) '$name'];
    return [for (final child in _children(spec)) '${child['name']}'];
  }

  /// The dependency names of the subspec at [path] (CoreML, A/B).
  static List<String> _subspecDependencies(
    Map<String, Object?> spec,
    String path,
  ) {
    Map<Object?, Object?>? node = spec;
    for (final part in path.split('/')) {
      node = _children(
        node!,
      ).where((child) => '${child['name']}' == part).firstOrNull;
      if (node == null) return const [];
    }
    return [
      for (final source in [node, node!['ios']])
        if (source is Map && source['dependencies'] is Map)
          for (final key in (source['dependencies'] as Map).keys) '$key',
    ];
  }

  /// The iOS minimum from `platforms.ios` or `ios.deployment_target`;
  /// `null` when the spec declares platforms without iOS.
  static String? _iosMinimum(Map<String, Object?> spec) {
    final platforms = spec['platforms'];
    if (platforms is Map) {
      if (!platforms.containsKey('ios')) return null;
      return '${platforms['ios'] ?? '0'}';
    }
    final ios = spec['ios'];
    if (ios is Map && ios['deployment_target'] != null) {
      return '${ios['deployment_target']}';
    }
    return '0';
  }

  /// Every pod any loaded version of [pod] can reach, [pod] included.
  static Set<String> _reachable(
    String pod,
    Map<String, List<PodCandidate>> available,
  ) {
    final seen = <String>{};
    final stack = [pod];
    while (stack.isNotEmpty) {
      final next = stack.removeLast();
      if (!seen.add(next)) continue;
      for (final candidate in available[next] ?? const <PodCandidate>[]) {
        for (final dependency in candidate.dependencies) {
          stack.add(_base(dependency.name));
        }
      }
    }
    return seen;
  }

  /// The root pods among [remaining] that can reach any of [pods]; every
  /// remaining root when none can, so resolution always makes progress.
  static Set<String> _implicatedRoots(
    Set<String> pods,
    List<PodConstraint> remaining,
    Map<String, List<PodCandidate>> available,
  ) {
    final rootPods = remaining.map((root) => _base(root.name)).toSet();
    final implicated = {
      for (final root in rootPods)
        if (_reachable(root, available).any(pods.contains)) root,
    };
    return implicated.isEmpty ? rootPods : implicated;
  }

  static List<PodConstraint> _without(
    List<PodConstraint> roots,
    Set<String> pods,
  ) => roots.where((root) => !pods.contains(_base(root.name))).toList();

  /// Resolved pods with every dependency before its dependents.
  static List<String> _dependencyOrder(PodResolution resolution) {
    final order = <String>[];
    final visiting = <String>{};
    final done = <String>{};
    void visit(String pod) {
      if (done.contains(pod) || !visiting.add(pod)) return;
      for (final dependency in resolution.pods[pod]!.dependencies) {
        final base = _base(dependency.name);
        if (base != pod && resolution.pods.containsKey(base)) visit(base);
      }
      visiting.remove(pod);
      done.add(pod);
      order.add(pod);
    }

    for (final pod in resolution.pods.keys.toList()..sort()) {
      visit(pod);
    }
    return order;
  }
}
