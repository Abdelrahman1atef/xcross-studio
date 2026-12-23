import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late PodsCdn cdn;
  late List<String> calls;
  late Map<String, Map<String, String>> dependenciesOf;

  /// Index requests answer with an empty shard (the pod is not on the CDN);
  /// any other request means the coordinator went to the network.
  PodsCdn cdnWith(http.Client client) => PodsCdn(
    cacheRoot: Directory(p.join(root.path, 'cache')),
    client: client,
    environment: const {},
    fileFactory: File.new,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pod-conversion-test-');
    cdn = cdnWith(
      MockClient((_) async => throw StateError('network disabled')),
    );
    calls = [];
    dependenciesOf = {};
    Directory(
      p.join(root.path, '.dart_tool', 'flutter_build'),
    ).createSync(recursive: true);
  });

  tearDown(() => root.delete(recursive: true));

  String podspec(String plugin) =>
      p.join(root.path, '.dart_tool', 'flutter_build', '$plugin.podspec');

  void plugin(String name, List<String> dependencies) {
    File(podspec(name)).writeAsStringSync(
      [
        'Pod::Spec.new do |s|',
        "  s.name = '$name'",
        ...dependencies.map((dependency) => '  s.dependency $dependency'),
        'end',
      ].join('\n'),
    );
  }

  void seed(String pod, Map<String, Map<String, Object?>> versions) {
    File(p.join(root.path, 'cache', 'index', '${cdn.shard(pod)}.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '$pod/${versions.keys.join('/')}\n',
        mode: FileMode.append,
      );
    for (final MapEntry(key: version, value: spec) in versions.entries) {
      File(p.join(root.path, 'cache', 'specs', pod, '$version.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'name': pod,
            'version': version,
            'platforms': {'ios': '12.0'},
            'source_files': 'Sources/*.m',
            ...spec,
          }),
        );
    }
  }

  Future<({String path, String module})> fake({
    required String pod,
    required String version,
    required String kind,
    required Map<String, Object?> spec,
    required Set<String> subspecs,
    required bool distribution,
    required String iosDeploymentTarget,
    required Map<String, String> dependencies,
    required bool offline,
  }) async {
    calls.add(pod);
    dependenciesOf[pod] = dependencies;
    if (pod.startsWith('Broken')) {
      throw StateError('fixture conversion failure');
    }
    return (path: '/cache/pod-$pod', module: '${pod}Module');
  }

  PodConversionCoordinator coordinator({
    Set<String> kinds = const {'binary', 'objc', 'swift', 'mixed'},
    Set<String> skipped = const {},
    PodsCdn? using,
  }) => PodConversionCoordinator(
    cdn: using ?? cdn,
    config: PodConverterConfig(enabled: true, kinds: kinds, skipped: skipped),
    fileFactory: File.new,
    materialize: fake,
  );

  Future<PodConversionPlan> prepare(
    PodConversionCoordinator coordinator,
    List<String> plugins, {
    bool offline = true,
    String ios = '13.0',
  }) => coordinator.prepare(
    projectRoot: root.path,
    iosDeploymentTarget: ios,
    pluginPodspecs: {for (final name in plugins) name: podspec(name)},
    offline: offline,
  );

  test(
    'AC-046-520 unions plugin subspecs and applies Podfile.lock pin',
    () async {
      plugin('alpha', ["'SharedKit/Core', '~> 1.0'"]);
      plugin('beta', ["'SharedKit/UI', '~> 1.0'"]);
      seed('SharedKit', {
        '1.0.0': {
          'subspecs': [
            {'name': 'Core', 'source_files': 'Core/**/*.m'},
            {'name': 'UI', 'source_files': 'UI/**/*.m'},
          ],
        },
        '1.1.0': {},
      });
      // The lock also lists Flutter and the plugins: they are never looked up.
      File(p.join(root.path, 'Podfile.lock')).writeAsStringSync('''
PODS:
  - alpha (0.0.1)
  - beta (0.0.1)
  - Flutter (1.0.0)
  - SharedKit (1.0.0)
''');
      Set<String>? selected;
      final plan =
          await PodConversionCoordinator(
            cdn: cdn,
            config: const PodConverterConfig(
              enabled: true,
              kinds: {'objc'},
              skipped: {},
            ),
            fileFactory: File.new,
            materialize:
                ({
                  required pod,
                  required version,
                  required kind,
                  required spec,
                  required subspecs,
                  required distribution,
                  required iosDeploymentTarget,
                  required dependencies,
                  required offline,
                }) async {
                  selected = subspecs;
                  expect(distribution, isTrue);
                  return (path: '/cache/pod-$pod', module: pod);
                },
          ).prepare(
            projectRoot: root.path,
            iosDeploymentTarget: '13.0',
            distribution: true,
            pluginPodspecs: {
              'alpha': podspec('alpha'),
              'beta': podspec('beta'),
            },
          );

      expect(selected, {'Core', 'UI'});
      final pod = plan.pods['SharedKit']!;
      expect(pod.version, '1.0.0');
      expect(pod.source, 'lock');
      expect(pod.requiredBy, {'alpha', 'beta'});
      expect(pod.classification, 'converted');
      expect(plan.pods.keys, ['SharedKit']);

      final changed = await prepare(coordinator(), [
        'alpha',
        'beta',
      ], ios: '14.0');
      expect(changed.fingerprint, isNot(plan.fingerprint));
    },
  );

  test(
    'AC-046-520 leaves Flutter, own subspecs, sibling plugins and known Swift '
    'packages to the existing plugin paths',
    () async {
      plugin('alpha', [
        "'Flutter'",
        "'alpha/Core'",
        "'beta'",
        "'CryptoSwift'",
        "'RealPod', '~> 1.0'",
      ]);
      plugin('beta', []);
      seed('RealPod', {'1.0.0': {}});

      // Online: the only pod looked up has a fresh cached index.
      final plan = await prepare(coordinator(), [
        'alpha',
        'beta',
      ], offline: false);

      expect(plan.pods.keys, ['RealPod']);
      expect(calls, ['RealPod']);
    },
  );

  test(
    'AC-046-520 converts transitive pods first and passes their modules on',
    () async {
      plugin('alpha', ["'RootPod', '~> 2.0'"]);
      seed('RootPod', {
        '2.0.0': {
          'dependencies': {
            'TransitPod': ['~> 3.0'],
          },
        },
      });
      seed('TransitPod', {'3.1.0': {}});

      final plan = await prepare(coordinator(), ['alpha']);

      expect(calls, ['TransitPod', 'RootPod']);
      expect(dependenciesOf['RootPod'], {'TransitPod': 'TransitPodModule'});
      expect(plan.pods['TransitPod']?.requiredBy, {'RootPod'});
      expect(plan.pods['RootPod']?.requiredBy, {'alpha'});
      expect(plan.pods['RootPod']?.module, 'RootPodModule');
    },
  );

  test(
    'AC-046-520 a conversion failure carries its reason and path to dependents',
    () async {
      plugin('alpha', ["'RootPod', '~> 2.0'"]);
      seed('RootPod', {
        '2.0.0': {
          'dependencies': {'BrokenPod': <String>[]},
        },
      });
      seed('BrokenPod', {'1.0.0': {}});

      final plan = await prepare(coordinator(), ['alpha']);

      expect(plan.pods['BrokenPod']?.reason, 'conversion_failed');
      expect(plan.pods['BrokenPod']?.detail, contains('fixture'));
      expect(plan.pods['RootPod']?.classification, 'unsupported');
      expect(plan.pods['RootPod']?.reason, 'conversion_failed');
      expect(plan.pods['RootPod']?.detail, startsWith('needs pod BrokenPod'));
      expect(calls, ['BrokenPod']);
    },
  );

  test(
    'AC-046-2 a Flutter project pins from ios/Podfile.lock, not the newest',
    () async {
      plugin('alpha', ["'Pinned'"]);
      seed('Pinned', {'2.1.0': {}, '2.1.1': {}});
      File(p.join(root.path, 'ios', 'Podfile.lock'))
        ..createSync(recursive: true)
        ..writeAsStringSync('PODS:\n  - Pinned (2.1.0)\n');

      final plan = await prepare(coordinator(), ['alpha']);

      expect(plan.pods['Pinned']?.version, '2.1.0');
      expect(plan.pods['Pinned']?.source, 'lock');
    },
  );

  test('AC-046-3 without a Podfile.lock the chosen versions are kept in '
      'ios/xcross-pods.lock and used by the next build', () async {
    plugin('alpha', ["'Pinned'"]);
    seed('Pinned', {'2.1.0': {}});
    Directory(p.join(root.path, 'ios')).createSync();

    await prepare(coordinator(), ['alpha']);
    final lock = File(p.join(root.path, 'ios', 'xcross-pods.lock'));
    expect(lock.readAsStringSync(), contains('Pinned (2.1.0)'));
    final written = lock.lastModifiedSync();

    // A newer version appears; the lock keeps the earlier choice.
    seed('Pinned', {'2.2.0': {}});
    final again = await prepare(coordinator(), ['alpha']);
    expect(again.pods['Pinned']?.version, '2.1.0');
    expect(again.pods['Pinned']?.source, 'lock');
    expect(lock.lastModifiedSync(), written);
  });

  test(
    'AC-046-520 subspecs follow CocoaPods: the bare pod adds its defaults and '
    'a subspec brings the subspecs it needs',
    () async {
      plugin('alpha', ["'Lite'", "'Lite/Metal'"]);
      seed('Lite', {
        '2.0.0': {
          'default_subspecs': 'Core',
          'source_files': null,
          'subspecs': [
            {'name': 'Core', 'vendored_frameworks': 'Core.xcframework'},
            {
              'name': 'Metal',
              'vendored_frameworks': 'Metal.xcframework',
              'dependencies': {'Lite/Core': <String>[]},
            },
            {'name': 'CoreML', 'vendored_frameworks': 'CoreML.xcframework'},
          ],
        },
      });
      Set<String>? chosen;
      await PodConversionCoordinator(
        cdn: cdn,
        config: const PodConverterConfig(
          enabled: true,
          kinds: {'binary'},
          skipped: {},
        ),
        fileFactory: File.new,
        materialize:
            ({
              required pod,
              required version,
              required kind,
              required spec,
              required subspecs,
              required distribution,
              required iosDeploymentTarget,
              required dependencies,
              required offline,
            }) async {
              chosen = subspecs;
              return (path: '/cache/pod-$pod', module: pod);
            },
      ).prepare(
        projectRoot: root.path,
        iosDeploymentTarget: '13.0',
        pluginPodspecs: {'alpha': podspec('alpha')},
        offline: true,
      );
      expect(chosen, {'Core', 'Metal'});
    },
  );
  test('AC-046-520 a resolution failure excludes only its root pod', () async {
    plugin('alpha', ["'MissingRoot', '= 9.9.9'", "'WorkingRoot', '= 1.0.0'"]);
    seed('MissingRoot', {'1.0.0': {}});
    seed('WorkingRoot', {'1.0.0': {}});

    final plan = await prepare(coordinator(), ['alpha']);

    expect(plan.pods['MissingRoot']?.reason, 'resolve_conflict');
    expect(plan.pods['MissingRoot']?.requiredBy, {'alpha'});
    expect(plan.pods['WorkingRoot']?.classification, 'converted');
  });

  test('AC-046-520 AC-046-31 offline, a pod missing from the cache is a '
      'download failure and other pods still convert', () async {
    plugin('alpha', ["'UncachedPod'", "'CachedPod'"]);
    seed('CachedPod', {'1.0.0': {}});

    final plan = await prepare(coordinator(), ['alpha']);

    expect(plan.pods['UncachedPod']?.reason, 'download_failed');
    expect(plan.pods['UncachedPod']?.detail, contains('offline'));
    expect(plan.pods['CachedPod']?.classification, 'converted');
  });

  test('AC-046-520 a transitive pod that is not on the CDN fails its root with '
      'the dependency path', () async {
    final online = cdnWith(
      MockClient((request) async {
        if (request.url.path.contains('all_pods_versions')) {
          return http.Response('', 200);
        }
        throw StateError('unexpected request ${request.url}');
      }),
    );
    plugin('alpha', ["'RootPod'"]);
    seed('RootPod', {
      '1.0.0': {
        'dependencies': {'GhostPod': <String>[]},
      },
    });

    final plan = await prepare(coordinator(using: online), [
      'alpha',
    ], offline: false);

    expect(plan.pods['GhostPod']?.reason, 'not_on_cdn');
    expect(plan.pods['GhostPod']?.requiredBy, {'RootPod'});
    expect(plan.pods['RootPod']?.reason, 'not_on_cdn');
    expect(plan.pods['RootPod']?.detail, startsWith('needs pod GhostPod'));
    expect(calls, isEmpty);
  });

  test('AC-046-520 kinds that are switched off, prepare_command and '
      'script_phases are reported, not converted', () async {
    plugin('alpha', ["'SwiftOnly'", "'PrepPod'", "'PhasePod'", "'GoodPod'"]);
    seed('SwiftOnly', {
      '1.0.0': {'source_files': 'Sources/**/*.{swift}'},
    });
    seed('PrepPod', {
      '1.0.0': {'prepare_command': 'make'},
    });
    seed('PhasePod', {
      '1.0.0': {
        'script_phases': {'name': 'Gen', 'script': 'echo'},
      },
    });
    seed('GoodPod', {'1.0.0': {}});

    final plan = await prepare(coordinator(kinds: {'objc'}), ['alpha']);

    expect(plan.pods['SwiftOnly']?.reason, 'not_yet_supported');
    expect(plan.pods['SwiftOnly']?.kind, 'swift');
    expect(plan.pods['PrepPod']?.reason, 'prepare_command');
    expect(plan.pods['PhasePod']?.reason, 'script_phases');
    expect(calls, ['GoodPod']);
  });

  test('AC-046-520 iOS minimum, missing iOS support and skipped pods exclude '
      'only themselves', () async {
    plugin('alpha', ["'HighPod'", "'MacPod'", "'SkipPod'", "'GoodPod'"]);
    seed('HighPod', {
      '1.0.0': {
        'platforms': {'ios': '15.0'},
      },
    });
    seed('MacPod', {
      '1.0.0': {
        'platforms': {'osx': '10.13'},
      },
    });
    seed('GoodPod', {'1.0.0': {}});

    final plan = await prepare(coordinator(skipped: {'SkipPod'}), ['alpha']);

    expect(plan.pods['HighPod']?.reason, 'ios_minimum');
    expect(plan.pods['MacPod']?.reason, 'no_ios');
    expect(plan.pods['SkipPod']?.reason, 'skipped_by_user');
    expect(plan.pods['GoodPod']?.classification, 'converted');
    expect(calls, ['GoodPod']);
  });
}
