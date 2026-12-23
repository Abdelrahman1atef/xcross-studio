import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_source_materializer.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late Directory source;
  late Directory output;
  late PodSourceMaterializer materializer;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pod-source-materializer-');
    source = Directory(p.join(root.path, 'source'))..createSync();
    output = Directory(p.join(root.path, 'package'));
    materializer = const PodSourceMaterializer(
      directoryFactory: Directory.new,
      fileFactory: File.new,
      linkFactory: Link.new,
    );
  });

  tearDown(() => root.delete(recursive: true));

  void write(String relative, String text) =>
      File(p.join(source.path, relative))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);

  test('AC-046-520 stages Objective-C sources and SwiftPM headers', () {
    write('Sources/Thing.m', '@implementation Thing @end');
    write('Sources/Thing.h', '@interface Thing @end');

    final module = materializer.materialize(
      pod: 'ThingPod',
      version: '1.2.0',
      kind: 'objc',
      spec: {
        'name': 'ThingPod',
        'module_name': 'Thing',
        'source_files': 'Sources/*.{h,m}',
        'public_header_files': 'Sources/*.h',
      },
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    expect(module, 'Thing');
    expect(File(p.join(output.path, 'Package.swift')).existsSync(), isTrue);
    // Plan §7.1: sources keep their original folder tree under the module.
    expect(
      File(
        p.join(output.path, 'Sources', 'Thing', 'Sources', 'Thing.m'),
      ).existsSync(),
      isTrue,
    );
    expect(
      File(
        p.join(output.path, 'Headers', 'Public', 'Thing', 'Thing.h'),
      ).existsSync(),
      isTrue,
    );
  });

  test('AC-046-520 stages Swift-only sources under the module target', () {
    write('Sources/Thing.swift', 'public struct Thing {}');

    materializer.materialize(
      pod: 'SwiftPod',
      version: '1.0.0',
      kind: 'swift',
      spec: {'name': 'SwiftPod', 'source_files': 'Sources/*.swift'},
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
      dependencies: ['BasePod'],
      dependencyModules: {'BasePod': 'Base'},
    );

    expect(
      File(
        p.join(output.path, 'Sources', 'SwiftPod', 'Sources', 'Thing.swift'),
      ).existsSync(),
      isTrue,
    );
    final manifest = File(
      p.join(output.path, 'Package.swift'),
    ).readAsStringSync();
    expect(manifest, contains('.library(name: "SwiftPod"'));
    // A converted dependency is used by its module (product) name.
    expect(
      manifest,
      contains('.product(name: "Base", package: "pod-BasePod")'),
    );
  });

  test(
    'AC-046-520 splits a mixed pod whose Swift uses Objective-C into two targets',
    () {
      write('Sources/Legacy.h', '@interface Legacy : NSObject @end');
      write('Sources/Legacy.m', '@implementation Legacy @end');
      write(
        'Sources/Modern.swift',
        'public final class Modern { let l = Legacy() }',
      );

      final module = materializer.materialize(
        pod: 'MixKit',
        version: '2.0.0',
        kind: 'mixed',
        spec: {'name': 'MixKit', 'source_files': 'Sources/*.{h,m,swift}'},
        selectedSubspecs: {},
        iosDeploymentTarget: '13.0',
        source: source,
        destination: output,
      );

      expect(module, 'MixKit');
      expect(
        File(
          p.join(output.path, 'Sources', 'MixKitObjC', 'Sources', 'Legacy.m'),
        ).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(output.path, 'Sources', 'MixKit', 'Sources', 'Modern.swift'),
        ).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(output.path, 'Sources', 'MixKit', 'MixKit_Exported.swift'),
        ).readAsStringSync(),
        contains('@_exported import MixKitObjC'),
      );
      final manifest = File(
        p.join(output.path, 'Package.swift'),
      ).readAsStringSync();
      expect(manifest, contains('name: "MixKitObjC"'));
      expect(manifest, contains('path: "Sources/MixKit"'));
      expect(manifest, contains('"MixKitObjC",'));
      expect(manifest, contains('.library(name: "MixKit"'));
      expect(manifest, isNot(contains('\n\n    ')));
    },
  );

  test('AC-046-520 applies settings, prefix header, ARC split, private headers '
      'and resources to an Objective-C pod', () {
    write('Classes/Public/Kit.h', '@interface Kit : NSObject @end');
    write('Classes/Internal/Secret.h', '#if SWIFT_PACKAGE\n#endif');
    write('Classes/Arc/Kit.m', '#import "Kit.h"');
    write('Classes/Legacy/Old.m', '#import "Kit.h"');
    write('Assets/icon.png', 'png');
    write('Assets/Shipped.bundle/data.json', '{}');

    final module = materializer.materialize(
      pod: 'Kit',
      version: '3.0.0',
      kind: 'objc',
      spec: {
        'name': 'Kit',
        'module_name': 'KitCore',
        'source_files': 'Classes/**/*.{h,m}',
        'public_header_files': 'Classes/Public/*.h',
        'requires_arc': ['Classes/Arc/*.m'],
        'prefix_header_contents': '#define KIT 1',
        'pod_target_xcconfig': {
          'GCC_PREPROCESSOR_DEFINITIONS': r'$(inherited) KIT_LEVEL=2',
          'HEADER_SEARCH_PATHS': r'"${PODS_TARGET_SRCROOT}/Classes/Internal"',
        },
        'compiler_flags': '-Werror -DFAST=1',
        'frameworks': ['UIKit'],
        'libraries': 'z',
        'resource_bundles': {
          'Kit': ['Assets/*.png'],
        },
        'resources': ['Assets/Shipped.bundle'],
      },
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    expect(module, 'KitCore');
    String file(String relative) =>
        File(p.join(output.path, relative)).readAsStringSync();
    bool exists(String relative) =>
        File(p.join(output.path, relative)).existsSync();
    final manifest = file('Package.swift');
    // Plan §8.5: the module target exports Headers/Public, so SwiftPM gives
    // dependents `-I` to it; its own target also sees the private tree.
    expect(manifest, contains('path: ".",'));
    expect(manifest, contains('sources: ["Sources/KitCore"],'));
    // The staged resources are the engine's to copy, not SwiftPM's.
    expect(
      RegExp('exclude: .*"Resources"').allMatches(manifest),
      hasLength('.target('.allMatches(manifest).length),
    );
    expect(manifest, contains('publicHeadersPath: "Headers/Public",'));
    expect(manifest, contains('.headerSearchPath("Headers/Private/KitCore")'));
    // Plan §8.4: settings, with -Werror always dropped.
    expect(manifest, contains('.define("KIT_LEVEL", to: "2")'));
    expect(
      manifest,
      contains('.headerSearchPath("Sources/KitCore/Classes/Internal")'),
    );
    expect(manifest, isNot(contains('-Werror')));
    expect(manifest, contains('.linkedFramework("UIKit")'));
    expect(manifest, contains('.linkedLibrary("z")'));
    // Plan §8.6: the prefix header is found through a search path.
    expect(manifest, contains('"-include", "Kit-prefix.pch"'));
    // SwiftPM must not compile the prefix header as a source.
    expect(manifest, contains('"Sources/KitCore/xcross/Kit-prefix.pch"'));
    expect(file('Sources/KitCore/xcross/Kit-prefix.pch'), contains('KIT 1'));
    // Plan §8.3: non-ARC files build in their own target.
    expect(manifest, contains('name: "KitCore_noarc"'));
    expect(manifest, contains('"-fno-objc-arc"'));
    expect(exists('Sources/KitCore_noarc/Classes/Legacy/Old.m'), isTrue);
    expect(exists('Sources/KitCore/Classes/Arc/Kit.m'), isTrue);
    expect(
      Directory(
        p.join(output.path, 'Sources/KitCore_noarc/include'),
      ).existsSync(),
      isTrue,
    );
    // Plan §8.5 item 2: private headers never reach the public tree.
    expect(exists('Headers/Public/KitCore/Kit.h'), isTrue);
    expect(exists('Headers/Public/KitCore/Secret.h'), isFalse);
    expect(exists('Headers/Private/KitCore/Secret.h'), isTrue);
    // Plan §8.9: SWIFT_PACKAGE conditions take the CocoaPods branch.
    expect(
      file('Sources/KitCore/Classes/Internal/Secret.h'),
      contains('XCROSS_POD_NOT_SWIFT_PACKAGE'),
    );
    // Plan §8.7: bundles and shipped bundle folders, listed for the engine.
    expect(exists('Resources/Kit.bundle/icon.png'), isTrue);
    expect(exists('Resources/Kit.bundle/Info.plist'), isTrue);
    expect(exists('Resources/Shipped.bundle/data.json'), isTrue);
    final metadata = jsonDecode(file('xcross-pod.json')) as Map;
    expect(metadata['resources'], contains('Shipped.bundle/data.json'));
    expect(metadata['patches'], isNotEmpty);
  });

  test('AC-046-520 an uncompiled resource leaves the pod out', () {
    write('Sources/A.m', '');
    write('Views/Main.storyboard', '<xml/>');

    expect(
      () => materializer.materialize(
        pod: 'ViewPod',
        version: '1.0.0',
        kind: 'objc',
        spec: {
          'name': 'ViewPod',
          'source_files': 'Sources/*.m',
          'resources': ['Views/*.storyboard'],
        },
        selectedSubspecs: {},
        iosDeploymentTarget: '13.0',
        source: source,
        destination: output,
      ),
      throwsA(
        isA<PodConversionUnsupported>().having(
          (error) => error.reason,
          'reason',
          'uncompiled_resource',
        ),
      ),
    );
  });

  test("AC-046-7 the pod's headers carry the macros its users need", () {
    write('Sources/GPB.h', '#if USE_FRAMEWORKS\n#import <Buf/Any.h>\n#endif');
    write('Sources/Any.h', '@class Any;');
    write('Sources/GPB.m', '#import "GPB.h"');

    materializer.materialize(
      pod: 'Buf',
      version: '1.0.0',
      kind: 'objc',
      spec: {
        'name': 'Buf',
        'source_files': 'Sources/*.{h,m}',
        'user_target_xcconfig': {
          'GCC_PREPROCESSOR_DEFINITIONS': r'$(inherited) USE_FRAMEWORKS=1',
        },
      },
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    String public(String name) => File(
      p.join(output.path, 'Headers', 'Public', 'Buf', name),
    ).readAsStringSync();
    expect(public('GPB.h'), startsWith('#ifndef USE_FRAMEWORKS\n'));
    expect(public('Any.h'), '@class Any;');
  });

  test('AC-046-8 the Swift half of a mixed pod reads private headers by '
      'module path too', () {
    write('Sources/Api.h', '#import <Mixed/Http.h>');
    write('Sources/Http.h', '@interface Http : NSObject @end');
    write('Sources/Http.m', '#import "Mixed-Swift.h"');
    write('Sources/Pay.swift', 'public final class Pay {}');

    // A public API with an Objective-C type needs the header in every user.
    void generate(Directory destination) => materializer.materialize(
      pod: 'Mixed',
      version: '1.0.0',
      kind: 'mixed',
      spec: {
        'name': 'Mixed',
        'source_files': 'Sources/*.{h,m,swift}',
        'private_header_files': 'Sources/Http.h',
      },
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: destination,
    );
    generate(output);

    final manifest = File(
      p.join(output.path, 'Package.swift'),
    ).readAsStringSync();
    expect(manifest, contains('/Headers/Private", "-Xcc"'));
    expect(manifest, contains('/Headers/Private/Mixed"'));
    expect(manifest, contains('"-internal-import-bridging-header"'));

    write('Sources/Pay.swift', 'public func pay(\n  over http: Http\n) {}');
    final exposed = Directory(p.join(root.path, 'exposed'));
    generate(exposed);
    expect(
      File(p.join(exposed.path, 'Package.swift')).readAsStringSync(),
      contains('"-import-objc-header"'),
    );
  });

  test('AC-046-17 a bundle inside a resource bundle is kept whole', () {
    write('Resources/Places/Places.bundle/Info.plist', 'inner');
    write('Resources/Places/Places.bundle/en.lproj/A.strings', 'a');

    materializer.stageResourcesOf(
      pod: 'Places',
      spec: {
        'name': 'Places',
        'resource_bundles': {
          'PlacesResources': ['Resources/Places/**'],
        },
      },
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    final bundle = p.join(output.path, 'Resources', 'PlacesResources.bundle');
    String read(String relative) =>
        File(p.join(bundle, relative)).readAsStringSync();
    expect(read('Places.bundle/Info.plist'), 'inner');
    expect(read('Places.bundle/en.lproj/A.strings'), 'a');
    expect(read('Info.plist'), contains('org.cocoapods.PlacesResources'));
  });

  test('AC-046-8 a source pod links its own vendored frameworks', () {
    write('Sources/Core.h', '@interface Core : NSObject @end');
    write('Sources/Core.m', '#import "MixKit-Swift.h"');
    write('Sources/Bridge.swift', 'import Magnes');
    for (final (kind, glob) in [
      ('objc', 'Sources/*.{h,m}'),
      ('swift', 'Sources/*.{swift}'),
      ('mixed', 'Sources/*.{h,m,swift}'),
    ]) {
      final package = Directory(p.join(root.path, kind));
      Directory(
        p.join(package.path, 'Frameworks', 'Magnes.xcframework'),
      ).createSync(recursive: true);
      materializer.materialize(
        pod: 'MixKit',
        version: '2.0.0',
        kind: kind,
        spec: {'name': 'MixKit', 'source_files': glob},
        selectedSubspecs: {},
        iosDeploymentTarget: '13.0',
        source: source,
        destination: package,
        vendoredFrameworks: ['Magnes'],
      );
      final manifest = File(
        p.join(package.path, 'Package.swift'),
      ).readAsStringSync();
      expect(
        manifest,
        contains(
          '.binaryTarget(name: "Magnes", path: "Frameworks/Magnes.xcframework")',
        ),
        reason: kind,
      );
      // The product carries it, and every compiled target depends on it.
      expect(manifest, matches(r'\.library\(.*"Magnes"\]\)'), reason: kind);
      expect(
        RegExp(r'^ +"Magnes",$', multiLine: true).allMatches(manifest),
        hasLength(kind == 'mixed' ? 2 : 1),
        reason: kind,
      );
    }
  });

  test('AC-046-520 other pods can import the Swift half of a mixed pod', () {
    write('Sources/Core.h', '@interface Core : NSObject @end');
    write(
      'Sources/Core.m',
      '#import "MixKit-Swift.h"\n@implementation Core @end',
    );
    write('Sources/Bridge.swift', 'public final class Bridge {}');

    materializer.materialize(
      pod: 'MixKit',
      version: '2.0.0',
      kind: 'mixed',
      spec: {'name': 'MixKit', 'source_files': 'Sources/*.{h,m,swift}'},
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    String public(String name) =>
        File(p.join(output.path, 'Headers', 'Public', name)).readAsStringSync();
    expect(public('MixKit/MixKit-Swift.h'), '@import MixKit_swift;\n');
    expect(
      public('module.modulemap'),
      contains('textual header "MixKit/MixKit-Swift.h"'),
    );
    expect(public('MixKit/MixKit-umbrella.h'), isNot(contains('-Swift.h')));
    expect(
      File(p.join(output.path, 'Package.swift')).readAsStringSync(),
      contains('targets: ["MixKit", "MixKit_swift"]'),
    );
  });

  test('AC-046-520 a mixed pod that uses itself both ways is unsupported', () {
    write('Sources/Core.h', '@interface Core : NSObject @end');
    write(
      'Sources/Core.m',
      '#import "MixKit-Swift.h"\n@interface Core : NSObject @end\n'
          '@implementation Core @end',
    );
    write(
      'Sources/Bridge.swift',
      'public final class Bridge { let c = Core() }',
    );

    expect(
      () => materializer.materialize(
        pod: 'MixKit',
        version: '2.0.0',
        kind: 'mixed',
        spec: {'name': 'MixKit', 'source_files': 'Sources/*.{h,m,swift}'},
        selectedSubspecs: {},
        iosDeploymentTarget: '13.0',
        source: source,
        destination: output,
      ),
      throwsA(
        isA<PodConversionUnsupported>().having(
          (error) => error.reason,
          'reason',
          'objc_uses_own_swift',
        ),
      ),
    );
  });
}
