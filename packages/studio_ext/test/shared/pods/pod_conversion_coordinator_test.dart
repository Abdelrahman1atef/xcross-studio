import 'dart:convert';
import 'dart:io';

import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late PodsCdn cdn;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pod-conversion-test-');
    cdn = PodsCdn(
      cacheRoot: Directory(p.join(root.path, 'cache')),
      client: MockClient((_) async => throw StateError('network disabled')),
      environment: const {},
      fileFactory: File.new,
    );
    final pluginDir = Directory(
      p.join(root.path, '.dart_tool', 'flutter_build'),
    )..createSync(recursive: true);
    File(p.join(pluginDir.path, 'alpha.podspec')).writeAsStringSync('''
Pod::Spec.new do |s|
  s.name = 'alpha'
  s.dependency 'SharedKit/Core', '~> 1.0'
end
''');
    File(p.join(pluginDir.path, 'beta.podspec')).writeAsStringSync('''
Pod::Spec.new do |s|
  s.name = 'beta'
  s.dependency 'SharedKit/UI', '~> 1.0'
end
''');
  });

  tearDown(() => root.delete(recursive: true));

  test(
    'AC-046-520 unions plugin subspecs and applies Podfile.lock pin',
    () async {
      final shard = cdn.shard('SharedKit');
      final index = File(p.join(root.path, 'cache', 'index', '$shard.txt'))
        ..createSync(recursive: true);
      index.writeAsStringSync('SharedKit/1.0.0/1.1.0\n');
      final spec = {
        'name': 'SharedKit',
        'version': '1.0.0',
        'ios': {'deployment_target': '12.0'},
        'source_files': 'Sources/**/*.m',
        'subspecs': [
          {'name': 'Core', 'source_files': 'Core/**/*.m'},
          {'name': 'UI', 'source_files': 'UI/**/*.m'},
        ],
      };
      final cached = File(
        p.join(root.path, 'cache', 'specs', 'SharedKit', '1.0.0.json'),
      )..createSync(recursive: true);
      cached.writeAsStringSync(jsonEncode(spec));
      final lock = File(p.join(root.path, 'Podfile.lock'))
        ..writeAsStringSync('''
PODS:
  - SharedKit (1.0.0)
''');

      Set<String>? selected;
      final coordinator = PodConversionCoordinator(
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
            }) async {
              expect(pod, 'SharedKit');
              expect(version, '1.0.0');
              expect(kind, 'objc');
              expect(distribution, isTrue);
              selected = subspecs;
              return (path: '/cache/pod-SharedKit', module: 'SharedKit');
            },
      );

      final plan = await coordinator.prepare(
        projectRoot: root.path,
        iosDeploymentTarget: '13.0',
        distribution: true,
        pluginPodspecs: {
          'alpha': p.join(
            root.path,
            '.dart_tool',
            'flutter_build',
            'alpha.podspec',
          ),
          'beta': p.join(
            root.path,
            '.dart_tool',
            'flutter_build',
            'beta.podspec',
          ),
        },
        offline: true,
      );
      expect(selected, {'Core', 'UI'});
      expect(plan.pods['SharedKit']?.version, '1.0.0');
      expect(plan.pods['SharedKit']?.requiredBy, {'alpha', 'beta'});
      expect(plan.pods['SharedKit']?.classification, 'converted');
      expect(lock.existsSync(), isTrue);
      final changedInputs = await coordinator.prepare(
        projectRoot: root.path,
        iosDeploymentTarget: '14.0',
        pluginPodspecs: {
          'alpha': p.join(
            root.path,
            '.dart_tool',
            'flutter_build',
            'alpha.podspec',
          ),
          'beta': p.join(
            root.path,
            '.dart_tool',
            'flutter_build',
            'beta.podspec',
          ),
        },
        distribution: true,
        offline: true,
      );
      expect(changedInputs.fingerprint, isNot(plan.fingerprint));
    },
  );

  test(
    'AC-046-520 resolves transitive pods and preserves conversion failures',
    () async {
      File(
        p.join(root.path, '.dart_tool', 'flutter_build', 'alpha.podspec'),
      ).writeAsStringSync('''
Pod::Spec.new do |s|
  s.name = 'alpha'
  s.dependency 'RootPod', '~> 2.0'
end
''');
      final specs = <String, Map<String, Object?>>{
        'RootPod': {
          'name': 'RootPod',
          'ios': {'deployment_target': '12.0'},
          'source_files': 'Sources/*.m',
          'dependencies': {
            'TransitPod': ['~> 3.0'],
          },
        },
        'TransitPod': {
          'name': 'TransitPod',
          'ios': {'deployment_target': '12.0'},
          'source_files': 'Sources/*.m',
        },
      };
      for (final entry in specs.entries) {
        final shard = cdn.shard(entry.key);
        File(p.join(root.path, 'cache', 'index', '$shard.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync(
            '${entry.key}/${entry.key == 'RootPod' ? '2.0.0' : '3.1.0'}\n',
          );
        File(
            p.join(
              root.path,
              'cache',
              'specs',
              entry.key,
              '${entry.key == 'RootPod' ? '2.0.0' : '3.1.0'}.json',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync(jsonEncode(entry.value));
      }
      final coordinator = PodConversionCoordinator(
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
            }) async {
              if (pod == 'RootPod') {
                throw StateError('fixture conversion failure');
              }
              return (path: '/cache/pod-$pod', module: pod);
            },
      );
      final plan = await coordinator.prepare(
        projectRoot: root.path,
        iosDeploymentTarget: '13.0',
        pluginPodspecs: {
          'alpha': p.join(
            root.path,
            '.dart_tool',
            'flutter_build',
            'alpha.podspec',
          ),
        },
        offline: true,
      );
      expect(plan.pods['RootPod']?.reason, contains('conversion_failed'));
      expect(plan.pods['TransitPod']?.classification, 'converted');
      expect(plan.pods['TransitPod']?.requiredBy, contains('RootPod'));
    },
  );

  test('AC-046-520 a resolution failure excludes only its root pod', () async {
    File(
      p.join(root.path, '.dart_tool', 'flutter_build', 'alpha.podspec'),
    ).writeAsStringSync('''
Pod::Spec.new do |s|
  s.name = 'alpha'
  s.dependency 'MissingRoot', '= 9.9.9'
  s.dependency 'WorkingRoot', '= 1.0.0'
end
''');
    final shard = cdn.shard('WorkingRoot');
    File(p.join(root.path, 'cache', 'index', '$shard.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('WorkingRoot/1.0.0\n');
    File(p.join(root.path, 'cache', 'specs', 'WorkingRoot', '1.0.0.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'name': 'WorkingRoot',
          'ios': {'deployment_target': '12.0'},
          'source_files': 'Sources/*.m',
        }),
      );
    final coordinator = PodConversionCoordinator(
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
          }) async => (path: '/cache/pod-$pod', module: pod),
    );
    final plan = await coordinator.prepare(
      projectRoot: root.path,
      iosDeploymentTarget: '13.0',
      pluginPodspecs: {
        'alpha': p.join(
          root.path,
          '.dart_tool',
          'flutter_build',
          'alpha.podspec',
        ),
      },
      offline: true,
    );
    expect(plan.pods['MissingRoot']?.reason, 'resolve_conflict');
    expect(plan.pods['WorkingRoot']?.classification, 'converted');
  });
}
