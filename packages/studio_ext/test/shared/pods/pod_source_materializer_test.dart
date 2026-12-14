import 'dart:io';

import 'package:path/path.dart' as p;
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

  test('AC-046-520 stages Objective-C sources and SwiftPM headers', () {
    File(p.join(source.path, 'Sources', 'Thing.m'))
      ..createSync(recursive: true)
      ..writeAsStringSync('@interface Thing @end');
    File(
      p.join(source.path, 'Sources', 'Thing.h'),
    ).writeAsStringSync('@interface Thing @end');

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
    expect(
      File(p.join(output.path, 'Sources', 'Thing', 'Thing.m')).existsSync(),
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
    File(p.join(source.path, 'Sources', 'Thing.swift'))
      ..createSync(recursive: true)
      ..writeAsStringSync('public struct Thing {}');

    materializer.materialize(
      pod: 'SwiftPod',
      version: '1.0.0',
      kind: 'swift',
      spec: {'name': 'SwiftPod', 'source_files': 'Sources/*.swift'},
      selectedSubspecs: {},
      iosDeploymentTarget: '13.0',
      source: source,
      destination: output,
    );

    expect(
      File(
        p.join(output.path, 'Sources', 'SwiftPod', 'Thing.swift'),
      ).existsSync(),
      isTrue,
    );
    expect(File(p.join(output.path, 'Package.swift')).existsSync(), isTrue);
  });
}
