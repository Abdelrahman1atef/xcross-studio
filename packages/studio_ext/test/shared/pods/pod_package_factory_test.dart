import 'dart:convert';
import 'dart:io';

import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_cache.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_converter_config.dart';
import 'package:studio_ext/shared/pods/pod_package_factory.dart';
import 'package:studio_ext/shared/pods/pod_source_materializer.dart';
import 'package:studio_ext/shared/pods/pods_cdn.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_manifest.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_package.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_slices.dart';
import 'package:studio_ext/src/shared/pods/pod_source_downloader.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_binary_check.dart';
import 'package:test/test.dart';

const _arm64Plist = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>AvailableLibraries</key><array>
<dict><key>LibraryIdentifier</key><string>ios-arm64</string>
<key>SupportedPlatform</key><string>ios</string>
<key>SupportedArchitectures</key><array><string>arm64</string></array></dict>
</array></dict></plist>
''';

/// Source trees served by the fake downloader, by pod name.
const _trees = <String, Map<String, String>>{
  'SwiftBase': {'Sources/Base.swift': 'public struct Base {}'},
  'ObjcPod': {
    'Classes/Widget.h': '@interface Widget : NSObject @end',
    'Classes/Widget.m': '#import "Widget.h"\n@implementation Widget @end',
  },
  'MixPod': {
    'Sources/Legacy.h': '@interface Legacy : NSObject @end',
    'Sources/Legacy.m': '@implementation Legacy @end',
    'Sources/Modern.swift': 'public final class Modern { let l = Legacy() }',
  },
  'BinPod': {
    'Vendor/BinPod.xcframework/Info.plist': _arm64Plist,
    'Vendor/BinPod.xcframework/PrivacyInfo.xcprivacy': '<plist/>',
  },
};

const _specs = <String, Map<String, Object?>>{
  'SwiftBase': {'source_files': 'Sources/*.swift'},
  'ObjcPod': {
    'source_files': 'Classes/*.{h,m}',
    'dependencies': {'SwiftBase': <String>[]},
  },
  'MixPod': {'source_files': 'Sources/*.{h,m,swift}'},
  'BinPod': {
    'vendored_frameworks': 'Vendor/BinPod.xcframework',
    'resource_bundles': {
      'BinPod': 'Vendor/BinPod.xcframework/PrivacyInfo.xcprivacy',
    },
  },
  'FailPod': {'source_files': 'Sources/*.m'},
};

void main() {
  late Directory root;
  late PodsCdn cdn;
  late PodCache cache;
  late Map<String, int> fetches;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pod-package-factory-');
    cdn = PodsCdn(
      cacheRoot: Directory(p.join(root.path, 'cdn')),
      client: MockClient((_) async => throw StateError('network disabled')),
      environment: const {},
      fileFactory: File.new,
    );
    cache = PodCache(
      root: Directory(p.join(root.path, 'pods')),
      fileFactory: File.new,
      directoryFactory: Directory.new,
      processAlive: (_) => false,
      processId: 42,
    );
    fetches = {};
    for (final MapEntry(key: pod, value: spec) in _specs.entries) {
      File(p.join(root.path, 'cdn', 'index', '${cdn.shard(pod)}.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('$pod/1.0.0\n', mode: FileMode.append);
      File(p.join(root.path, 'cdn', 'specs', pod, '1.0.0.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'name': pod,
            'version': '1.0.0',
            'platforms': {'ios': '12.0'},
            'source': {'http': 'https://example.test/$pod.zip'},
            ...spec,
          }),
        );
    }
    Directory(
      p.join(root.path, 'app', '.dart_tool', 'flutter_build'),
    ).createSync(recursive: true);
  });

  tearDown(() => root.delete(recursive: true));

  String podspec(String plugin) => p.join(
    root.path,
    'app',
    '.dart_tool',
    'flutter_build',
    '$plugin.podspec',
  );

  Map<String, String> plugins(Map<String, String> podByPlugin) {
    for (final MapEntry(key: plugin, value: pod) in podByPlugin.entries) {
      File(podspec(plugin)).writeAsStringSync(
        "Pod::Spec.new do |s|\n  s.name = '$plugin'\n  s.dependency '$pod'\nend\n",
      );
    }
    return {for (final plugin in podByPlugin.keys) plugin: podspec(plugin)};
  }

  Future<void> fetch(Map<String, Object?> spec, Directory destination) async {
    final pod = '${spec['name']}';
    fetches[pod] = (fetches[pod] ?? 0) + 1;
    // Like PodSourceDownloader: it stages elsewhere and renames into place,
    // treating an existing destination as another build's finished result.
    expect(destination.existsSync(), isFalse);
    if (pod == 'FailPod') {
      File(p.join(destination.path, 'partial.bin'))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
      throw const PodDownloadFailed('HTTP 404 from example.test');
    }
    for (final MapEntry(key: relative, value: text) in _trees[pod]!.entries) {
      File(p.join(destination.path, relative))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
    }
  }

  PodConversionCoordinator coordinator() => PodConversionCoordinator(
    cdn: cdn,
    config: const PodConverterConfig(
      enabled: true,
      kinds: {'binary', 'objc', 'swift', 'mixed'},
      skipped: {},
    ),
    fileFactory: File.new,
    materialize: PodPackageFactory(
      cache: cache,
      fetchSource: fetch,
      sourceMaterializer: const PodSourceMaterializer(
        directoryFactory: Directory.new,
        fileFactory: File.new,
        linkFactory: Link.new,
      ),
      binaryPackage: const PodBinaryPackage(
        manifest: PodBinaryManifest(),
        directoryFactory: Directory.new,
        fileFactory: File.new,
        slices: PodBinarySlices(File.new),
        swiftBinaryCheck: PodSwiftBinaryCheck(
          directoryFactory: Directory.new,
          fileFactory: File.new,
        ),
      ),
      directoryFactory: Directory.new,
      fileFactory: File.new,
    ).call,
  );

  String manifest(PlannedConversionPod pod) =>
      File(p.join(pod.packagePath!, 'Package.swift')).readAsStringSync();

  test(
    'AC-046-520 converts one graph per kind into local Swift packages',
    () async {
      final plan = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '13.0',
        pluginPodspecs: plugins({
          'alpha': 'ObjcPod',
          'beta': 'MixPod',
          'gamma': 'BinPod',
        }),
      );

      for (final pod in ['SwiftBase', 'ObjcPod', 'MixPod', 'BinPod']) {
        expect(plan.pods[pod]?.classification, 'converted', reason: pod);
      }
      expect(plan.pods['SwiftBase']?.kind, 'swift');
      expect(plan.pods['ObjcPod']?.kind, 'objc');
      expect(plan.pods['MixPod']?.kind, 'mixed');
      expect(plan.pods['BinPod']?.kind, 'binary');

      // The Objective-C pod links its converted Swift dependency by module.
      expect(
        manifest(plan.pods['ObjcPod']!),
        contains('.product(name: "SwiftBase", package: "pod-SwiftBase")'),
      );
      expect(
        File(
          p.join(
            plan.pods['ObjcPod']!.packagePath!,
            'Headers',
            'Public',
            'ObjcPod',
            'Widget.h',
          ),
        ).existsSync(),
        isTrue,
      );
      expect(manifest(plan.pods['MixPod']!), contains('name: "MixPodObjC"'));
      expect(
        File(
          p.join(
            plan.pods['BinPod']!.packagePath!,
            'Frameworks',
            'BinPod.xcframework',
            'Info.plist',
          ),
        ).readAsStringSync(),
        _arm64Plist,
      );
      expect(plan.pods['BinPod']?.module, 'BinPod');
      // Plan §8.7: a binary pod's privacy manifest bundle is staged too.
      expect(
        File(
          p.join(
            plan.pods['BinPod']!.packagePath!,
            'Resources',
            'BinPod.bundle',
            'PrivacyInfo.xcprivacy',
          ),
        ).existsSync(),
        isTrue,
      );
    },
  );

  test(
    'AC-046-26 AC-046-31 reuses the cached source and package, also offline',
    () async {
      final pluginPodspecs = plugins({'alpha': 'ObjcPod'});
      final first = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '13.0',
        pluginPodspecs: pluginPodspecs,
      );
      final again = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '13.0',
        pluginPodspecs: pluginPodspecs,
        offline: true,
      );

      expect(fetches, {'ObjcPod': 1, 'SwiftBase': 1});
      expect(
        again.pods['ObjcPod']?.packagePath,
        first.pods['ObjcPod']?.packagePath,
      );
      expect(again.fingerprint, first.fingerprint);

      // Another deployment target is another package, built from the
      // cached source without a new download.
      final other = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '15.0',
        pluginPodspecs: pluginPodspecs,
        offline: true,
      );
      expect(
        other.pods['ObjcPod']?.packagePath,
        isNot(first.pods['ObjcPod']?.packagePath),
      );
      expect(fetches, {'ObjcPod': 1, 'SwiftBase': 1});
    },
  );

  test(
    'AC-046-7 a download failure is reported and leaves no partial cache entry',
    () async {
      final plan = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '13.0',
        pluginPodspecs: plugins({'alpha': 'FailPod', 'beta': 'SwiftBase'}),
      );

      expect(plan.pods['FailPod']?.reason, 'download_failed');
      expect(plan.pods['FailPod']?.detail, contains('HTTP 404'));
      expect(plan.pods['FailPod']?.requiredBy, {'alpha'});
      expect(plan.pods['SwiftBase']?.classification, 'converted');
      final sources = Directory(p.join(root.path, 'pods', 'sources'));
      final leftovers = sources
          .listSync(recursive: true)
          .where((entity) => entity.path.contains('partial.bin'));
      expect(leftovers, isEmpty);
    },
  );

  test(
    'AC-046-31 offline, a pod whose source was never downloaded fails clearly',
    () async {
      final plan = await coordinator().prepare(
        projectRoot: p.join(root.path, 'app'),
        iosDeploymentTarget: '13.0',
        pluginPodspecs: plugins({'alpha': 'SwiftBase'}),
        offline: true,
      );

      expect(plan.pods['SwiftBase']?.reason, 'download_failed');
      expect(plan.pods['SwiftBase']?.detail, contains('offline'));
      expect(fetches, isEmpty);
    },
  );
}
