// studio: 046 — the build's CocoaPods converter seam.
import 'dart:convert';
import 'dart:io';

import 'package:darwin_sdk_kit/target/iphone/iphone_build_platform.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:test/test.dart';
import 'package:xcross/src/composition/pods/pod_conversion.dart';
import 'package:xcross/src/shared/flutter/build/ios_deployment_target.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugin_package.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugins.dart';
import 'package:xcross/src/shared/flutter/build/pod_package_build.dart';

import 'plugin_overrides_test.dart' as overrides;

void main() {
  const fs = overrides.OverrideTestFileSystem();
  late Directory tmp;
  late List<String> converted;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('xcross_pod_build_');
    converted = [];
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  void write(String path, String text) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);

  IosPlugin plugin(String name, String pod, {bool swiftPackage = false}) {
    final root = p.join(tmp.path, 'pub', name);
    write(p.join(root, 'pubspec.yaml'), 'name: $name\nversion: 1.0.0\n');
    write(
      p.join(root, 'ios', '$name.podspec'),
      "Pod::Spec.new do |s|\n  s.dependency 'Flutter'\n"
      "  s.dependency '$pod'\nend\n",
    );
    if (swiftPackage) {
      write(p.join(root, 'ios', name, 'Package.swift'), '// shipped');
    }
    return IosPlugin(name: name, fileSystem: fs, packageRoot: root);
  }

  PodConversionCoordinator coordinator() {
    final cdn = PodsCdn(
      cacheRoot: Directory(p.join(tmp.path, 'pods')),
      // Index requests answer with an empty shard: not on the CDN.
      client: MockClient((_) async => http.Response('', 200)),
      environment: const {},
      fileFactory: File.new,
    );
    write(
      p.join(tmp.path, 'pods', 'index', '${cdn.shard('Widget')}.txt'),
      'Widget/2.0.0\n',
    );
    write(
      p.join(tmp.path, 'pods', 'specs', 'Widget', '2.0.0.json'),
      jsonEncode({
        'name': 'Widget',
        'platforms': {'ios': '12.0'},
        'source_files': 'Sources/*.m',
      }),
    );
    return PodConversionCoordinator(
      cdn: cdn,
      config: const PodConverterConfig(
        enabled: true,
        kinds: {'binary', 'objc', 'swift', 'mixed'},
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
            converted.add(pod);
            return (path: '/pods/$pod', module: '${pod}Kit');
          },
    );
  }

  test('AC-046-521 the provider converts podspec-only plugins and reports the '
      'plugins a pod leaves out', () async {
    final build =
        await CoordinatedPodPackageProvider(
          coordinator: coordinator(),
          buildTarget: 'device',
        ).prepare(
          projectRoot: tmp.path,
          plugins: [
            plugin('alpha', 'Widget'),
            plugin('beta', 'GhostSDK'),
            // Plan §3.1: its own Package.swift wins; its pods are not touched.
            plugin('gamma', 'SpmOnlyPod', swiftPackage: true),
          ],
          deploymentTarget: const IosDeploymentTarget(
            '13.0',
            platform: IPhoneBuildPlatform(),
          ),
          distribution: false,
        );

    expect(converted, ['Widget']);
    expect(build!.packages, {'Widget': '/pods/Widget'});
    expect(build.modules, {'Widget': 'WidgetKit'});
    expect(build.fingerprint, isNotEmpty);
    final report = build.reports.single;
    expect(report.plugin, 'beta');
    expect(report.pod, 'GhostSDK');
    expect(report.reason, 'not_on_cdn');
    expect(report.code, 'build.pod_unsupported');
    expect(report.buildTarget, 'device');
    expect(report.mode, 'debug');
    expect(report.formatWarning(), contains('Plugin "beta" is left out'));
  });

  test('AC-046-23 the converter exists only with XCROSS_POD_CONVERTER=on', () {
    expect(
      podConversionFromEnvironment(environment: {}, cacheRoot: tmp.path),
      isNull,
    );
    expect(
      podConversionFromEnvironment(
        environment: {'XCROSS_POD_CONVERTER': 'off'},
        cacheRoot: tmp.path,
      ),
      isNull,
    );
    expect(
      podConversionFromEnvironment(
        environment: {'XCROSS_POD_CONVERTER': 'on'},
        cacheRoot: tmp.path,
      ),
      isA<PodConversionCoordinator>(),
    );
  });

  group('AC-046-522 plan §3.5 fallback after a compile failure', () {
    const packages = {
      'Base': r'C:\Users\dev\AppData\Local\xcross\pods\packages\Base\1.0.0-abc',
      'Mid': '/cache/pods/packages/Mid/2.0.0-def',
      'Top': '/cache/pods/packages/Top/3.0.0-123',
      'Other': '/cache/pods/packages/Other/1.0.0-456',
    };
    const manifests = {
      'Mid': '.package(name: "pod-Base", path: "../pod-Base")',
      'Top': '.package(name: "pod-Mid", path: "../pod-Mid")',
      'Other': '',
    };

    test('names the pod through its staged alias or its cache folder', () {
      expect(
        PodBuildFallback.failedPod(
          '/w/Packages/pod-Mid/Sources/Mid/A.m:3:1: error: unknown type',
          packages,
        ),
        'Mid',
      );
      expect(
        PodBuildFallback.failedPod(
          r'C:\Users\dev\AppData\Local\xcross\pods\packages\Base\1.0.0-abc'
          r'\Sources\Base\b.c:1: error: x',
          packages,
        ),
        'Base',
      );
      // SwiftPM's own messages use the lowercased package identity.
      expect(
        PodBuildFallback.failedPod(
          "error: 'pod-mid': public headers directory path for 'Mid_xcross' is invalid",
          packages,
        ),
        'Mid',
      );
      // A plugin's own error is not a pod failure: no fallback.
      expect(
        PodBuildFallback.failedPod(
          '/w/plugins/alpha/Sources/a.swift: error: x',
          packages,
        ),
        isNull,
      );
      expect(
        PodBuildFallback.firstError('warning: a\n  x.m:1: error: boom\n'),
        'x.m:1: error: boom',
      );
    });

    test('a distribution build stops instead of leaving plugins out', () {
      expect(
        PodBuildFallback.strictStop(
          'Mid',
          'x.m:1: error: boom',
          distribution: false,
        ),
        isNull,
      );
      final stop = PodBuildFallback.strictStop(
        'Mid',
        'x.m:1: error: boom',
        distribution: true,
      );
      expect('$stop', contains('[pod.compile_failed] Pod "Mid" failed'));
      expect('$stop', contains('XCROSS_POD_SKIP=Mid'));
    });

    test('leaves out the pod and every pod built on it, only those', () {
      String? read(String path) =>
          manifests[packages.entries
              .firstWhere((entry) => entry.value == path)
              .key];
      expect(PodBuildFallback.podsNeeding('Base', packages, read), {
        'Base',
        'Mid',
        'Top',
      });
      expect(PodBuildFallback.podsNeeding('Top', packages, read), {'Top'});
      expect(
        PodBuildFallback.usesAny(
          '.product(name: "MidKit", package: "pod-Mid")',
          {'Mid'},
        ),
        isTrue,
      );
    });
  });

  test('AC-046-522 converted pod resources travel with the plugins', () {
    const built = GeneratedPluginsBuildResult(
      libraryPath: '/lib',
      dylibPaths: ['/lib/a.dylib'],
      modulesDir: null,
    );
    expect(identical(built.withResources(const []), built), isTrue);
    expect(
      built.withResources(['/pods/Widget/Resources']).resourceDirectories,
      ['/pods/Widget/Resources'],
    );
  });
}
