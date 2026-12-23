import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/assets/asset_catalog_compiler.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/shared/pods/pod_source_materializer.dart';
import 'package:test/test.dart';

import '../../support/png_builder.dart';
import '../../support/test_file_system.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('pod-catalog-'));
  tearDown(() => root.deleteSync(recursive: true));

  void image(String name, String filename, List<int> bytes) {
    final set = p.join(
      root.path,
      'source',
      'Kit',
      'Media.xcassets',
      '$name.imageset', //
    );
    File(p.join(set, filename))
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    File(p.join(set, 'Contents.json')).writeAsStringSync(
      jsonEncode({
        'images': [
          {'idiom': 'universal', 'scale': '1x', 'filename': filename},
        ],
        'info': {'version': 1, 'author': 'xcode'},
      }),
    );
  }

  List<String> stage(Map<String, Object?> attributes, {bool compile = true}) =>
      PodSourceMaterializer(
        directoryFactory: Directory.new,
        fileFactory: File.new,
        linkFactory: Link.new,
        compileCatalogs: !compile
            ? null
            : (catalogs, target) {
                final result = AssetCatalogCompiler(
                  fileSystem: const IoFileSystem(),
                  paths: p.context,
                ).compile(catalogs, deploymentTarget: target);
                return (
                  car: result.car,
                  issues: [for (final issue in result.issues) '$issue'],
                );
              },
      ).stageResourcesOf(
        pod: 'Kit',
        spec: {'name': 'Kit', 'version': '1.0.0', ...attributes},
        selectedSubspecs: const {},
        source: Directory(p.join(root.path, 'source')),
        destination: Directory(p.join(root.path, 'package')),
        iosDeploymentTarget: '15.0',
      );

  const bundled = {
    'resource_bundles': {
      'KitMedia': ['Kit/*.xcassets'],
    },
  };
  final unsupported = throwsA(
    isA<PodConversionUnsupported>().having(
      (error) => error.reason,
      'reason',
      'uncompiled_resource',
    ),
  );

  test('AC-046-17 image catalogs in a pod bundle become its Assets.car', () {
    image('one', 'a.png', solidPng(4, 4, (1, 2, 3, 255)));
    image('two', 'a.png', solidPng(4, 4, (9, 8, 7, 255)));
    expect(stage(bundled), contains('KitMedia.bundle/Assets.car'));
    final bundle = p.join(root.path, 'package', 'Resources', 'KitMedia.bundle');
    expect(File(p.join(bundle, 'Assets.car')).lengthSync(), greaterThan(0));
    expect(File(p.join(bundle, 'Info.plist')).existsSync(), isTrue);
    expect(File(p.join(bundle, 'Contents.json')).existsSync(), isFalse);
  });

  test('AC-046-17 a catalog that cannot be compiled is refused by name', () {
    image('one', 'a.svg', utf8.encode('<svg/>'));
    expect(() => stage(bundled), unsupported);
    expect(() => stage(bundled, compile: false), unsupported);
    expect(
      () => stage(const {
        'resources': ['Kit/*.xcassets'],
      }),
      unsupported,
    );
  });
}
