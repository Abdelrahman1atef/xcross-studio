import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/src/shared/pods/pod_settings_converter.dart';

/// Generates Package.swift for C, Objective-C, and Objective-C++ source pods (§8.3, §8.4, T305).
///
/// C-family targets are rooted at the package (`path: "."`) with an explicit
/// `sources` folder, because SwiftPM requires `publicHeadersPath` to be inside
/// the target and the public tree is `Headers/Public` (plan §8.5 item 6).
/// SwiftPM then gives every dependent `-I Headers/Public`, so consumers need no
/// injected flags. Checked with `swift package describe` (Swift 6.4.2).
@internal
final class PodSourcePackage {
  const PodSourcePackage({
    required this.directoryFactory,
    required this.fileFactory,
  });

  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;

  static const publicHeaders = 'Headers/Public';

  /// Vendored xcframeworks of a pod that also has sources.
  static const frameworksFolder = 'Frameworks';

  /// The non-ARC target's own (empty) public headers folder.
  static String noArcIncludePath(String target) => 'Sources/$target/include';

  /// The `.package` and `.product` lines for converted pod dependencies.
  static ({List<String> packages, List<String> products}) podDependencies(
    List<String> dependencies,
    Map<String, String> dependencyModules, {
    List<String> binaries = const [],
  }) => (
    packages: [
      for (final dep in dependencies)
        '.package(name: "pod-$dep", path: "../pod-$dep")',
    ],
    products: [
      for (final name in binaries) '"$name"',
      for (final dep in dependencies)
        '.product(name: "${dependencyModules[dep] ?? dep}", package: "pod-$dep")',
    ],
  );

  /// The `.binaryTarget` lines of the vendored frameworks staged under
  /// [frameworksFolder].
  static List<String> binaryTargets(List<String> binaries) => [
    for (final name in binaries)
      '        .binaryTarget(name: "$name", '
          'path: "$frameworksFolder/$name.xcframework"),',
  ];

  /// One C-family `.target(…)` block.
  ///
  /// [module] names the pod's private header folder; [dependencies] are
  /// ready-made entries (`"Target"` or `.product(…)`).
  static String cTarget({
    required String name,
    required String module,
    required List<String> sources,
    PodTargetSettings settings = const PodTargetSettings(),
    List<String> dependencies = const [],
    List<String> exclude = const [],
    List<String> extraCFlags = const [],
    String? publicHeadersPath = publicHeaders,
    bool hasCxx = false,
    bool linker = true,
  }) {
    final buffer = StringBuffer()
      ..writeln('        .target(')
      ..writeln('            name: "$name",');
    if (dependencies.isNotEmpty) {
      buffer.writeln('            dependencies: [');
      for (final dependency in dependencies) {
        buffer.writeln('                $dependency,');
      }
      buffer.writeln('            ],');
    }
    buffer.writeln('            path: ".",');
    if (exclude.isNotEmpty) {
      buffer.writeln(
        '            exclude: [${exclude.map((e) => '"$e"').join(', ')}],',
      );
    }
    buffer.writeln(
      '            sources: [${sources.map((s) => '"$s"').join(', ')}],',
    );
    if (publicHeadersPath != null) {
      buffer.writeln('            publicHeadersPath: "$publicHeadersPath",');
    }

    final cSettings = <String>[
      // `-DCOCOAPODS`, which is COCOAPODS=1 as CocoaPods sets it.
      '.define("COCOAPODS")',
      '.unsafeFlags(["-USWIFT_PACKAGE"])',
      // The pod's own targets see every header (plan §8.5 items 3 and 4).
      '.headerSearchPath("Headers/Private")',
      '.headerSearchPath("Headers/Private/$module")',
      '.headerSearchPath("$publicHeaders/$module")',
    ];
    for (final def in settings.defines.entries) {
      if (def.key == 'COCOAPODS') continue;
      cSettings.add(
        def.value != null && def.value!.isNotEmpty
            ? '.define("${def.key}", to: "${_escape(def.value!)}")'
            : '.define("${def.key}")',
      );
    }
    for (final path in settings.headerSearchPaths) {
      cSettings.add('.headerSearchPath("$path")');
    }
    final cFlags = [...settings.cFlags, ...extraCFlags];
    if (cFlags.isNotEmpty) {
      cSettings.add('.unsafeFlags(${_list(cFlags)})');
    }
    buffer.writeln('            cSettings: [');
    for (final line in cSettings) {
      buffer.writeln('                $line,');
    }
    buffer.writeln('            ],');

    final cxxFlags = [...settings.cxxFlags, ...extraCFlags];
    if (hasCxx && cxxFlags.isNotEmpty) {
      buffer
        ..writeln('            cxxSettings: [')
        ..writeln('                .unsafeFlags(${_list(cxxFlags)}),')
        ..writeln('            ],');
    }

    final linkerLines = <String>[
      if (linker) ...[
        for (final fw in settings.linkedFrameworks) '.linkedFramework("$fw")',
        for (final lib in settings.linkedLibraries) '.linkedLibrary("$lib")',
        // The Swift driver links: every raw flag goes to the linker itself.
        if (settings.linkerFlags.isNotEmpty)
          '.unsafeFlags(${_list([
            for (final flag in settings.linkerFlags) ...['-Xlinker', flag],
          ])})',
      ],
    ];
    if (linkerLines.isNotEmpty) {
      buffer.writeln('            linkerSettings: [');
      for (final line in linkerLines) {
        buffer.writeln('                $line,');
      }
      buffer.writeln('            ],');
    }
    buffer.writeln('        ),');
    return buffer.toString();
  }

  /// A whole manifest from target blocks.
  static String manifest({
    required String pod,
    required String product,
    required String iosDeploymentTarget,
    required List<String> targets,
    List<String> packages = const [],
    String? cLanguageStandard,
    String? cxxLanguageStandard,
    bool hasCxx = false,
    String? swiftHalf,
    List<String> binaries = const [],
  }) {
    final buffer = StringBuffer()
      ..writeln('// swift-tools-version: 5.9')
      ..writeln('// xcross: pod-converter v1')
      ..writeln('import PackageDescription')
      ..writeln()
      ..writeln('let package = Package(')
      ..writeln('    name: "pod-$pod",')
      ..writeln('    platforms: [.iOS("$iosDeploymentTarget")],')
      ..writeln('    products: [')
      // The product is named after the module, as binary pod packages and
      // plugin drafts expect: `.product(name: "<Module>", package: "pod-<Pod>")`.
      // A dependent waits only for the targets a product names. Left out, the
      // Swift half's generated header may not exist yet when another pod
      // imports it (BraintreeDropIn, 2026-12-22).
      ..writeln(
        '        .library(name: "$product", targets: '
        '[${[product, ?swiftHalf, ...binaries].map((t) => '"$t"').join(', ')}]),',
      )
      ..writeln('    ],');
    if (packages.isNotEmpty) {
      buffer.writeln('    dependencies: [');
      for (final package in packages) {
        buffer.writeln('        $package,');
      }
      buffer.writeln('    ],');
    }
    buffer.writeln('    targets: [');
    targets.forEach(buffer.write);
    binaryTargets(binaries).forEach(buffer.writeln);
    buffer.write('    ]');
    if (cLanguageStandard != null) {
      buffer.write(',\n    cLanguageStandard: .$cLanguageStandard');
    }
    if (cxxLanguageStandard != null || hasCxx) {
      // CocoaPods' project default is gnu++14 (plan §8.3).
      buffer.write(
        ',\n    cxxLanguageStandard: .${cxxLanguageStandard ?? 'gnucxx14'}',
      );
    }
    buffer.writeln('\n)');
    return buffer.toString();
  }

  /// Generates the `Package.swift` content for an Objective-C / Objective-C++ source pod.
  ///
  /// With [noArcTarget], sources under `Sources/<noArcTarget>` build without
  /// ARC and the module target depends on them (plan §8.3).
  String generateManifest({
    required String pod,
    required String module,
    required String iosDeploymentTarget,
    PodTargetSettings settings = const PodTargetSettings(),
    List<String> dependencies = const [],
    Map<String, String> dependencyModules = const {},
    String publicHeadersPath = publicHeaders,
    bool isStaticFramework = false,
    bool hasCxx = false,
    String? noArcTarget,
    List<String> extraCFlags = const [],
    List<String> exclude = const [],
    List<String> binaries = const [],
  }) {
    final deps = podDependencies(
      dependencies,
      dependencyModules,
      binaries: binaries,
    );
    return manifest(
      pod: pod,
      product: module,
      iosDeploymentTarget: iosDeploymentTarget,
      packages: deps.packages,
      binaries: binaries,
      cLanguageStandard: settings.cLanguageStandard,
      cxxLanguageStandard: settings.cxxLanguageStandard,
      hasCxx: hasCxx,
      targets: [
        if (noArcTarget != null)
          cTarget(
            name: noArcTarget,
            module: module,
            sources: ['Sources/$noArcTarget'],
            settings: settings,
            dependencies: deps.products,
            extraCFlags: [...extraCFlags, '-fno-objc-arc'],
            // Only the module target exports the header tree and module map.
            // SwiftPM needs the folder to exist: [generate] creates it empty.
            publicHeadersPath: noArcIncludePath(noArcTarget),
            exclude: exclude,
            hasCxx: hasCxx,
            linker: false,
          ),
        cTarget(
          name: module,
          module: module,
          sources: ['Sources/$module'],
          settings: settings,
          dependencies: [
            if (noArcTarget != null) '"$noArcTarget"',
            ...deps.products,
          ],
          exclude: [
            if (noArcTarget != null) 'Sources/$noArcTarget',
            ...exclude,
          ],
          extraCFlags: extraCFlags,
          publicHeadersPath: publicHeadersPath,
          hasCxx: hasCxx,
        ),
      ],
    );
  }

  /// Writes `Package.swift` for the source pod.
  File generate({
    required Directory packageDir,
    required String pod,
    required String module,
    required String iosDeploymentTarget,
    PodTargetSettings settings = const PodTargetSettings(),
    List<String> dependencies = const [],
    Map<String, String> dependencyModules = const {},
    String publicHeadersPath = publicHeaders,
    bool isStaticFramework = false,
    bool hasCxx = false,
    String? noArcTarget,
    List<String> extraCFlags = const [],
    List<String> exclude = const [],
    List<String> binaries = const [],
  }) {
    final manifestText = generateManifest(
      pod: pod,
      module: module,
      iosDeploymentTarget: iosDeploymentTarget,
      settings: settings,
      dependencies: dependencies,
      dependencyModules: dependencyModules,
      publicHeadersPath: publicHeadersPath,
      isStaticFramework: isStaticFramework,
      hasCxx: hasCxx,
      noArcTarget: noArcTarget,
      extraCFlags: extraCFlags,
      exclude: exclude,
      binaries: binaries,
    );

    if (noArcTarget != null) {
      directoryFactory(
        p.join(packageDir.path, noArcIncludePath(noArcTarget)),
      ).createSync(recursive: true);
    }
    final manifestFile = fileFactory(p.join(packageDir.path, 'Package.swift'));
    manifestFile.parent.createSync(recursive: true);
    manifestFile.writeAsStringSync(manifestText);
    return manifestFile;
  }

  static String _list(List<String> values) =>
      '[${values.map((value) => '"${_escape(value)}"').join(', ')}]';

  static String _escape(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
}
