// studio: 052 — bounded Pub.dev client and advisor.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:studio_ext/shared/plugins/readiness/pub_dev_client.dart';
import 'package:studio_ext/shared/plugins/readiness/spm_alternatives.dart';
import 'package:studio_ext/shared/plugins/readiness/upgrade_advisor.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

void main() {
  late Directory temp;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;

  setUp(() => temp = Directory.systemTemp.createTempSync('spm_pubdev_'));
  tearDown(() => temp.deleteSync(recursive: true));

  test(
    'AC-052-7 package metadata is cached and ETag is revalidated once daily',
    () async {
      var requests = 0;
      var sawEtag = false;
      var serviceDown = false;
      final delays = <Duration>[];
      final client = MockClient((request) async {
        requests++;
        if (serviceDown) return http.Response('', 503);
        sawEtag = request.headers['If-None-Match'] == '"v1"';
        if (sawEtag) return http.Response('', 304, headers: {'etag': '"v1"'});
        return http.Response(
          jsonEncode({
            'versions': [
              {
                'version': '1.0.0',
                'archive_url':
                    'https://pub.dev/api/archives/sample-1.0.0.tar.gz',
                'pubspec': {
                  'environment': {'sdk': '>=3.0.0', 'flutter': '>=3.20.0'},
                },
              },
            ],
          }),
          200,
          headers: {'etag': '"v1"'},
        );
      });
      var now = DateTime.utc(2026, 11, 29);
      final api = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: temp.path,
        client: client,
        now: () => now,
        delay: (duration) async => delays.add(duration),
      );
      final first = await api.versions('sample');
      expect(first?.versions.single.flutterConstraint, '>=3.20.0');
      expect(requests, 1);
      now = now.add(const Duration(hours: 25));
      final second = await api.versions('sample');
      expect(second?.versions.length, 1);
      expect(second?.archiveUrls, first?.archiveUrls);
      expect(requests, 2);
      expect(sawEtag, isTrue);
      await api.versions('sample');
      expect(requests, 2);
      now = now.add(const Duration(hours: 25));
      expect(api.cachedVersions('sample')?.stale, isTrue);
      expect(requests, 2);
      serviceDown = true;
      final stale = await api.versions('sample');
      expect(stale?.stale, isTrue);
      expect(stale?.archiveUrls, first?.archiveUrls);
      expect(delays.map((delay) => delay.inMilliseconds), [
        200,
        400,
        800,
        1600,
        3200,
      ]);
    },
  );

  test('AC-052-7 limits simultaneous package requests to four', () async {
    final release = Completer<void>();
    var active = 0;
    var peak = 0;
    final api = PubDevClient(
      fileSystem: fs,
      paths: paths,
      cacheRoot: temp.path,
      client: MockClient((_) async {
        active++;
        if (active > peak) peak = active;
        await release.future;
        active--;
        return http.Response('{"versions":[]}', 200);
      }),
    );
    final pending = [for (var i = 0; i < 8; i++) api.versions('package_$i')];
    await Future<void>.delayed(Duration.zero);
    expect(active, 4);
    release.complete();
    await Future.wait(pending);
    expect(peak, 4);
  });

  test(
    'AC-052-7 archive verdict matches plugin manifest and podspec paths',
    () async {
      final manifest = utf8.encode(
        'platforms: [.iOS(.v16)]\n.product(name: "FlutterFramework")',
      );
      final pubspec = utf8.encode('''
name: sample
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: Sample
''');
      final archive = Archive()
        ..addFile(ArchiveFile('pubspec.yaml', pubspec.length, pubspec))
        ..addFile(
          ArchiveFile('ios/sample/Package.swift', manifest.length, manifest),
        )
        ..addFile(ArchiveFile('ios/sample.podspec', 1, [0]));
      final tar = TarEncoder().encode(archive);
      final gzip = const GZipEncoder().encode(tar);
      final api = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: temp.path,
        client: MockClient((request) async => http.Response.bytes(gzip, 200)),
      );
      final result = await api.judgeArchive(
        name: 'sample',
        version: '2.0.0',
        archiveUrl: 'https://pub.dev/api/archives/sample-2.0.0.tar.gz',
      );
      expect(result?.spm, isTrue);
      expect(result?.hasPodspec, isTrue);
      expect(result?.frameworkDependency, isTrue);
      expect(result?.iosMinimum, 16);
    },
  );

  test(
    'AC-052-7 judges a published plugin archive and removes its scratch files',
    () async {
      final fixture = File(
        paths.join(
          'test',
          'fixtures',
          'readiness',
          'url_launcher_ios-6.3.0.tar.gz',
        ),
      );
      final api = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: temp.path,
        client: MockClient(
          (_) async => http.Response.bytes(fixture.readAsBytesSync(), 200),
        ),
        delay: (_) async {},
      );
      final verdict = await api.judgeArchive(
        name: 'url_launcher_ios',
        version: '6.3.0',
        archiveUrl:
            'https://pub.dev/api/archives/url_launcher_ios-6.3.0.tar.gz',
      );
      expect(verdict?.spm, isTrue);
      expect(verdict?.hasPodspec, isTrue);
      expect(verdict?.iosMinimum, 12);
      expect(
        Directory(paths.join(temp.path, 'xcross', 'pub')).listSync(),
        isEmpty,
      );
    },
  );

  test(
    'AC-052-6 advisor filters constraints and reports alternatives',
    () async {
      final docs = PubPackageVersions(
        name: 'sample',
        fetchedAt: DateTime.utc(2026),
        versions: [
          const PubPackageVersion(
            version: '1.0.0',
            dartConstraint: '>=3.0.0',
            flutterConstraint: '>=3.20.0',
            retracted: false,
          ),
          const PubPackageVersion(
            version: '2.0.0',
            dartConstraint: '>=4.0.0',
            flutterConstraint: '>=3.20.0',
            retracted: false,
          ),
        ],
      );
      const advisor = UpgradeAdvisor();
      final advice = await advisor.advise(
        package: 'sample',
        implementationPackage: 'sample',
        currentConstraint: '^1.0.0',
        appFacingConstraint: '^1.0.0',
        versions: docs,
        verdicts: {
          'sample@1.0.0': const PluginVerdict(spm: 'yes', reason: 'yes'),
        },
        judgeVersion: null,
        dartVersion: '3.11.0',
        flutterVersion: '3.44.0',
      );
      expect(advice['to'], '1.0.0');
      expect(advice['constraintChange'], isFalse);
      expect(alternativeFor('flutter_braintree')?.to, 'braintree_flutter_plus');
      expect(
        spmAlternatives.every(
          (item) =>
              DateTime.now().toUtc().difference(item.checked).inDays < 180,
        ),
        isTrue,
      );
    },
  );

  test(
    'AC-052-6 recommends the compatible app-facing federated release',
    () async {
      final fixture = File(
        paths.join('test', 'fixtures', 'readiness', 'federated-versions.json'),
      );
      final responses =
          jsonDecode(fixture.readAsStringSync()) as Map<String, Object?>;
      final client = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: temp.path,
        client: MockClient(
          (request) async => http.Response(
            jsonEncode(responses[request.url.pathSegments.last]),
            200,
          ),
        ),
      );
      final advice = await const UpgradeAdvisor().advise(
        package: 'maps',
        implementationPackage: 'maps_ios',
        currentConstraint: '^1.0.0',
        appFacingConstraint: '^1.0.0',
        lockedVersion: '1.0.0',
        lockedImplementationVersion: '3.0.0',
        versions: (await client.versions('maps_ios'))!,
        appFacingVersions: (await client.versions('maps'))!,
        verdicts: const {
          'maps_ios@4.0.0': PluginVerdict(spm: 'yes', reason: 'manifest'),
        },
        judgeVersion: null,
        dartVersion: '3.12.0',
        flutterVersion: '3.44.0',
      );
      expect(advice['kind'], 'upgrade');
      expect(advice['to'], '2.0.0');
      expect(advice['implementationTo'], '4.0.0');
      expect(advice['constraintChange'], isTrue);
    },
  );

  test(
    'AC-052-6 finds an SDK requirement and excludes unsupported betas',
    () async {
      final versions = PubPackageVersions(
        name: 'sample',
        fetchedAt: DateTime.utc(2026),
        versions: const [
          PubPackageVersion(
            version: '2.0.0',
            dartConstraint: null,
            flutterConstraint: '>=3.50.0',
            retracted: false,
          ),
          PubPackageVersion(
            version: '3.0.0-beta.1',
            dartConstraint: null,
            flutterConstraint: null,
            retracted: false,
          ),
        ],
      );
      Future<Map<String, Object?>> advise(bool supports) =>
          const UpgradeAdvisor().advise(
            package: 'sample',
            implementationPackage: 'sample',
            currentConstraint: '^1.0.0',
            appFacingConstraint: '^1.0.0',
            versions: versions,
            verdicts: const {},
            judgeVersion: (item) async => PluginVerdict(
              spm: supports && item.version == '2.0.0' ? 'yes' : 'no',
              reason: 'archive',
            ),
            dartVersion: '3.12.0',
            flutterVersion: '3.44.0',
          );
      final upgradeFlutter = await advise(true);
      expect(upgradeFlutter['kind'], 'upgrade_flutter');
      expect(upgradeFlutter['firstSpm'], '2.0.0');
      expect(upgradeFlutter['needsFlutter'], '>=3.50.0');
      final none = await advise(false);
      expect(none['kind'], 'none');
      expect(none.containsKey('beta'), isFalse);
    },
  );
}
