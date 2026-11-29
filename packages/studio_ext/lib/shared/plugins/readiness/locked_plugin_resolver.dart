// studio: 052 — resolve plugin versions from pub's lock without `pub get`.
import 'dart:convert';
import 'dart:io';

import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// A package pinned by the project's `pubspec.lock`.
final class LockedPackage {
  const LockedPackage({
    required this.name,
    required this.version,
    required this.source,
    required this.root,
    required this.direct,
    this.sharedDarwinSource = false,
    this.publicHosted = true,
  });

  final String name;
  final String? version;
  final String source;
  final String? root;
  final bool direct;
  final bool sharedDarwinSource;
  final bool publicHosted;
}

/// Resolves lockfile entries to package directories using only local files.
final class LockedPluginResolver {
  LockedPluginResolver({
    required this.fileSystem,
    required this.paths,
    Map<String, String> environment = const {},
    String? home,
  }) : environment = environment,
       home = home ?? environment['HOME'] ?? environment['USERPROFILE'];

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final Map<String, String> environment;
  final String? home;

  List<LockedPackage> resolve(String projectPath) {
    final project = paths.normalize(paths.absolute(projectPath));
    final workspaceRoot = lockRoot(project);
    final root = workspaceRoot;
    final lock = fileSystem.file(paths.join(root, 'pubspec.lock'));
    if (!lock.existsSync()) return const [];
    final lockData = _asMap(loadYaml(lock.readAsStringSync()));
    final packages = lockData['packages'];
    if (packages is! Map) return const [];
    final direct = _directDependencies(project);
    final config = _packageConfig(root);
    final pluginMetadata = _pluginMetadata(project, lock);
    final result = <LockedPackage>[];
    for (final entry in packages.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final name = entry.key as String;
      final data = _asMap(entry.value);
      final source = data['source'] as String? ?? 'sdk';
      if (source == 'sdk') continue;
      final version = data['version']?.toString();
      final resolvedRoot = _resolveRoot(
        root,
        name,
        source,
        version,
        data,
        config,
      );
      final metadata = pluginMetadata[name];
      final metadataRoot = _metadataRoot(project, name, version, metadata);
      final rootPath = metadataRoot ?? resolvedRoot;
      final shared =
          (metadataRoot != null && metadata?['shared_darwin_source'] == true) ||
          _declaresSharedDarwinSource(rootPath);
      result.add(
        LockedPackage(
          name: name,
          version: version,
          source: source,
          root: rootPath,
          direct: direct.contains(name),
          sharedDarwinSource: shared,
          publicHosted:
              source == 'hosted' &&
              const {
                'pub.dev',
                'pub.dartlang.org',
              }.contains(_hostedName(data['description'])),
        ),
      );
    }
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  /// The directory holding the lockfile for this package or workspace member.
  String lockRoot(String project) {
    final normalizedProject = paths.normalize(paths.absolute(project));
    final memberSpec = fileSystem.file(
      paths.join(normalizedProject, 'pubspec.yaml'),
    );
    if (!memberSpec.existsSync() ||
        _asMap(loadYaml(memberSpec.readAsStringSync()))['resolution'] !=
            'workspace') {
      return normalizedProject;
    }
    var current = normalizedProject;
    while (true) {
      final pubspec = fileSystem.file(paths.join(current, 'pubspec.yaml'));
      if (pubspec.existsSync() &&
          _isWorkspaceFor(
            current,
            normalizedProject,
            pubspec.readAsStringSync(),
          )) {
        return current;
      }
      final parent = paths.dirname(current);
      if (parent == current) return normalizedProject;
      current = parent;
    }
  }

  bool _isWorkspaceFor(String root, String member, String source) {
    final data = _asMap(loadYaml(source));
    final members = data['workspace'];
    if (members is! List<Object?>) return false;
    final relative = paths.relative(member, from: root).replaceAll(r'\', '/');
    return members.any(
      (entry) =>
          entry is String &&
          (entry == relative || _workspacePatternMatches(entry, relative)),
    );
  }

  bool _workspacePatternMatches(String pattern, String relative) {
    if (!pattern.contains('*')) return false;
    final expression = RegExp.escape(
      pattern,
    ).replaceAll(r'\*\*', '.*').replaceAll(r'\*', '[^/]*');
    return RegExp('^$expression\$').hasMatch(relative);
  }

  Set<String> _directDependencies(String project) {
    final file = fileSystem.file(paths.join(project, 'pubspec.yaml'));
    if (!file.existsSync()) return const {};
    final result = <String>{};
    final data = _asMap(loadYaml(file.readAsStringSync()));
    for (final key in ['dependencies', 'dev_dependencies']) {
      if (data[key] case final Map<Object?, Object?> values) {
        result.addAll(values.keys.whereType<String>());
      }
    }
    return result;
  }

  Map<String, Map<String, Object?>> _packageConfig(String root) {
    final file = fileSystem.file(
      paths.join(root, '.dart_tool', 'package_config.json'),
    );
    if (!file.existsSync()) return const {};
    try {
      final data = jsonDecode(file.readAsStringSync());
      final rootMap = _asMap(data);
      final entriesValue = rootMap['packages'];
      if (entriesValue is List<Object?>) {
        final entries = entriesValue;
        final result = <String, Map<String, Object?>>{};
        for (final entry in entries) {
          if (entry is! Map<Object?, Object?>) continue;
          final values = _asMap(entry);
          final name = values['name'];
          final rootUri = values['rootUri'];
          if (name is String && rootUri is String) {
            result[name] = {'rootUri': rootUri};
          }
        }
        return result;
      }
    } on FormatException {
      return const {};
    }
    return const {};
  }

  Map<String, Map<String, Object?>> _pluginMetadata(String project, File lock) {
    final file = fileSystem.file(
      paths.join(project, '.flutter-plugins-dependencies'),
    );
    if (!file.existsSync() ||
        !file.lastModifiedSync().isAfter(lock.lastModifiedSync())) {
      return const {};
    }
    try {
      final data = jsonDecode(file.readAsStringSync());
      final rootMap = _asMap(data);
      final pluginMap = _asMap(rootMap['plugins']);
      final entries = pluginMap['ios'];
      if (entries is List<Object?>) {
        final result = <String, Map<String, Object?>>{};
        for (final entry in entries) {
          if (entry is! Map<Object?, Object?>) continue;
          final values = _asMap(entry);
          if (values['name'] case final String name) result[name] = values;
        }
        return result;
      }
    } on FormatException {
      return const {};
    }
    return const {};
  }

  String? _metadataRoot(
    String project,
    String name,
    String? version,
    Map<String, Object?>? metadata,
  ) {
    if (metadata?['path'] case final String root) {
      final candidate = paths.normalize(
        paths.isAbsolute(root) ? root : paths.join(project, root),
      );
      final pubspec = fileSystem.file(paths.join(candidate, 'pubspec.yaml'));
      if (!pubspec.existsSync()) return null;
      try {
        final data = _asMap(loadYaml(pubspec.readAsStringSync()));
        if (data['name'] == name &&
            (data['version'] ?? '0.0.0').toString() == version) {
          return candidate;
        }
      } on YamlException {
        return null;
      }
    }
    return null;
  }

  String? _resolveRoot(
    String project,
    String name,
    String source,
    String? version,
    Map<String, Object?> data,
    Map<String, Map<String, Object?>> config,
  ) {
    final configuredRoot = _configuredRoot(project, config[name]?['rootUri']);
    if (configuredRoot != null &&
        fileSystem.directory(configuredRoot).existsSync()) {
      return configuredRoot;
    }
    if (source == 'path') {
      final description = data['description'];
      if (description case final Map<Object?, Object?> descriptionMap
          when descriptionMap['path'] is String) {
        final path = descriptionMap['path']! as String;
        return paths.normalize(
          paths.isAbsolute(path) ? path : paths.join(project, path),
        );
      }
    }
    if (source == 'git') {
      final description = data['description'];
      final resolved = description is Map<Object?, Object?>
          ? description['resolved-ref']?.toString()
          : null;
      if (resolved != null) {
        final dir = fileSystem.directory(paths.join(_pubCache(), 'git'));
        if (dir.existsSync()) {
          for (final entity in dir.listSync(followLinks: false)) {
            if (entity is! Directory) continue;
            final nameMatch = RegExp(
              '^${RegExp.escape(name)}-',
            ).hasMatch(paths.basename(entity.path));
            if (!nameMatch || !entity.path.endsWith('-$resolved')) continue;
            if (fileSystem
                .file(paths.join(entity.path, 'pubspec.yaml'))
                .existsSync()) {
              return entity.path;
            }
          }
        }
      }
    }
    if (source != 'hosted' || version == null) return null;
    final host = _hostedName(data['description']);
    final hosts = const {'pub.dev', 'pub.dartlang.org'}.contains(host)
        ? {host, 'pub.dev', 'pub.dartlang.org'}
        : {host};
    for (final hostName in hosts) {
      final candidate = paths.join(
        _pubCache(),
        'hosted',
        hostName,
        '$name-$version',
      );
      if (fileSystem.directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  String? _configuredRoot(String project, Object? rootUri) {
    if (rootUri is! String) return null;
    try {
      final base = Uri.directory(paths.join(project, '.dart_tool'));
      final resolved = base.resolveUri(Uri.parse(rootUri));
      if (resolved.scheme == 'file') {
        return paths.normalize(resolved.toFilePath());
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  bool _declaresSharedDarwinSource(String? root) {
    if (root == null) return false;
    final pubspec = fileSystem.file(paths.join(root, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return false;
    final data = _asMap(loadYaml(pubspec.readAsStringSync()));
    final flutter = _asMap(data['flutter']);
    final plugin = _asMap(flutter['plugin']);
    final platforms = _asMap(plugin['platforms']);
    return _asMap(platforms['ios'])['sharedDarwinSource'] == true;
  }

  String _hostedName(Object? description) {
    if (description is Map<Object?, Object?>) {
      final url = description['url']?.toString();
      if (url != null) return Uri.tryParse(url)?.host ?? 'pub.dev';
    }
    return 'pub.dev';
  }

  String _pubCache() {
    final custom = environment['PUB_CACHE'];
    if (custom != null && custom.isNotEmpty) return paths.normalize(custom);
    if (paths.separator == r'\') {
      final local = environment['LOCALAPPDATA'];
      if (local != null) return paths.join(local, 'Pub', 'Cache');
    }
    return paths.join(home ?? '', '.pub-cache');
  }
}

Map<String, Object?> _asMap(Object? value) => value is Map
    ? {for (final entry in value.entries) entry.key.toString(): entry.value}
    : const {};
