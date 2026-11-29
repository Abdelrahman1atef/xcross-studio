// studio: 052 — bounded Pub.dev metadata fetching and cache.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:yaml/yaml.dart';

final class PubPackageVersion {
  const PubPackageVersion({
    required this.version,
    required this.dartConstraint,
    required this.flutterConstraint,
    required this.retracted,
    this.dependencies = const {},
  });
  final String version;
  final String? dartConstraint;
  final String? flutterConstraint;
  final bool retracted;
  final Map<String, String> dependencies;
}

final class PubPackageVersions {
  const PubPackageVersions({
    required this.name,
    required this.versions,
    required this.fetchedAt,
    this.archiveUrls = const {},
    this.latest,
    this.etag,
    this.stale = false,
  });
  final String name;
  final List<PubPackageVersion> versions;
  final Map<String, String> archiveUrls;
  final String? latest;
  final DateTime fetchedAt;
  final String? etag;
  final bool stale;
}

final class PluginArchiveVerdict {
  const PluginArchiveVerdict({
    required this.name,
    required this.version,
    required this.spm,
    required this.hasPodspec,
    required this.frameworkDependency,
    required this.iosMinimum,
  });
  final String name;
  final String version;
  final bool spm;
  final bool hasPodspec;
  final bool frameworkDependency;
  final int? iosMinimum;

  PluginVerdict toVerdict() => PluginVerdict(
    spm: spm ? 'yes' : 'no',
    reason: spm
        ? 'archive contains Package.swift'
        : 'archive has no Package.swift',
    frameworkDependency: frameworkDependency,
    iosMinimum: iosMinimum,
  );
}

final class PubDevClient {
  PubDevClient({
    required this.fileSystem,
    required this.paths,
    required this.cacheRoot,
    required http.Client client,
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
    Uri? baseUri,
  }) : _client = client,
       _now = now ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed,
       baseUri = baseUri ?? Uri.https('pub.dev', '/api/packages');

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final String cacheRoot;
  final http.Client _client;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _delay;
  final Uri baseUri;
  final Map<String, Future<PubPackageVersions?>> _inFlight = {};
  int _active = 0;
  final List<Completer<void>> _waiters = [];

  String _cacheFile(String name) =>
      paths.join(cacheRoot, 'xcross', 'pub', 'packages', '$name.json');

  PubPackageVersions? cachedVersions(String name) {
    final cached = _read(name);
    if (cached == null) return null;
    if (_now().difference(cached.fetchedAt) < const Duration(hours: 24)) {
      return cached;
    }
    return _stale(cached);
  }

  /// Finds the Dart SDK that accompanies a declared Flutter release.
  Future<String?> dartForFlutter(
    String flutter, {
    required bool offline,
  }) async {
    final platform = paths.separator == r'\' ? 'windows' : 'linux';
    final file = fileSystem.file(
      paths.join(cacheRoot, 'xcross', 'pub', 'flutter-$platform.json'),
    );
    Map<String, String> versions = const {};
    try {
      if (file.existsSync()) {
        final data = jsonDecode(file.readAsStringSync());
        if (data is Map) {
          versions = _constraints(data['versions']);
          final fetched = DateTime.tryParse('${data['fetchedAt']}');
          if (fetched != null &&
              _now().difference(fetched) < const Duration(days: 7)) {
            return versions[flutter];
          }
        }
      }
    } on Object {
      // A missing or damaged cache can be refreshed on the next online check.
    }
    if (offline) return versions[flutter];
    await _acquire();
    try {
      final uri = Uri.https(
        'storage.googleapis.com',
        '/flutter_infra_release/flutter/releases/releases_$platform.json',
      );
      final response = await _client
          .get(uri)
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return versions[flutter];
      final data = jsonDecode(response.body);
      if (data is! Map || data['releases'] is! List) return versions[flutter];
      versions = {
        for (final row
            in (data['releases']! as List<Object?>)
                .whereType<Map<String, Object?>>())
          if (row case {
            'version': final String version,
            'dart_sdk_version': final String sdk,
          })
            version: sdk.split(' ').first,
      };
      file.parent.createSync(recursive: true);
      final staging = file.parent.createTempSync('flutter-releases-');
      final temporary = fileSystem.file(
        paths.join(staging.path, 'releases.json'),
      );
      try {
        temporary.writeAsStringSync(
          jsonEncode({
            'fetchedAt': _now().toIso8601String(),
            'versions': versions,
          }),
        );
        temporary.renameSync(file.path);
      } finally {
        if (temporary.existsSync()) temporary.deleteSync();
        staging.deleteSync();
      }
    } on Object {
      // Keep any previously recorded versions when the catalog is unavailable.
    } finally {
      _release();
    }
    return versions[flutter];
  }

  Future<PluginArchiveVerdict?> judgeArchive({
    required String name,
    required String version,
    required String archiveUrl,
  }) async {
    final uri = Uri.tryParse(archiveUrl);
    if (uri == null || uri.scheme != 'https' || uri.host != 'pub.dev') {
      return null;
    }
    await _acquire();
    try {
      var delay = const Duration(milliseconds: 200);
      for (var attempt = 0; attempt < 5; attempt++) {
        try {
          final request = http.Request('GET', uri)
            ..headers['User-Agent'] = 'xcross-plugin-readiness/1';
          final response = await _client
              .send(request)
              .timeout(const Duration(seconds: 20));
          if (response.statusCode != 200) {
            await response.stream.drain<void>().timeout(
              const Duration(seconds: 20),
            );
          }
          if (response.statusCode == 429 || response.statusCode >= 500) {
            if (attempt == 4) return null;
            await _delay(delay);
            delay *= 2;
            continue;
          }
          if (response.statusCode != 200) return null;
          return await _inspectArchive(response, name, version);
        } on Object {
          if (attempt == 4) return null;
          await _delay(delay);
          delay *= 2;
        }
      }
      return null;
    } finally {
      _release();
    }
  }

  Future<PluginArchiveVerdict> _inspectArchive(
    http.StreamedResponse response,
    String name,
    String version,
  ) async {
    final root = fileSystem.directory(paths.join(cacheRoot, 'xcross', 'pub'));
    root.createSync(recursive: true);
    final temp = root.createTempSync('archive-');
    final tar = fileSystem.file(paths.join(temp.path, 'plugin.tar'));
    try {
      await response.stream
          .transform(gzip.decoder)
          .timeout(const Duration(seconds: 20))
          .pipe(tar.openWrite());
      final input = InputFileStream(tar.path);
      try {
        final archive = TarDecoder().decodeStream(input);
        final files = {
          for (final file in archive.files)
            if (file.isFile) file.name: file,
        };
        final pubspec = files['pubspec.yaml'];
        final metadata = pubspec == null
            ? null
            : loadYaml(utf8.decode(pubspec.content));
        final ios = switch (metadata) {
          {
            'flutter': {
              'plugin': {'platforms': {'ios': final Map<Object?, Object?> ios}},
            },
          } =>
            ios,
          _ => null,
        };
        final folder = ios?['sharedDarwinSource'] == true ? 'darwin' : 'ios';
        final manifest = files['$folder/$name/Package.swift'];
        final hasManifest =
            manifest != null &&
            (ios?['pluginClass'] != null || ios?['ffiPlugin'] == true);
        final source = hasManifest ? utf8.decode(manifest.content) : '';
        return PluginArchiveVerdict(
          name: name,
          version: version,
          spm: hasManifest,
          hasPodspec: files.containsKey('$folder/$name.podspec'),
          frameworkDependency: swiftManifestUsesFlutterFramework(source),
          iosMinimum: swiftManifestIosMinimum(source),
        );
      } finally {
        input.closeSync();
      }
    } finally {
      if (tar.existsSync()) tar.deleteSync();
      temp.deleteSync();
    }
  }

  /// A pub.dev score describes the latest analysed version only.
  Future<PluginVerdict?> judgeLatestScore(String name) async {
    if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(name)) return null;
    await _acquire();
    try {
      final uri = baseUri.replace(path: '${baseUri.path}/$name/score');
      final response = await _client
          .get(uri, headers: {'User-Agent': 'xcross-plugin-readiness/1'})
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return null;
      final Object? data = jsonDecode(response.body);
      if (data case {'tags': final List<Object?> tags}) {
        if (tags.contains('is:swiftpm-plugin')) {
          return const PluginVerdict(
            spm: 'yes',
            reason: 'Latest pub.dev SwiftPM tag',
          );
        }
      }
    } on Object {
      // Use the version archive when the score is unavailable.
    } finally {
      _release();
    }
    return null;
  }

  Future<PubPackageVersions?> versions(String name) async {
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(name)) return null;
    final current = _read(name);
    if (current != null &&
        _now().difference(current.fetchedAt) < const Duration(hours: 24)) {
      return current;
    }
    if (_inFlight[name] case final future?) return await future;
    final future = _fetch(name, current);
    _inFlight[name] = future;
    try {
      return await future;
    } finally {
      unawaited(_inFlight.remove(name));
    }
  }

  PubPackageVersions? _read(String name) {
    final file = fileSystem.file(_cacheFile(name));
    if (!file.existsSync()) return null;
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is! Map<String, Object?> ||
          json['fetchedAt'] is! String ||
          json['versions'] is! List<Object?>) {
        return null;
      }
      return PubPackageVersions(
        name: name,
        etag: json['etag'] as String?,
        latest: json['latest'] as String?,
        fetchedAt:
            DateTime.tryParse(json['fetchedAt']! as String) ??
            DateTime.fromMillisecondsSinceEpoch(0),
        versions: [
          for (final raw in json['versions']! as List<Object?>)
            if (raw is Map<String, Object?>)
              PubPackageVersion(
                version: raw['version']?.toString() ?? '',
                dartConstraint: raw['dart'] as String?,
                flutterConstraint: raw['flutter'] as String?,
                retracted: raw['retracted'] == true,
                dependencies: _constraints(raw['dependencies']),
              ),
        ],
        archiveUrls: _constraints(json['archiveUrls']),
      );
    } on FormatException {
      return null;
    }
  }

  Future<PubPackageVersions?> _fetch(
    String name,
    PubPackageVersions? cached,
  ) async {
    await _acquire();
    try {
      final headers = <String, String>{
        'Accept': 'application/vnd.pub.v2+json',
        'User-Agent': 'xcross-plugin-readiness/1',
        if (cached?.etag != null) 'If-None-Match': cached!.etag!,
      };
      final uri = baseUri.replace(
        path: '${baseUri.path}/${Uri.encodeComponent(name)}',
      );
      final response = await _getMetadata(uri, headers);
      if (response.statusCode == 304 && cached != null) {
        final fresh = PubPackageVersions(
          name: name,
          versions: cached.versions,
          archiveUrls: cached.archiveUrls,
          latest: cached.latest,
          fetchedAt: _now(),
          etag: cached.etag,
        );
        _write(fresh);
        return fresh;
      }
      if (response.statusCode != 200) return _stale(cached);
      final body = jsonDecode(response.body);
      if (body is! Map<String, Object?> || body['versions'] is! List) {
        return _stale(cached);
      }
      final versions = <PubPackageVersion>[];
      final archiveUrls = <String, String>{};
      for (final raw in body['versions']! as List<Object?>) {
        if (raw is! Map<String, Object?>) continue;
        final pubspec = raw['pubspec'];
        final environment = pubspec is Map<String, Object?>
            ? pubspec['environment']
            : null;
        versions.add(
          PubPackageVersion(
            version: raw['version']?.toString() ?? '',
            dartConstraint: environment is Map<String, Object?>
                ? environment['sdk']?.toString()
                : null,
            flutterConstraint: environment is Map<String, Object?>
                ? environment['flutter']?.toString()
                : null,
            retracted: raw['retracted'] == true,
            dependencies: _constraints(
              pubspec is Map ? pubspec['dependencies'] : null,
            ),
          ),
        );
        final archiveUrl = raw['archive_url'];
        if (archiveUrl is String) {
          archiveUrls[raw['version'].toString()] = archiveUrl;
        }
      }
      final fresh = PubPackageVersions(
        name: name,
        versions: versions,
        archiveUrls: archiveUrls,
        latest: switch (body['latest']) {
          {'version': final String version} => version,
          _ => null,
        },
        fetchedAt: _now(),
        etag: response.headers['etag'],
      );
      _write(fresh);
      return fresh;
    } on Object {
      return _stale(cached);
    } finally {
      _release();
    }
  }

  Future<http.Response> _getMetadata(
    Uri uri,
    Map<String, String> headers,
  ) async {
    var wait = const Duration(milliseconds: 200);
    for (var attempt = 0; ; attempt++) {
      try {
        final response = await _client
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 20));
        if ((response.statusCode != 429 && response.statusCode < 500) ||
            attempt == 5) {
          return response;
        }
      } on Object {
        if (attempt == 5) rethrow;
      }
      await _delay(wait);
      wait *= 2;
    }
  }

  PubPackageVersions? _stale(PubPackageVersions? cached) => cached == null
      ? null
      : PubPackageVersions(
          name: cached.name,
          versions: cached.versions,
          archiveUrls: cached.archiveUrls,
          latest: cached.latest,
          fetchedAt: cached.fetchedAt,
          etag: cached.etag,
          stale: true,
        );

  void _write(PubPackageVersions value) {
    final file = fileSystem.file(_cacheFile(value.name));
    file.parent.createSync(recursive: true);
    final temporary = fileSystem.file('${file.path}.tmp');
    temporary.writeAsStringSync(
      jsonEncode({
        'fetchedAt': value.fetchedAt.toIso8601String(),
        'etag': value.etag,
        'latest': value.latest,
        'versions': [
          for (final version in value.versions)
            {
              'version': version.version,
              'dart': version.dartConstraint,
              'flutter': version.flutterConstraint,
              'retracted': version.retracted,
              'dependencies': version.dependencies,
            },
        ],
        'archiveUrls': value.archiveUrls,
      }),
    );
    try {
      temporary.renameSync(file.path);
    } on FileSystemException {
      if (!file.existsSync()) rethrow;
      temporary.deleteSync();
      file.writeAsStringSync(
        jsonEncode({
          'fetchedAt': value.fetchedAt.toIso8601String(),
          'etag': value.etag,
          'latest': value.latest,
          'versions': [
            for (final version in value.versions)
              {
                'version': version.version,
                'dart': version.dartConstraint,
                'flutter': version.flutterConstraint,
                'retracted': version.retracted,
                'dependencies': version.dependencies,
              },
          ],
          'archiveUrls': value.archiveUrls,
        }),
      );
    }
  }

  Map<String, String> _constraints(Object? raw) => {
    if (raw is Map)
      for (final entry in raw.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
  };

  Future<void> _acquire() async {
    if (_active >= 4) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
      return;
    }
    _active++;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
    } else {
      _active--;
    }
  }
}
