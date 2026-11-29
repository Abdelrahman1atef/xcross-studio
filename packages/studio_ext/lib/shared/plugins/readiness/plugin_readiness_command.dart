// studio: 052 — local-only Swift Package Manager readiness report.
import 'dart:convert';

import 'package:args/command_runner.dart';
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/plugin_status.dart';
import 'package:studio_ext/shared/plugins/plugin_command.dart';
import 'package:studio_ext/shared/plugins/readiness/locked_plugin_resolver.dart';
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:studio_ext/shared/plugins/readiness/project_readiness_checks.dart';
import 'package:studio_ext/shared/plugins/readiness/verdict_cache.dart';
import 'package:studio_ext/shared/plugins/readiness/pub_dev_client.dart';
import 'package:studio_ext/shared/plugins/readiness/upgrade_advisor.dart';
import 'package:studio_ext/shared/pods/pod_graph_planner.dart';
import 'package:yaml/yaml.dart';

final class PluginReadinessCommand extends Command<void> {
  PluginReadinessCommand({
    required this.fileSystem,
    required this.paths,
    required this.write,
    this.environment = const {},
    this.cacheRoot,
    this.planPods,
    this.installedFlutterVersion,
    this.pubDevClient,
    this.dartVersion,
    this.statusReader,
  }) {
    argParser
      ..addOption('project', defaultsTo: '.', help: 'Flutter project folder.')
      ..addFlag('json', negatable: false, help: 'Print one JSON object.')
      ..addFlag(
        'offline',
        defaultsTo: false,
        help: 'Use local files only; do not fetch online upgrade advice.',
      )
      ..addFlag(
        'refresh',
        negatable: false,
        help: 'Refresh online upgrade advice.',
      );
  }

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final void Function(String) write;
  final Map<String, String> environment;
  final String? cacheRoot;
  final Future<PodGraphPlan> Function(
    String project,
    Map<String, List<String>> shippedPodAliases,
  )?
  planPods;
  final Future<String?> Function(String project)? installedFlutterVersion;
  final PubDevClient? pubDevClient;
  final Future<String?> Function(String project)? dartVersion;
  final List<PluginStatus> Function(String project, PodGraphPlan? podPlan)?
  statusReader;

  @override
  String get name => 'readiness';

  @override
  String get description =>
      'Check locked iOS plugins for Swift Package Manager support (offline).';

  @override
  Future<void> run() async {
    final project = argResults!.option('project')!;
    final installedVersion = await installedFlutterVersion?.call(project);
    final declaredSdk = ProjectReadinessChecks(
      fileSystem: fileSystem,
      paths: paths,
    ).declaredFlutterSdk(project);
    final declaredVersion = declaredSdk?.version;
    final offline = argResults!.flag('offline');
    var projectDart = installedVersion == null
        ? null
        : await dartVersion?.call(project);
    if (installedVersion == null && declaredVersion != null) {
      projectDart = await pubDevClient?.dartForFlutter(
        declaredVersion,
        offline: offline,
      );
    }
    final packages = LockedPluginResolver(
      fileSystem: fileSystem,
      paths: paths,
      environment: environment,
    ).resolve(project);
    final cache = cacheRoot == null
        ? null
        : VerdictCache(
            fileSystem: fileSystem,
            paths: paths,
            cacheRoot: cacheRoot!,
          );
    final verdicts = cache?.read() ?? <String, PluginVerdict>{};
    final packageVerdicts = <String, PluginVerdict>{};
    final plugins = <Map<String, Object?>>[];
    final pluginPackages = <LockedPackage>[];
    for (final package in packages) {
      final pubspec = package.root == null
          ? null
          : fileSystem.file(paths.join(package.root!, 'pubspec.yaml'));
      if (pubspec == null || !pubspec.existsSync()) {
        if (package.direct && _isDirectIosPlugin(project, package.name)) {
          pluginPackages.add(package);
          plugins.add({
            'name': package.name,
            'version': package.version,
            'implementation': null,
            'implementationVersion': null,
            'source': package.source,
            'direct': package.direct,
            'spm': 'unknown',
            'reason':
                'package is missing from the local cache; run flutter pub get',
            'frameworkDependency': null,
            'iosMinimum': null,
            'studioBuild': 'unknown',
            'level': 'info',
            'advice': null,
          });
        }
        continue;
      }
      final cacheKey = '${package.name}@${package.version}';
      final immutable = package.source == 'hosted' && package.publicHosted;
      final cached = immutable ? verdicts[cacheKey] : null;
      final verdict =
          cached == null || (cached.spm == 'yes' && cached.podAliases == null)
          ? inspectPluginPackage(fileSystem, paths, package)
          : cached;
      if (immutable && verdict.spm != 'unknown') verdicts[cacheKey] = verdict;
      packageVerdicts[package.name] = verdict;
      // Ignore ordinary Dart dependencies. A missing cache package remains
      // unknown because its plugin metadata cannot be inspected offline.
      if (verdict.reason == 'package does not declare an iOS plugin') continue;
      if (verdict.reason == 'no iOS platform is declared' ||
          verdict.reason ==
              'iOS platform has no native plugin implementation') {
        continue;
      }
      pluginPackages.add(package);
      plugins.add({
        'name': package.name,
        'version': package.version,
        'implementation': null,
        'implementationVersion': null,
        'source': package.source,
        'direct': package.direct,
        ...verdict.toJson(),
        'studioBuild': 'unknown',
        'level': verdict.spm == 'yes'
            ? (verdict.frameworkDependency == false &&
                      _spmBand(installedVersion ?? declaredVersion) == 'default'
                  ? 'info'
                  : 'ok')
            : verdict.spm == 'no'
            ? 'warning'
            : 'info',
        'advice': null,
      });
    }
    try {
      final podPlan = await planPods?.call(project, {
        for (final entry in packageVerdicts.entries)
          if (entry.value.podAliases case final aliases?) entry.key: aliases,
      });
      final statuses =
          statusReader?.call(project, podPlan) ??
          readPluginStatus(
            ProjectPlugins(fileSystem, paths),
            project,
            podPlan: podPlan,
          );
      final byName = {for (final status in statuses) status.name: status};
      for (final row in plugins) {
        final build = _studioBuild(byName[row['name']]);
        row['studioBuild'] = build;
        if (build == 'left_out') row['level'] = 'error';
      }
    } on Object {
      // The lock and cached package verdicts still work before pub get.
    }
    final byName = {
      for (final package in pluginPackages) package.name: package,
    };
    final grouped = <String, Map<String, Object?>>{};
    for (final plugin in plugins) {
      final package = byName[plugin['name']];
      if (package == null) continue;
      final appFacing = package.name;
      grouped[appFacing] = {...plugin};
    }
    for (final appPackage in packages) {
      final implementationName = _defaultPackage(
        appPackage.root,
        appPackage.name,
      );
      if (implementationName == null) continue;
      final implementationRow = grouped.remove(implementationName);
      if (implementationRow == null) continue;
      grouped[appPackage.name] = {
        ...implementationRow,
        'name': appPackage.name,
        'version': appPackage.version,
        'implementation': implementationName,
        'implementationVersion': implementationRow['version'],
        'direct': appPackage.direct,
        'source': appPackage.source,
      };
    }
    plugins
      ..clear()
      ..addAll(grouped.values);
    var online = false;
    var stale = false;
    final publicPackages = {
      for (final package in packages)
        if (package.source == 'hosted' && package.publicHosted) package.name,
    };
    if (!offline && pubDevClient != null) {
      online = true;
      for (final plugin in plugins) {
        if (plugin['spm'] != 'no' || plugin['source'] != 'hosted') continue;
        final name = plugin['name']! as String;
        final implementation = plugin['implementation'] as String? ?? name;
        if (!publicPackages.contains(name) ||
            !publicPackages.contains(implementation)) {
          continue;
        }
        final versions = await pubDevClient!.versions(implementation);
        if (versions == null) {
          stale = true;
          continue;
        }
        stale = stale || versions.stale;
        final appVersions = implementation == name
            ? null
            : await pubDevClient!.versions(name);
        if (implementation != name && appVersions == null) {
          stale = true;
          continue;
        }
        stale = stale || (appVersions?.stale ?? false);
        _addKnownVerdicts(implementation, versions, verdicts);
        final advice = await const UpgradeAdvisor().advise(
          package: name,
          implementationPackage: implementation,
          currentConstraint: _dependencyConstraint(project, name),
          appFacingConstraint: _dependencyConstraint(project, name),
          versions: versions,
          appFacingVersions: appVersions,
          lockedVersion: plugin['version'] as String?,
          lockedImplementationVersion:
              plugin['implementationVersion'] as String?,
          verdicts: verdicts,
          dartVersion: projectDart,
          flutterVersion: installedVersion ?? declaredVersion,
          judgeVersion: (version) async {
            if (!versions.stale && version.version == versions.latest) {
              final score = await pubDevClient!.judgeLatestScore(
                implementation,
              );
              if (score != null) {
                verdicts['$implementation@${version.version}'] = score;
                return score;
              }
            }
            final raw = versions.versions.firstWhere(
              (candidate) => candidate.version == version.version,
            );
            final archiveUrl = versions.archiveUrls[raw.version];
            final judged = archiveUrl == null
                ? null
                : await pubDevClient!.judgeArchive(
                    name: implementation,
                    version: raw.version,
                    archiveUrl: archiveUrl,
                  );
            if (judged == null) return null;
            final result = judged.toVerdict();
            verdicts['$implementation@${raw.version}'] = result;
            return result;
          },
        );
        plugin['advice'] = advice;
        if (plugin['level'] != 'error' &&
            (advice['kind'] == 'upgrade' ||
                advice['kind'] == 'upgrade_flutter' ||
                advice['kind'] == 'alternative')) {
          plugin['level'] = 'warning';
        }
      }
    } else if (offline && pubDevClient != null) {
      for (final plugin in plugins) {
        if (plugin['spm'] != 'no' || plugin['source'] != 'hosted') continue;
        final name = plugin['name']! as String;
        final implementation = plugin['implementation'] as String? ?? name;
        if (!publicPackages.contains(name) ||
            !publicPackages.contains(implementation)) {
          continue;
        }
        final versions = pubDevClient!.cachedVersions(implementation);
        if (versions == null) continue;
        stale = stale || versions.stale;
        final appVersions = implementation == name
            ? null
            : pubDevClient!.cachedVersions(name);
        if (implementation != name && appVersions == null) continue;
        stale = stale || (appVersions?.stale ?? false);
        _addKnownVerdicts(implementation, versions, verdicts);
        plugin['advice'] = await const UpgradeAdvisor().advise(
          package: name,
          implementationPackage: implementation,
          currentConstraint: _dependencyConstraint(project, name),
          appFacingConstraint: _dependencyConstraint(project, name),
          versions: versions,
          appFacingVersions: appVersions,
          lockedVersion: plugin['version'] as String?,
          lockedImplementationVersion:
              plugin['implementationVersion'] as String?,
          verdicts: verdicts,
          dartVersion: projectDart,
          flutterVersion: installedVersion ?? declaredVersion,
          judgeVersion: null,
        );
      }
    }
    for (final plugin in plugins) {
      if (plugin['advice'] case final Map<String, Object?> advice
          when advice['kind'] == 'upgrade' && plugin['direct'] == true) {
        advice['command'] = [
          'plugin',
          'upgrade',
          plugin['name'],
          '--to',
          advice['to'],
        ];
      }
    }
    cache?.write(verdicts);
    final ready = plugins.where((plugin) => plugin['spm'] == 'yes').length;
    final unknown = plugins
        .where((plugin) => plugin['spm'] == 'unknown')
        .length;
    final leftOut = plugins
        .where((plugin) => plugin['studioBuild'] == 'left_out')
        .length;
    final summary = {
      'plugins': plugins.length,
      'ready': ready,
      'cocoapodsOnly': plugins.length - ready - unknown,
      'leftOut': leftOut,
      'unknown': unknown,
      'upgradable': plugins.where((plugin) {
        final advice = plugin['advice'];
        return advice is Map &&
            {'upgrade', 'upgrade_flutter'}.contains(advice['kind']);
      }).length,
    };
    if (argResults!.flag('json')) {
      write(
        '${jsonEncode({
          'v': 1,
          'type': 'plugin_readiness',
          'project': project,
          'online': online,
          'stale': stale,
          'flutter': {'installed': installedVersion, 'declared': declaredVersion, 'declaredIn': declaredSdk?.source, 'dart': projectDart, 'spm': _spmBand(installedVersion ?? declaredVersion)},
          'summary': summary,
          'checks': [
            for (final check in ProjectReadinessChecks(fileSystem: fileSystem, paths: paths).inspect(project, flutterVersion: installedVersion ?? declaredVersion, pluginMinimums: [for (final verdict in packageVerdicts.values)
              if (verdict.iosMinimum != null) verdict.iosMinimum!])) check.toJson(),
          ],
          'plugins': plugins,
        })}\n',
      );
      return;
    }
    final out = StringBuffer()
      ..writeln(
        'Swift Package Manager readiness: $ready of ${plugins.length} iOS plugins ready',
      );
    if (installedVersion != null || declaredVersion != null) {
      final version = installedVersion ?? declaredVersion!;
      final band = _spmBand(version);
      out.writeln(
        'Flutter $version: '
        '${band == 'default'
            ? 'SwiftPM is the default'
            : band == 'opt_in'
            ? 'SwiftPM is opt-in'
            : 'SwiftPM is unavailable'}'
        '${band == 'default' ? '.' : '; it is the default from Flutter 3.44.'}',
      );
      if (declaredVersion != null) {
        out.writeln(
          'Declared Flutter $declaredVersion (from ${declaredSdk?.source ?? 'FVM config'}).',
        );
      }
    }
    for (final plugin in plugins) {
      final mark = plugin['spm'] == 'yes'
          ? '✓'
          : plugin['spm'] == 'no'
          ? '!'
          : 'i';
      out.writeln(
        '$mark ${plugin['name']} ${plugin['version'] ?? ''}  ${plugin['reason']}',
      );
      if (plugin['implementation'] case final String implementation) {
        out.writeln(
          '  iOS implementation: $implementation ${plugin['implementationVersion'] ?? ''}',
        );
      }
      if (plugin['studioBuild'] == 'left_out') {
        out.writeln('  Left out of Studio builds.');
      } else if (plugin['studioBuild'] == 'converted') {
        out.writeln('  Studio builds this plugin with converted pods.');
      } else if (plugin['spm'] == 'no' && plugin['studioBuild'] == 'drafted') {
        out.writeln(
          '  Studio drafts it today; CocoaPods-only for macOS builds.',
        );
      }
      final advice = plugin['advice'];
      if (advice is Map<String, Object?>) {
        if (advice['kind'] == 'upgrade' ||
            advice['kind'] == 'upgrade_flutter') {
          out.writeln(
            '  Fix: upgrade to ${advice['to']}${advice['firstSpm'] == null ? '' : ' (SwiftPM since ${advice['firstSpm']})'}${advice['needsFlutter'] == null ? '' : '; needs Flutter ${advice['needsFlutter']}'}${advice['constraintChange'] == true ? '; pubspec constraint must change' : ''}',
          );
        } else if (advice['alternative'] != null) {
          out.writeln('  Alternative: ${advice['alternative']}');
        } else if (advice['kind'] == 'none') {
          out.writeln('  No stable version supports SwiftPM yet.');
        }
        if (advice['beta'] case final String beta) {
          out.writeln('  A beta with SwiftPM support exists: $beta.');
        }
      }
    }
    if (plugins.isEmpty) out.writeln('No resolved iOS plugins.');
    write(out.toString());
  }

  String _spmBand(String? version) {
    if (version == null) return 'unknown';
    final match = RegExp(r'^(\d+)\.(\d+)').firstMatch(version);
    if (match == null) return 'unknown';
    final number =
        int.parse(match.group(1)!) * 100 + int.parse(match.group(2)!);
    return number < 327
        ? 'unavailable'
        : number < 344
        ? 'opt_in'
        : 'default';
  }

  String _dependencyConstraint(String project, String name) {
    final pubspec = fileSystem.file(paths.join(project, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return '*';
    try {
      final data = loadYaml(pubspec.readAsStringSync());
      if (data is Map<Object?, Object?>) {
        for (final section in ['dependencies', 'dev_dependencies']) {
          final values = data[section];
          if (values is Map<Object?, Object?> && values.containsKey(name)) {
            final value = values[name];
            if (value is String) return value;
            if (value is Map<Object?, Object?> && value['version'] is String) {
              return value['version']! as String;
            }
            return '*';
          }
        }
      }
    } on Object {
      return '*';
    }
    return '*';
  }

  String _studioBuild(PluginStatus? status) {
    if (status == null) return 'unknown';
    if (status.problems.any((problem) => problem.code == 'unknown_pods')) {
      return 'left_out';
    }
    if (status.pods.any((pod) => pod.classification == 'converted')) {
      return 'converted';
    }
    if (status.kind == PluginKind.swiftpm ||
        status.kind == PluginKind.handWritten) {
      return 'swiftpm';
    }
    if (status.kind == PluginKind.draft) return 'drafted';
    if (status.kind == PluginKind.noIosCode) return 'swiftpm';
    return 'drafted';
  }

  bool _isDirectIosPlugin(String project, String name) {
    final file = fileSystem.file(paths.join(project, 'pubspec.yaml'));
    if (!file.existsSync()) return false;
    final source = file.readAsStringSync();
    final escaped = RegExp.escape(name);
    return RegExp('^\\s+$escaped\\s*:', multiLine: true).hasMatch(source);
  }

  String? _defaultPackage(String? root, String name) {
    if (root == null) return null;
    final pubspec = fileSystem.file(paths.join(root, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return null;
    try {
      final rootMap = loadYaml(pubspec.readAsStringSync());
      if (rootMap is! Map<Object?, Object?>) return null;
      final flutter = rootMap['flutter'];
      if (flutter is! Map<Object?, Object?>) return null;
      final plugin = flutter['plugin'];
      if (plugin is! Map<Object?, Object?>) return null;
      final platformMap = plugin['platforms'];
      if (platformMap is! Map<Object?, Object?>) return null;
      final ios = platformMap['ios'];
      return ios is Map<Object?, Object?>
          ? ios['default_package'] as String?
          : null;
    } on Object {
      return null;
    }
  }

  void _addKnownVerdicts(
    String name,
    PubPackageVersions metadata,
    Map<String, PluginVerdict> verdicts,
  ) {
    final first = _knownFirstSpm[name];
    if (first == null ||
        !metadata.versions.any((item) => item.version == first)) {
      return;
    }
    // Each seed documents one published release. A later release can remove
    // the manifest, so never infer its verdict from a version comparison.
    verdicts.putIfAbsent(
      '$name@$first',
      () => const PluginVerdict(spm: 'yes', reason: 'Verified SwiftPM release'),
    );
  }

  static const _knownFirstSpm = <String, String>{
    'firebase_core': '3.5.0',
    'url_launcher_ios': '6.3.0',
    'shared_preferences_foundation': '2.4.0',
    'video_player_avfoundation': '2.6.0',
    'image_picker_ios': '0.8.12',
    'camera_avfoundation': '0.9.17',
    'webview_flutter_wkwebview': '3.14.0',
    'connectivity_plus': '6.1.0',
    'device_info_plus': '11.1.0',
    'package_info_plus': '8.1.0',
    'share_plus': '10.1.0',
    'sqflite_darwin': '2.4.1',
    'mobile_scanner': '7.0.0',
    'stripe_ios': '11.4.0',
    'flutter_local_notifications': '19.0.0',
    'purchases_flutter': '9.5.0',
    'agora_rtc_engine': '6.5.3',
    'onesignal_flutter': '5.5.0',
    'google_mobile_ads': '8.0.0',
    'sign_in_with_apple': '8.0.0',
    'permission_handler_apple': '9.4.8',
    'flutter_facebook_auth': '7.1.7',
    'appsflyer_sdk': '6.18.1',
    'flutter_webrtc': '1.6.0',
  };
}
