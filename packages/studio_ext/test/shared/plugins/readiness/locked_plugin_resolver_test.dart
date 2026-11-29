// studio: 052 — offline package resolution and Flutter's SwiftPM verdict.
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/locked_plugin_resolver.dart';
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

void main() {
  late Directory temp;
  late String project;
  late String cache;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spm_readiness_');
    project = p.join(temp.path, 'app');
    cache = p.join(temp.path, 'cache');
    Directory(project).createSync(recursive: true);
    Directory(cache).createSync(recursive: true);
  });
  tearDown(() => temp.deleteSync(recursive: true));

  void write(String path, String contents) {
    File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
  }

  test(
    'AC-052-2 generated plugin metadata only wins for the locked version when newer',
    () {
      final package = p.join(cache, 'hosted', 'pub.dev', 'fixture-1.0.0');
      final generated = p.join(temp.path, 'generated');
      write(p.join(project, 'pubspec.yaml'), 'name: app\n');
      final lock = File(p.join(project, 'pubspec.lock'));
      write(
        lock.path,
        'packages:\n  fixture:\n    source: hosted\n    version: "1.0.0"\n',
      );
      write(p.join(package, 'pubspec.yaml'), 'name: fixture\nversion: 1.0.0\n');
      final generatedSpec = p.join(generated, 'pubspec.yaml');
      write(generatedSpec, 'name: fixture\nversion: 2.0.0\n');
      final metadata = File(p.join(project, '.flutter-plugins-dependencies'));
      write(
        metadata.path,
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'fixture', 'path': generated},
            ],
          },
        }),
      );
      lock.setLastModifiedSync(DateTime.utc(2026, 11, 1));
      metadata.setLastModifiedSync(DateTime.utc(2026, 11, 2));
      final resolver = LockedPluginResolver(
        fileSystem: fs,
        paths: paths,
        environment: {'PUB_CACHE': cache},
      );
      expect(resolver.resolve(project).single.root, package);
      write(generatedSpec, 'name: fixture\nversion: 1.0.0\n');
      expect(resolver.resolve(project).single.root, generated);
      metadata.setLastModifiedSync(DateTime.utc(2026, 10, 31));
      expect(resolver.resolve(project).single.root, package);
    },
  );

  test('AC-052-2 loads the checked-in readiness fixture matrix', () {
    final fixture = p.normalize(
      p.join('test', 'fixtures', 'readiness', 'projects', 'matrix'),
    );
    final fixtureCache = p.normalize(
      p.join('test', 'fixtures', 'readiness', 'pub-cache'),
    );
    final packages = LockedPluginResolver(
      fileSystem: fs,
      paths: paths,
      environment: {'PUB_CACHE': fixtureCache},
    ).resolve(fixture);
    final byName = {for (final package in packages) package.name: package};
    expect(
      byName.keys,
      containsAll([
        'both_plugin',
        'pod_only_plugin',
        'manifest_only_plugin',
        'shared_plugin',
        'ffi_plugin',
        'dart_only',
        'federated_app',
        'federated_ios',
        'path_plugin',
        'git_plugin',
      ]),
    );

    PluginVerdict verdict(String name) =>
        inspectPluginPackage(fs, paths, byName[name]!);
    expect(verdict('both_plugin').spm, 'yes');
    expect(verdict('pod_only_plugin').spm, 'no');
    expect(verdict('manifest_only_plugin').spm, 'yes');
    expect(byName['shared_plugin']!.sharedDarwinSource, isTrue);
    expect(verdict('shared_plugin').spm, 'yes');
    expect(verdict('ffi_plugin').spm, 'yes');
    expect(
      verdict('dart_only').reason,
      'package does not declare an iOS plugin',
    );
    expect(byName['path_plugin']!.source, 'path');
    expect(byName['git_plugin']!.source, 'git');

    final workspaceMember = p.normalize(
      p.join(
        'test',
        'fixtures',
        'readiness',
        'projects',
        'workspace',
        'apps',
        'store',
      ),
    );
    final workspacePackages = LockedPluginResolver(
      fileSystem: fs,
      paths: paths,
      environment: {'PUB_CACHE': fixtureCache},
    ).resolve(workspaceMember);
    expect(workspacePackages.single.name, 'both_plugin');
  });

  void addHosted(String name, String pubspec, {String? manifest}) {
    final root = p.join(cache, 'hosted', 'pub.dev', '$name-1.2.3');
    write(p.join(root, 'pubspec.yaml'), pubspec);
    if (manifest != null) {
      write(p.join(root, 'ios', name, 'Package.swift'), manifest);
    }
  }

  test('AC-052-2 resolves locked plugins from cache without generated files', () {
    addHosted(
      'camera_fixture',
      'name: camera_fixture\nversion: 1.2.3\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: CameraFixture\n',
      manifest: '// Package',
    );
    write(
      p.join(project, 'pubspec.yaml'),
      'name: app\ndependencies:\n  camera_fixture: ^1.0.0\n',
    );
    write(
      p.join(project, 'pubspec.lock'),
      'packages:\n  camera_fixture:\n    dependency: "direct main"\n    description:\n      name: camera_fixture\n      url: "https://pub.dev"\n    source: hosted\n    version: "1.2.3"\n',
    );

    final result = LockedPluginResolver(
      fileSystem: fs,
      paths: paths,
      environment: {'PUB_CACHE': cache},
    ).resolve(project);

    expect(result, hasLength(1));
    expect(result.single.name, 'camera_fixture');
    expect(result.single.version, '1.2.3');
    expect(
      result.single.root,
      paths.normalize(
        p.join(cache, 'hosted', 'pub.dev', 'camera_fixture-1.2.3'),
      ),
    );
    expect(result.single.direct, isTrue);
    expect(
      File(p.join(project, '.dart_tool', 'package_config.json')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(project, '.flutter-plugins-dependencies')).existsSync(),
      isFalse,
    );
  });

  test('AC-052-2 walks up from a pub workspace member to the workspace lock', () {
    final workspace = temp.path;
    final member = p.join(workspace, 'apps', 'store');
    write(p.join(workspace, 'pubspec.yaml'), '''name: workspace_root
workspace:
  - apps/store
''');
    write(p.join(member, 'pubspec.yaml'), '''name: store
resolution: workspace
dependencies:
  camera_fixture: ^1.0.0
''');
    addHosted(
      'camera_fixture',
      'name: camera_fixture\nversion: 1.2.3\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: CameraFixture\n',
    );
    write(p.join(workspace, 'pubspec.lock'), '''packages:
  camera_fixture:
    dependency: transitive
    description:
      name: camera_fixture
      url: https://pub.dev
    source: hosted
    version: 1.2.3
''');
    final resolved = LockedPluginResolver(
      fileSystem: fs,
      paths: paths,
      environment: {'PUB_CACHE': cache},
    ).resolve(member);
    expect(resolved.single.name, 'camera_fixture');
    expect(
      resolved.single.root,
      p.join(cache, 'hosted', 'pub.dev', 'camera_fixture-1.2.3'),
    );
  });

  test('AC-052-3 keeps federated app and implementation packages locked', () {
    addHosted('maps_app', 'name: maps_app\n');
    addHosted('maps_ios', 'name: maps_ios\n');
    write(
      p.join(project, 'pubspec.yaml'),
      'name: app\ndependencies:\n  maps_app: ^1.0.0\n',
    );
    write(p.join(project, 'pubspec.lock'), '''packages:
  maps_app:
    dependency: "direct main"
    description:
      name: maps_app
      url: "https://pub.dev"
    source: hosted
    version: "1.2.3"
  maps_ios:
    dependency: transitive
    description:
      name: maps_ios
      url: "https://pub.dev"
    source: hosted
    version: "1.2.3"
''');

    final packages = LockedPluginResolver(
      fileSystem: fs,
      paths: paths,
      environment: {'PUB_CACHE': cache},
    ).resolve(project);
    expect(packages.map((package) => package.name), ['maps_app', 'maps_ios']);
  });

  test('AC-052-4 matches Flutter Package.swift rule and reports metadata', () {
    final root = p.join(temp.path, 'fixture');
    write(p.join(root, 'pubspec.yaml'), '''name: fixture
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: FixturePlugin
''');
    write(p.join(root, 'ios', 'fixture', 'Package.swift'), '''
dependencies: [.package(url: "x", from: "1")]
platforms: [.iOS(.v15)]
products: [.product(name: "FlutterFramework", package: "Flutter")]
''');
    final verdict = inspectPluginPackage(
      fs,
      paths,
      LockedPackage(
        name: 'fixture',
        version: '1.0.0',
        source: 'hosted',
        root: root,
        direct: true,
      ),
    );
    expect(verdict.spm, 'yes');
    expect(verdict.frameworkDependency, isTrue);
    expect(verdict.iosMinimum, 15);
  });

  test(
    'AC-052-4 podspec-only and Dart-only packages are not SwiftPM plugins',
    () {
      final root = p.join(temp.path, 'plain');
      write(
        p.join(root, 'pubspec.yaml'),
        'name: plain\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: PlainPlugin\n',
      );
      final plugin = LockedPackage(
        name: 'plain',
        version: '1',
        source: 'hosted',
        root: root,
        direct: true,
      );
      expect(inspectPluginPackage(fs, paths, plugin).spm, 'no');
      write(p.join(root, 'pubspec.yaml'), 'name: plain\n');
      expect(inspectPluginPackage(fs, paths, plugin).spm, 'no');
    },
  );

  test('AC-052-2 missing cache root remains unknown', () {
    const package = LockedPackage(
      name: 'missing',
      version: '2.0.0',
      source: 'hosted',
      root: null,
      direct: true,
    );
    expect(inspectPluginPackage(fs, paths, package).spm, 'unknown');
  });

  test(
    'AC-052-2 resolves path dependencies from project and git dependencies by ref',
    () {
      final pathRoot = p.join(temp.path, 'local_plugin');
      write(
        p.join(pathRoot, 'pubspec.yaml'),
        'name: local_plugin\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: LocalPlugin\n',
      );
      final gitRoot = p.join(cache, 'git', 'git_plugin-a1b2c3');
      write(
        p.join(gitRoot, 'pubspec.yaml'),
        'name: git_plugin\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: GitPlugin\n',
      );
      write(
        p.join(project, 'pubspec.yaml'),
        'name: app\ndependencies:\n  local_plugin:\n    path: ../local_plugin\n  git_plugin:\n    git:\n      url: https://example.test/git_plugin.git\n',
      );
      write(p.join(project, 'pubspec.lock'), '''packages:
  local_plugin:
    dependency: "direct main"
    description:
      path: ../local_plugin
      relative: true
    source: path
    version: "1.0.0"
  git_plugin:
    dependency: "direct main"
    description:
      path: git_plugin
      resolved-ref: a1b2c3
      url: https://example.test/git_plugin.git
    source: git
    version: "1.0.0"
''');
      final packages = LockedPluginResolver(
        fileSystem: fs,
        paths: paths,
        environment: {'PUB_CACHE': cache},
      ).resolve(project);
      expect(
        packages.firstWhere((item) => item.name == 'local_plugin').root,
        paths.normalize(pathRoot),
      );
      expect(
        packages.firstWhere((item) => item.name == 'git_plugin').root,
        paths.normalize(gitRoot),
      );
    },
  );

  test('AC-052-4 checks shared Darwin and ffiPlugin manifests', () {
    final darwinRoot = p.join(temp.path, 'darwin_plugin');
    write(
      p.join(darwinRoot, 'pubspec.yaml'),
      'name: darwin_plugin\nflutter:\n  plugin:\n    platforms:\n      ios:\n        pluginClass: DarwinPlugin\n',
    );
    write(
      p.join(darwinRoot, 'darwin', 'darwin_plugin', 'Package.swift'),
      '// package',
    );
    final darwinVerdict = inspectPluginPackage(
      fs,
      paths,
      LockedPackage(
        name: 'darwin_plugin',
        version: '1.0.0',
        source: 'path',
        root: darwinRoot,
        direct: true,
        sharedDarwinSource: true,
      ),
    );
    expect(darwinVerdict.spm, 'yes');

    final ffiRoot = p.join(temp.path, 'ffi_plugin');
    write(
      p.join(ffiRoot, 'pubspec.yaml'),
      'name: ffi_plugin\nflutter:\n  plugin:\n    ffiPlugin: true\n    platforms:\n      ios:\n        ffiPlugin: true\n',
    );
    write(
      p.join(ffiRoot, 'ios', 'ffi_plugin', 'Package.swift'),
      '// ffi package',
    );
    final ffiVerdict = inspectPluginPackage(
      fs,
      paths,
      LockedPackage(
        name: 'ffi_plugin',
        version: '1.0.0',
        source: 'path',
        root: ffiRoot,
        direct: true,
      ),
    );
    expect(ffiVerdict.spm, 'yes');
  });

  test('AC-052-4 verdict table follows Flutter plugin and manifest rules', () {
    final cases =
        <
          ({
            String name,
            String pubspec,
            String? manifest,
            String expected,
            bool? framework,
            int? minimum,
          })
        >[
          (
            name: 'both',
            pubspec: '''name: both
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: Both
''',
            manifest: '.product(name: "FlutterFramework")\n.iOS(.v15)',
            expected: 'yes',
            framework: true,
            minimum: 15,
          ),
          (
            name: 'pod_only',
            pubspec: '''name: pod_only
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: PodOnly
''',
            manifest: null,
            expected: 'no',
            framework: null,
            minimum: null,
          ),
          (
            name: 'manifest_only',
            pubspec: '''name: manifest_only
flutter:
  plugin:
    platforms:
      ios:
        pluginClass: ManifestOnly
''',
            manifest: '.iOS("16.0")',
            expected: 'yes',
            framework: false,
            minimum: 16,
          ),
          (
            name: 'ffi',
            pubspec: '''name: ffi
flutter:
  plugin:
    platforms:
      ios:
        ffiPlugin: true
''',
            manifest: '// Package.swift',
            expected: 'yes',
            framework: false,
            minimum: null,
          ),
          (
            name: 'no_ios',
            pubspec: '''name: no_ios
flutter:
  plugin:
    platforms:
      android:
        package: NoIos
''',
            manifest: '.iOS(.v15)',
            expected: 'no',
            framework: null,
            minimum: null,
          ),
          (
            name: 'no_native_implementation',
            pubspec: '''name: no_native_implementation
flutter:
  plugin:
    platforms:
      ios: {}
''',
            manifest: '.iOS(.v15)',
            expected: 'no',
            framework: null,
            minimum: null,
          ),
        ];

    for (final testCase in cases) {
      final root = p.join(temp.path, testCase.name);
      write(p.join(root, 'pubspec.yaml'), testCase.pubspec);
      if (testCase.manifest != null) {
        write(
          p.join(root, 'ios', testCase.name, 'Package.swift'),
          testCase.manifest!,
        );
      }
      final verdict = inspectPluginPackage(
        fs,
        paths,
        LockedPackage(
          name: testCase.name,
          version: '1.0.0',
          source: 'path',
          root: root,
          direct: true,
        ),
      );
      expect(verdict.spm, testCase.expected, reason: testCase.name);
      expect(
        verdict.frameworkDependency,
        testCase.framework,
        reason: testCase.name,
      );
      expect(verdict.iosMinimum, testCase.minimum, reason: testCase.name);
    }
  });
}
