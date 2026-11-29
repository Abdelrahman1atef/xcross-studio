// studio: 052 — offline readiness command output.
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/plugin_command.dart';
import 'package:studio_ext/shared/plugins/readiness/pub_dev_client.dart';
import 'package:studio_ext/shared/pods/pod_graph_planner.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

@internal
final class CountingFileSystem implements HostFileSystemInterface {
  final _delegate = const IoFileSystem();
  int manifestReads = 0;

  @override
  File file(String path) {
    final file = _delegate.file(path);
    return p.basename(path) == 'Package.swift'
        ? ManifestFile(file, () => manifestReads++)
        : file;
  }

  @override
  Directory directory(String path) => _delegate.directory(path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

@internal
final class ManifestFile implements File {
  ManifestFile(this.delegate, this.onRead);

  final File delegate;
  final void Function() onRead;

  @override
  bool existsSync() => delegate.existsSync();

  @override
  String readAsStringSync({Encoding encoding = utf8}) {
    onRead();
    return delegate.readAsStringSync(encoding: encoding);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> _map(Object? value) => value! as Map<String, Object?>;

Map<String, Object?> _plugin(Map<String, Object?> report) =>
    _map((report['plugins']! as List<Object?>).single);

void main() {
  late Directory temp;
  late String project;
  late String cache;
  late List<String> output;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spm_command_');
    project = paths.join(temp.path, 'app');
    cache = paths.join(temp.path, 'cache');
    output = [];
    File(paths.join(project, 'pubspec.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        'name: sample\ndependencies:\n  sample_plugin: ^1.0.0\n',
      );
    File(paths.join(project, 'pubspec.lock'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''packages:
  sample_plugin:
    dependency: "direct main"
    description:
      name: sample_plugin
      url: https://pub.dev
    source: hosted
    version: "1.2.3"
''');
    final package = paths.join(
      cache,
      'hosted',
      'pub.dev',
      'sample_plugin-1.2.3',
    );
    File(paths.join(package, 'pubspec.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''name: sample_plugin
version: 1.2.3
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: SamplePlugin
''');
    File(paths.join(package, 'ios', 'sample_plugin', 'Package.swift'))
      ..createSync(recursive: true)
      ..writeAsStringSync('// SwiftPM');
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Future<void> run(
    List<String> args, {
    PubDevClient? pubDevClient,
    PodGraphPlanner? podPlanner,
    String? installedFlutter,
    HostFileSystemInterface fileSystem = fs,
  }) async {
    final runner = CommandRunner<void>('xcross', 'test')
      ..addCommand(
        PluginCommand(
          fileSystem: fileSystem,
          paths: paths,
          write: output.add,
          environment: {'PUB_CACHE': cache},
          cacheRoot: paths.dirname(cache),
          // The normal command builder supplies this client; tests may make
          // it throw to prove --offline never sends a request.
          pubDevClient: pubDevClient,
          podPlanner: podPlanner,
          installedFlutterVersion: (_) async => installedFlutter,
        ),
      );
    await runner.run(['plugin', 'readiness', '--project', project, ...args]);
  }

  test(
    'AC-052-1 offline JSON emits one report and does not access network',
    () async {
      var requests = 0;
      File(
        paths.join(
          cache,
          'hosted',
          'pub.dev',
          'sample_plugin-1.2.3',
          'ios',
          'sample_plugin',
          'Package.swift',
        ),
      ).deleteSync();
      final network = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: paths.dirname(cache),
        client: MockClient((_) async {
          requests++;
          throw StateError('unexpected network request');
        }),
      );
      await run(['--json', '--offline'], pubDevClient: network);
      expect(output, hasLength(1));
      final event = jsonDecode(output.single) as Map<String, Object?>;
      expect(event['type'], 'plugin_readiness');
      expect(_plugin(event)['spm'], 'no');
      expect(requests, 0);
    },
  );

  test('AC-052-1 text output matches the basic output contract', () async {
    await run(['--offline']);
    expect(
      output.single,
      'Swift Package Manager readiness: 1 of 1 iOS plugins ready\n'
      '✓ sample_plugin 1.2.3  has ios/sample_plugin/Package.swift\n',
    );
  });

  test(
    'AC-052-6 online advice uses the declared Flutter release and warm cache',
    () async {
      File(
        paths.join(project, '.fvmrc'),
      ).writeAsStringSync('{"flutter":"3.44.0"}');
      File(
        paths.join(
          cache,
          'hosted',
          'pub.dev',
          'sample_plugin-1.2.3',
          'ios',
          'sample_plugin',
          'Package.swift',
        ),
      ).deleteSync();
      final requested = <String>[];
      var now = DateTime.utc(2026, 11, 29);
      final api = PubDevClient(
        fileSystem: fs,
        paths: paths,
        cacheRoot: paths.dirname(cache),
        now: () => now,
        client: MockClient((request) async {
          requested.add(request.url.path);
          if (request.url.host == 'storage.googleapis.com') {
            return http.Response(
              '{"releases":[{"version":"3.44.0","dart_sdk_version":"3.12.0"}]}',
              200,
            );
          }
          if (request.url.path.endsWith('/score')) {
            return http.Response('{"tags":["is:swiftpm-plugin"]}', 200);
          }
          return http.Response('''
{"latest":{"version":"2.0.0"},"versions":[{"version":"2.0.0","pubspec":{"environment":{"sdk":">=3.12.0","flutter":">=3.44.0"}}}]}
''', 200);
        }),
      );
      await run(['--json', '--refresh'], pubDevClient: api);
      final report = _map(jsonDecode(output.single));
      expect(_map(report['flutter'])['dart'], '3.12.0');
      expect(_map(_plugin(report)['advice'])['to'], '2.0.0');
      expect(_map(_plugin(report)['advice'])['command'], [
        'plugin',
        'upgrade',
        'sample_plugin',
        '--to',
        '2.0.0',
      ]);
      expect(requested, hasLength(3));
      output.clear();
      await run([], pubDevClient: api);
      expect(output.single, contains('Fix: upgrade to 2.0.0'));
      expect(requested, hasLength(3));
      output.clear();
      await run(['--refresh'], pubDevClient: api);
      expect(requested, hasLength(3));
      now = now.add(const Duration(days: 8));
      output.clear();
      await run(['--json', '--offline'], pubDevClient: api);
      final stale = _map(jsonDecode(output.single));
      expect(stale['stale'], isTrue);
      expect(_map(_plugin(stale)['advice'])['to'], '2.0.0');
      expect(requested, hasLength(3));
    },
  );

  test(
    'AC-052-7 known first SwiftPM releases need no archive request',
    () async {
      for (final (name, target) in [
        ('url_launcher_ios', '6.3.0'),
        ('flutter_local_notifications', '19.0.0'),
        ('image_picker_ios', '0.8.12'),
      ]) {
        File(
          paths.join(project, 'pubspec.yaml'),
        ).writeAsStringSync('name: sample\ndependencies:\n  $name: any\n');
        File(paths.join(project, 'pubspec.lock')).writeAsStringSync('''
packages:
  $name:
    source: hosted
    description:
      name: $name
      url: https://pub.dev
    version: "0.1.0"
''');
        File(
            paths.join(
              cache,
              'hosted',
              'pub.dev',
              '$name-0.1.0',
              'pubspec.yaml',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync('''
name: $name
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: SamplePlugin
''');
        final requested = <String>[];
        final api = PubDevClient(
          fileSystem: fs,
          paths: paths,
          cacheRoot: paths.dirname(cache),
          client: MockClient((request) async {
            requested.add(request.url.path);
            return http.Response(
              jsonEncode({
                'latest': {'version': target},
                'versions': [
                  {
                    'version': target,
                    'archive_url':
                        'https://pub.dev/api/archives/$name-$target.tar.gz',
                  },
                ],
              }),
              200,
            );
          }),
        );
        output.clear();
        await run(['--json'], pubDevClient: api);
        final report = _map(jsonDecode(output.single));
        expect(_map(_plugin(report)['advice'])['to'], target);
        expect(requested, ['/api/packages/$name']);
      }
    },
  );

  test(
    'AC-052-5 reports installed and declared SDK versions independently',
    () async {
      Future<Map<String, Object?>> flutter(String? installed) async {
        output.clear();
        await run(['--json', '--offline'], installedFlutter: installed);
        return _map(_map(jsonDecode(output.single))['flutter']);
      }

      final installedOnly = await flutter('3.47.0');
      expect(installedOnly, containsPair('installed', '3.47.0'));
      expect(installedOnly, containsPair('declared', null));

      final legacy = File(paths.join(project, '.fvm', 'fvm_config.json'));
      legacy.parent.createSync(recursive: true);
      legacy.writeAsStringSync('{"flutterSdkVersion":"3.27.0"}');
      final declaredOnly = await flutter(null);
      expect(declaredOnly, containsPair('installed', null));
      expect(declaredOnly, containsPair('declared', '3.27.0'));
      expect(declaredOnly, containsPair('declaredIn', '.fvm/fvm_config.json'));

      File(
        paths.join(project, '.fvmrc'),
      ).writeAsStringSync('{"flutter":"3.44.0"}');
      final differing = await flutter('3.35.0');
      expect(differing, containsPair('installed', '3.35.0'));
      expect(differing, containsPair('declared', '3.44.0'));
      expect(differing, containsPair('declaredIn', '.fvmrc'));
      expect(differing, containsPair('spm', 'opt_in'));
    },
  );

  test('AC-052-1 resolves pod build states without Flutter metadata', () async {
    final ios = paths.join(
      cache,
      'hosted',
      'pub.dev',
      'sample_plugin-1.2.3',
      'ios',
    );
    File(paths.join(ios, 'sample_plugin', 'Package.swift')).deleteSync();
    final podspec = File(paths.join(ios, 'sample_plugin.podspec'));
    final cdn = PodsCdn(
      cacheRoot: Directory(paths.join(temp.path, 'pods')),
      client: MockClient((_) => throw StateError('unexpected network request')),
      environment: const {},
      fileFactory: File.new,
    );
    addTearDown(cdn.close);
    final index = File(
      paths.join(
        cdn.cacheRoot.path,
        'index',
        '${cdn.shard('VendorFixture')}.txt',
      ),
    );
    index.parent.createSync(recursive: true);
    index.writeAsStringSync('VendorFixture/1.0.0\n');
    final spec = File(
      paths.join(cdn.cacheRoot.path, 'specs', 'VendorFixture', '1.0.0.json'),
    );
    spec.parent.createSync(recursive: true);
    spec.writeAsStringSync(
      '{"name":"VendorFixture","vendored_frameworks":"SDK.xcframework"}',
    );

    for (final (pod, convert, state) in [
      ('VendorFixture', false, 'left_out'),
      ('Alamofire', false, 'drafted'),
      ('VendorFixture', true, 'converted'),
    ]) {
      podspec.writeAsStringSync(
        "Pod::Spec.new do |s|\n  s.dependency '$pod'\nend\n",
      );
      output.clear();
      await run(
        ['--json', '--offline'],
        podPlanner: PodGraphPlanner(
          plugins: ProjectPlugins(fs, paths),
          cdn: cdn,
          converterEnabled: convert,
          enabledKinds: const {'binary'},
        ),
      );
      final report = jsonDecode(output.single) as Map<String, Object?>;
      final row = _plugin(report);
      expect(row['studioBuild'], state);
      expect(row['level'], state == 'left_out' ? 'error' : 'warning');
    }
  });

  test('AC-052-4 verdict cache avoids a second Package.swift read', () async {
    final counted = CountingFileSystem();
    final cdn = PodsCdn(
      cacheRoot: Directory(paths.join(temp.path, 'pods')),
      client: MockClient((_) => throw StateError('unexpected network request')),
      environment: const {},
      fileFactory: File.new,
    );
    addTearDown(cdn.close);
    final planner = PodGraphPlanner(
      plugins: ProjectPlugins(counted, paths),
      cdn: cdn,
      converterEnabled: true,
    );
    await run(
      ['--json', '--offline'],
      fileSystem: counted,
      podPlanner: planner,
    );
    expect(counted.manifestReads, 1);
    output.clear();
    await run(
      ['--json', '--offline'],
      fileSystem: counted,
      podPlanner: planner,
    );
    expect(counted.manifestReads, 1);
    final report = jsonDecode(output.single) as Map<String, Object?>;
    expect(_plugin(report)['spm'], 'yes');
    expect(_plugin(report)['studioBuild'], 'swiftpm');
  });
}
