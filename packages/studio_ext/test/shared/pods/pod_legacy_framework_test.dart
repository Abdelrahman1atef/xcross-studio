import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:studio_ext/src/shared/pods/pod_binary_manifest.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_package.dart';
import 'package:studio_ext/src/shared/pods/pod_binary_slices.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_binary_check.dart';
import 'package:studio_ext/src/shared/pods/pod_xcconfig.dart';
import 'package:test/test.dart';

const _arm64 = 0x0100000c;
const _x64 = 0x01000007;

/// A Mach-O object with one LC_BUILD_VERSION command.
Uint8List _object(int cpu, int platform) {
  final data = ByteData(56);
  const little = Endian.little;
  data
    ..setUint32(0, 0xfeedfacf, little)
    ..setUint32(4, cpu, little)
    ..setUint32(12, 1, little)
    ..setUint32(16, 1, little)
    ..setUint32(20, 24, little)
    ..setUint32(32, 0x32, little)
    ..setUint32(36, 24, little)
    ..setUint32(40, platform, little);
  return data.buffer.asUint8List();
}

Uint8List _archive(Uint8List object) => Uint8List.fromList([
  ...latin1.encode('!<arch>\n'),
  ...latin1.encode(
    '${'a.o'.padRight(16)}${'0'.padRight(12)}${'0'.padRight(6)}'
    '${'0'.padRight(6)}${'644'.padRight(8)}'
    '${'${object.length}'.padRight(10)}`\n',
  ),
  ...object,
]);

Uint8List _fat(List<(int, Uint8List)> slices) {
  final header = ByteData(8 + slices.length * 20)
    ..setUint32(0, 0xcafebabe)
    ..setUint32(4, slices.length);
  var offset = header.lengthInBytes;
  final body = <int>[];
  for (final (index, (cpu, bytes)) in slices.indexed) {
    header
      ..setUint32(8 + index * 20, cpu)
      ..setUint32(16 + index * 20, offset)
      ..setUint32(20 + index * 20, bytes.length);
    offset += bytes.length;
    body.addAll(bytes);
  }
  return Uint8List.fromList([...header.buffer.asUint8List(), ...body]);
}

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('legacy-pod-'));
  tearDown(() => root.deleteSync(recursive: true));

  void convert(
    Map<String, Object?> attributes, {
    bool simulator = false,
    Map<String, String> dependencies = const {},
  }) =>
      const PodBinaryPackage(
        manifest: PodBinaryManifest(),
        directoryFactory: Directory.new,
        fileFactory: File.new,
        slices: PodBinarySlices(File.new),
        swiftBinaryCheck: PodSwiftBinaryCheck(
          directoryFactory: Directory.new,
          fileFactory: File.new,
        ),
      ).writeFromSpec(
        pod: 'Vision',
        spec: {'name': 'Vision', 'version': '1.0.0', ...attributes},
        context: PodBuildContext(simulator: simulator, distribution: false),
        source: Directory(p.join(root.path, 'source')),
        destination: Directory(p.join(root.path, 'package')),
        iosDeploymentTarget: '15.5',
        dependencies: dependencies,
      );

  File vendor(String name, Uint8List bytes) {
    final framework = p.join(
      root.path,
      'source',
      'Frameworks',
      '$name.framework',
    );
    File(p.join(framework, 'Headers', '$name.h'))
      ..createSync(recursive: true)
      ..writeAsStringSync('');
    return File(p.join(framework, name))..writeAsBytesSync(bytes);
  }

  final device = _archive(_object(_arm64, 2));

  test('AC-046-8 a fat legacy framework keeps only its arm64 device slice', () {
    vendor(
      'Vision',
      _fat([(_x64, _archive(_object(_x64, 7))), (_arm64, device)]),
    );
    convert(
      const {'vendored_frameworks': 'Frameworks/*.framework'},
      dependencies: {'Session-Fetcher': 'Session_Fetcher'},
    );
    final wrapped = p.join(
      root.path,
      'package',
      'Frameworks',
      'Vision.xcframework',
    );
    final slice = p.join(wrapped, 'ios-arm64', 'Vision.framework');
    expect(File(p.join(slice, 'Vision')).readAsBytesSync(), device);
    expect(
      File(p.join(slice, 'Modules', 'module.modulemap')).readAsStringSync(),
      contains('umbrella header "Vision.h"'),
    );
    expect(
      const PodBinarySlices(File.new).requireArm64(
        pod: 'Vision',
        framework: Directory(wrapped),
        variant: null,
        needed: 'ios-arm64',
      ),
      'ios-arm64',
    );
    final manifest = File(
      p.join(root.path, 'package', 'Package.swift'),
    ).readAsStringSync();
    expect(manifest, contains('path: "Frameworks/Vision.xcframework"'));
    expect(manifest, contains('.iOS("15.5")'));
    expect(manifest, contains('path: "../pod-Session-Fetcher"'));
    expect(
      manifest,
      contains(
        '.product(name: "Session_Fetcher", package: "pod-Session-Fetcher")',
      ),
    );
  });

  test('AC-046-10 a legacy framework has no arm64 simulator slice', () {
    vendor('Vision', _fat([(_x64, _object(_x64, 7)), (_arm64, device)]));
    expect(
      () => convert(const {
        'vendored_frameworks': 'Frameworks/Vision.framework',
      }, simulator: true),
      throwsA(
        isA<PodNoSlice>().having(
          (error) => '$error',
          'text',
          allOf(contains('x86_64'), contains('needs ios-arm64-simulator')),
        ),
      ),
    );
  });

  test('AC-046-24 vendored .a libraries are named, not dropped', () {
    vendor('Vision', device);
    expect(
      () => convert(const {
        'vendored_frameworks': 'Frameworks/Vision.framework',
        'vendored_libraries': 'libVision.a',
      }),
      throwsA(
        isA<UnsupportedError>().having(
          (error) => '$error',
          'text',
          contains('libVision.a'),
        ),
      ),
    );
  });
}
