import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart';
import 'package:studio_ext/src/shared/pods/pod_arc_splitter.dart';
import 'package:studio_ext/src/shared/pods/pod_consumer.dart';
import 'package:studio_ext/src/shared/pods/pod_file_selector.dart';
import 'package:studio_ext/src/shared/pods/pod_mixed_splitter.dart';
import 'package:studio_ext/src/shared/pods/pod_patcher.dart';
import 'package:studio_ext/src/shared/pods/pod_prefix_header.dart';
import 'package:studio_ext/src/shared/pods/pod_resources.dart';
import 'package:studio_ext/src/shared/pods/pod_settings_converter.dart';
import 'package:studio_ext/src/shared/pods/pod_source_layout.dart';
import 'package:studio_ext/src/shared/pods/pod_source_package.dart';
import 'package:studio_ext/src/shared/pods/pod_swift_package.dart';
import 'package:studio_ext/src/shared/pods/pod_xcconfig.dart';

/// Compiles `.xcassets` folders into one `Assets.car` for an iOS target;
/// `issues` names every asset it had to leave out.
typedef PodCatalogCompiler =
    ({Uint8List car, List<String> issues}) Function(
      List<String> catalogs,
      String iosDeploymentTarget,
    );

/// Turns a downloaded source tree into a local Swift package (plan §7, §8).
///
/// Handles Objective-C/C/C++, Swift and mixed pods: header trees, build
/// settings, the prefix header, the non-ARC split, `SWIFT_PACKAGE` patches and
/// resources. Every patch, staged resource and ignored setting is listed in
/// `xcross-pod.json`. Binary pods use their own generator and are rejected
/// here so callers cannot accidentally emit an incomplete source package.
final class PodSourceMaterializer {
  const PodSourceMaterializer({
    required this.directoryFactory,
    required this.fileFactory,
    required this.linkFactory,
    this.compileCatalogs,
  });

  /// Converted resources the engine copies into the app (plan §8.7).
  static const resourcesFolder = 'Resources';
  static const metadataFile = 'xcross-pod.json';

  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;
  final Link Function(String) linkFactory;

  /// Compiles image catalogs; `null` reports them as `uncompiled_resource`.
  final PodCatalogCompiler? compileCatalogs;

  /// [vendoredFrameworks] names the pod's own binaries, already staged under
  /// [PodSourcePackage.frameworksFolder] of [destination].
  String materialize({
    required String pod,
    required String version,
    required String kind,
    required Map<String, Object?> spec,
    required Set<String> selectedSubspecs,
    required String iosDeploymentTarget,
    required Directory source,
    required Directory destination,
    List<String> dependencies = const [],
    Map<String, String> dependencyModules = const {},
    bool distribution = false,
    bool simulator = false,
    List<String> vendoredFrameworks = const [],
  }) {
    if (kind != 'objc' && kind != 'swift' && kind != 'mixed') {
      throw UnsupportedError(
        'Source materializer does not support $kind pods.',
      );
    }
    final consumer = const PodConsumer().build(
      spec,
      selected: selectedSubspecs.isEmpty ? null : selectedSubspecs.toList(),
    );
    final attributes = consumer.attributes;
    final allFiles = <String, File>{};
    for (final entity in source.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = p
          .relative(entity.path, from: source.path)
          .replaceAll(r'\', '/');
      allFiles[relative] = entity;
    }
    final PodFileSelection selection;
    try {
      selection = const PodFileSelector().selectFiles(
        allRelativePaths: allFiles.keys,
        sourceFilesPatterns: _strings(attributes['source_files']),
        publicHeadersPatterns: _strings(attributes['public_header_files']),
        privateHeadersPatterns: _strings(attributes['private_header_files']),
        preservePathsPatterns: _strings(attributes['preserve_paths']),
        excludeFilesPatterns: _strings(attributes['exclude_files']),
      );
    } on PodFileSelectionException catch (error) {
      throw PodConversionUnsupported('conversion_failed', error.message);
    }
    final module =
        (attributes['module_name'] ?? spec['module_name'])?.toString() ??
        PodSourceLayout.c99Identifier(pod);
    final context = PodBuildContext(
      simulator: simulator,
      distribution: distribution,
    );
    final settings = _settings(
      pod: pod,
      module: module,
      attributes: attributes,
      context: context,
    );
    final deps = PodSourcePackage.podDependencies(
      dependencies,
      dependencyModules,
      binaries: vendoredFrameworks,
    );
    final resources = _stageResources(
      pod: pod,
      attributes: attributes,
      allFiles: allFiles,
      destination: destination,
      iosDeploymentTarget: iosDeploymentTarget,
    );
    final languageMode = PodSwiftPackage.resolveLanguageMode([
      ..._strings(attributes['swift_versions'] ?? spec['swift_versions']),
      ..._strings(attributes['swift_version'] ?? spec['swift_version']),
    ]);

    final swiftFiles =
        selection.sources.where((path) => path.endsWith('.swift')).toList()
          ..sort();
    final nativeFiles =
        selection.sources.where((path) => !path.endsWith('.swift')).toList()
          ..sort();
    final staged = <String>[];

    switch (kind) {
      case 'swift':
        for (final relative in swiftFiles) {
          staged.add(_copy(allFiles[relative]!, destination, module, relative));
        }
        PodSwiftPackage(
          directoryFactory: directoryFactory,
          fileFactory: fileFactory,
        ).generate(
          packageDir: destination,
          pod: pod,
          module: module,
          iosDeploymentTarget: iosDeploymentTarget,
          languageMode: languageMode,
          dependencies: dependencies,
          dependencyModules: dependencyModules,
          linkedFrameworks: settings.linkedFrameworks,
          linkedLibraries: settings.linkedLibraries,
          defines: settings.swiftDefines.keys.toList(),
          binaries: vendoredFrameworks,
        );
      case 'mixed':
        staged.addAll(
          _materializeMixed(
            pod: pod,
            version: version,
            module: module,
            attributes: attributes,
            selection: selection,
            allFiles: allFiles,
            swiftFiles: swiftFiles,
            nativeFiles: nativeFiles,
            settings: settings,
            languageMode: languageMode,
            iosDeploymentTarget: iosDeploymentTarget,
            destination: destination,
            deps: deps,
            binaries: vendoredFrameworks,
          ),
        );
      default:
        // `requires_arc` may be globs; the splitter matches exact paths.
        final arc = attributes['requires_arc'];
        final split = const PodArcSplitter().splitTargets(
          moduleName: module,
          sources: nativeFiles,
          requiresArc: arc == null || arc is bool
              ? arc
              : _matchingFiles(nativeFiles, _strings(arc)).toList(),
        );
        final noArc = split.length > 1 ? split.first : null;
        final wholeNoArc = split.length == 1 && !split.single.isArc;
        _layOutObjc(
          pod: pod,
          version: version,
          target: module,
          attributes: attributes,
          selection: selection,
          allFiles: allFiles,
          sources: {
            for (final relative in nativeFiles) relative: allFiles[relative]!,
          },
          destination: destination,
        );
        if (noArc != null) {
          // Plan §8.3: non-ARC files get their own target folder.
          for (final relative in noArc.sources) {
            final from = fileFactory(
              p.join(destination.path, 'Sources', module, relative),
            );
            final to = fileFactory(
              p.join(destination.path, 'Sources', noArc.name, relative),
            );
            to.parent.createSync(recursive: true);
            from.renameSync(to.path);
          }
        }
        final prefix = _prefixHeader(
          pod: pod,
          target: module,
          attributes: attributes,
          destination: destination,
        );
        staged.addAll([
          for (final relative in [...nativeFiles, ...selection.headers])
            p.posix.join(
              'Sources',
              noArc != null && noArc.sources.contains(relative)
                  ? noArc.name
                  : module,
              relative,
            ),
        ]);
        PodSourcePackage(
          directoryFactory: directoryFactory,
          fileFactory: fileFactory,
        ).generate(
          packageDir: destination,
          pod: pod,
          module: module,
          iosDeploymentTarget: iosDeploymentTarget,
          settings: _withHeaderSearchPaths(settings, prefix.searchPaths),
          dependencies: dependencies,
          dependencyModules: dependencyModules,
          hasCxx: _hasCxx(nativeFiles),
          noArcTarget: noArc?.name,
          extraCFlags: [...prefix.flags, if (wholeNoArc) '-fno-objc-arc'],
          exclude: [..._packageExclude(destination), ...prefix.exclude],
          binaries: vendoredFrameworks,
        );
    }

    // Plan §8.9: pods must take their CocoaPods branch, in Swift sources and
    // in the headers consumers compile with SWIFT_PACKAGE defined.
    const patcher = PodSwiftPackagePatcher();
    final patches = patcher.patchFiles(
      [
        for (final relative in staged)
          if (relative.endsWith('.swift') ||
              PodFileSelector.headerExtensions.contains(
                p.extension(relative).toLowerCase(),
              ))
            fileFactory(p.join(destination.path, relative)),
      ],
      baseDirectory: destination.path,
      headerDefines: _userDefines(attributes),
    );
    patcher.writePodMetadata(
      metadataFile: fileFactory(p.join(destination.path, metadataFile)),
      pod: pod,
      version: version,
      patches: patches,
      extra: {
        'kind': kind,
        'module': module,
        'subspecs': selectedSubspecs.toList()..sort(),
        'dependencies': dependencies,
        'resources': resources,
        'ignoredSettings': settings.ignoredSettings,
      },
    );
    return module;
  }

  /// Stages only the resources of a pod built another way (binary and
  /// aggregate pods; their privacy manifests ship in `resource_bundles`).
  /// Returns the staged paths, relative to [resourcesFolder].
  List<String> stageResourcesOf({
    required String pod,
    required Map<String, Object?> spec,
    required Set<String> selectedSubspecs,
    required Directory source,
    required Directory destination,
    required String iosDeploymentTarget,
  }) {
    final attributes = const PodConsumer()
        .build(
          spec,
          selected: selectedSubspecs.isEmpty ? null : selectedSubspecs.toList(),
        )
        .attributes;
    return _stageResources(
      pod: pod,
      attributes: attributes,
      allFiles: {
        for (final entity in source.listSync(
          recursive: true,
          followLinks: false,
        ))
          if (entity is File)
            p.relative(entity.path, from: source.path).replaceAll(r'\', '/'):
                entity,
      },
      destination: destination,
      iosDeploymentTarget: iosDeploymentTarget,
    );
  }

  /// Whether a public declaration in [swift] names an Objective-C type of
  /// [headers]: Swift refuses that for an internally imported header.
  static bool _exposesObjc(List<File> swift, List<File> headers) {
    String text(File file) =>
        utf8.decode(file.readAsBytesSync(), allowMalformed: true);
    final types = {
      for (final header in headers)
        for (final match in RegExp(
          r'(?:@interface|@protocol)\s+(\w+)|NS_(?:ENUM|OPTIONS)\([^,]*,\s*(\w+)'
          r'|\}\s*(\w+)\s*;|\btypedef\b[^;{]*?(\w+)\s*;',
        ).allMatches(text(header)))
          ?(match[1] ?? match[2] ?? match[3] ?? match[4]),
    };
    return swift.any(
      (file) => RegExp(r'\b(?:public|open)\b[^{}]*')
          .allMatches(text(file))
          .any(
            (declaration) => RegExp(r'\w+')
                .allMatches(declaration[0]!)
                .any((word) => types.contains(word[0])),
          ),
    );
  }

  /// The macros `user_target_xcconfig` gives everything that uses the pod.
  Map<String, String?> _userDefines(Map<String, Object?> attributes) {
    final settings = attributes['user_target_xcconfig'];
    if (settings is! Map) return const {};
    return {
      for (final match
          in RegExp(r'(?<!\S)([A-Za-z_]\w*)(?:=(\w+))?(?!\S)').allMatches(
            _strings(settings['GCC_PREPROCESSOR_DEFINITIONS']).join(' '),
          ))
        match.group(1)!: match.group(2),
    };
  }

  /// Build settings from `pod_target_xcconfig`, `xcconfig`, `compiler_flags`,
  /// `user_target_xcconfig`, `frameworks`, `libraries` and `weak_frameworks`
  /// (plan §8.4). Paths are relative to the package root, the C-family
  /// targets' path.
  PodTargetSettings _settings({
    required String pod,
    required String module,
    required Map<String, Object?> attributes,
    required PodBuildContext context,
  }) {
    Map<String, Object?> map(Object? value) => value is Map
        ? {for (final entry in value.entries) '${entry.key}': entry.value}
        : const {};
    final xcconfig = const PodXcconfig().parse(
      {
        ...map(attributes['xcconfig']),
        ...map(attributes['pod_target_xcconfig']),
      },
      context: context,
      pod: pod,
      podRoots: {pod: 'Sources/$module'},
      publicHeaders: PodSourcePackage.publicHeaders,
    );
    final converted = const PodSettingsConverter().convert(
      xcconfig: xcconfig,
      pod: pod,
      compilerFlags: _strings(attributes['compiler_flags']).join(' '),
      userTargetXcconfig: map(attributes['user_target_xcconfig']),
    );
    final weak = _strings(attributes['weak_frameworks']);
    return PodTargetSettings(
      defines: converted.defines,
      headerSearchPaths: [
        for (final path in converted.headerSearchPaths)
          if (!p.isAbsolute(path) && !path.startsWith('..')) path,
      ],
      cFlags: converted.cFlags,
      cxxFlags: converted.cxxFlags,
      cLanguageStandard: converted.cLanguageStandard,
      cxxLanguageStandard: converted.cxxLanguageStandard,
      swiftDefines: converted.swiftDefines,
      swiftFlags: converted.swiftFlags,
      linkedFrameworks: {
        ...converted.linkedFrameworks,
        ..._strings(attributes['frameworks']),
      }.toList(),
      linkedLibraries: {
        ...converted.linkedLibraries,
        ..._strings(attributes['libraries']),
      }.toList(),
      linkerFlags: [
        ...converted.linkerFlags,
        for (final framework in weak) ...['-weak_framework', framework],
      ],
      ignoredSettings: [
        ...converted.ignoredSettings,
        for (final path in converted.headerSearchPaths)
          if (p.isAbsolute(path) || path.startsWith('..'))
            'pod.setting_ignored: $pod header search path $path',
      ],
    );
  }

  static PodTargetSettings _withHeaderSearchPaths(
    PodTargetSettings settings,
    List<String> paths,
  ) => paths.isEmpty
      ? settings
      : PodTargetSettings(
          defines: settings.defines,
          headerSearchPaths: [...settings.headerSearchPaths, ...paths],
          cFlags: settings.cFlags,
          cxxFlags: settings.cxxFlags,
          cLanguageStandard: settings.cLanguageStandard,
          cxxLanguageStandard: settings.cxxLanguageStandard,
          swiftDefines: settings.swiftDefines,
          swiftFlags: settings.swiftFlags,
          linkedFrameworks: settings.linkedFrameworks,
          linkedLibraries: settings.linkedLibraries,
          linkerFlags: settings.linkerFlags,
          ignoredSettings: settings.ignoredSettings,
        );

  /// Plan §8.6: `<Pod>-prefix.pch` unless `prefix_header_file` is false. It is
  /// found through a header search path, so the manifest holds no machine
  /// path.
  ({List<String> flags, List<String> searchPaths, List<String> exclude})
  _prefixHeader({
    required String pod,
    required String target,
    required Map<String, Object?> attributes,
    required Directory destination,
  }) {
    final file = attributes['prefix_header_file'];
    if (file == false || file == 'false') {
      return (flags: const [], searchPaths: const [], exclude: const []);
    }
    final contents = [
      ..._strings(attributes['prefix_header_contents']),
      if (file is String && file.isNotEmpty && file != 'true')
        '#import "../$file"',
    ].join('\n');
    PodPrefixHeader(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
    ).resolveAndGenerate(
      packageDir: destination,
      pod: pod,
      moduleName: target,
      prefixHeaderContents: contents,
    );
    return (
      flags: ['-include', '$pod-prefix.pch'],
      searchPaths: ['Sources/$target/xcross'],
      // SwiftPM would compile a .pch in the sources folder as a source.
      exclude: ['Sources/$target/xcross/$pod-prefix.pch'],
    );
  }

  /// Plan §8.7: `resource_bundles` become `<Key>.bundle`, plain resources keep
  /// their name; both under [resourcesFolder] for the engine to copy into the
  /// app. Returns the staged paths, relative to that folder.
  List<String> _stageResources({
    required String pod,
    required Map<String, Object?> attributes,
    required Map<String, File> allFiles,
    required Directory destination,
    required String iosDeploymentTarget,
  }) {
    const selector = PodFileSelector();
    List<String> matching(List<String> patterns) => patterns.isEmpty
        ? const []
        : (selector
              .selectFiles(
                allRelativePaths: allFiles.keys,
                preservePathsPatterns: patterns,
              )
              .preservePaths
              .toList()
            ..sort());
    final bundles = <String, List<File>>{};
    final compiled = <String, Uint8List>{};
    final raw = attributes['resource_bundles'];
    if (raw is Map) {
      for (final entry in raw.entries) {
        final files = bundles['${entry.key}'] = <File>[];
        final catalogs = <String>{};
        for (final relative in matching(_strings(entry.value))) {
          final file = allFiles[relative]!;
          final inside = relative.toLowerCase().indexOf('.xcassets/');
          if (inside < 0) {
            files.add(file);
          } else {
            // The catalog folder itself, as the file system names it.
            final tail = relative.length - inside - '.xcassets'.length;
            catalogs.add(file.path.substring(0, file.path.length - tail));
          }
        }
        if (catalogs.isNotEmpty) {
          compiled['${entry.key}'] = _compileCatalogs(
            catalogs.toList()..sort(),
            iosDeploymentTarget,
          );
        }
      }
    }
    final plain = <File>[];
    final claimed = <String>{};
    final output = directoryFactory(p.join(destination.path, resourcesFolder));
    for (final relative in matching(_strings(attributes['resources']))) {
      if (relative.toLowerCase().contains('.xcassets/')) {
        // It would have to be merged into the app's own Assets.car.
        throw PodConversionUnsupported('uncompiled_resource', relative);
      }
      // A shipped `X.bundle` folder is kept whole, not flattened.
      final bundle = RegExp(r'(^|/)([^/]+\.bundle)/(.+)$').firstMatch(relative);
      if (bundle == null) {
        plain.add(allFiles[relative]!);
        continue;
      }
      final target = p.posix.join(bundle.group(2)!, bundle.group(3));
      if (!claimed.add(target)) {
        throw PodConversionUnsupported('resource_clash', target);
      }
      final file = fileFactory(p.join(output.path, target));
      file.parent.createSync(recursive: true);
      allFiles[relative]!.copySync(file.path);
    }
    if (bundles.isEmpty && plain.isEmpty && claimed.isEmpty) return const [];
    output.createSync(recursive: true);
    try {
      final staged =
          PodResources(
            directoryFactory: directoryFactory,
            fileFactory: fileFactory,
          ).stageResources(
            pod: pod,
            destination: output,
            resourceBundles: bundles,
            plainResources: plain,
            existingPaths: claimed,
          );
      for (final MapEntry(key: bundle, value: bytes) in compiled.entries) {
        fileFactory(
          p.join(output.path, '$bundle.bundle', 'Assets.car'),
        ).writeAsBytesSync(bytes);
      }
      return [
        for (final path in staged) path.replaceAll(r'\', '/'),
        for (final bundle in compiled.keys) '$bundle.bundle/Assets.car',
      ]..sort();
    } on PodUncompiledResource catch (error) {
      throw PodConversionUnsupported('uncompiled_resource', error.file);
    } on PodResourceClash catch (error) {
      throw PodConversionUnsupported('resource_clash', error.resourceName);
    }
  }

  /// Targets rooted at the package must not see the staged resources: SwiftPM
  /// would bundle them again, and refuses `.lproj` folders without a
  /// `defaultLocalization` (BraintreeDropIn 9.4.0, 2026-12-22). The vendored
  /// frameworks are targets of their own.
  List<String> _packageExclude(Directory destination) => [
    for (final folder in [resourcesFolder, PodSourcePackage.frameworksFolder])
      if (directoryFactory(p.join(destination.path, folder)).existsSync())
        folder,
  ];

  Uint8List _compileCatalogs(List<String> catalogs, String iosTarget) {
    final compile = compileCatalogs;
    if (compile == null) {
      throw PodConversionUnsupported(
        'uncompiled_resource',
        p.basename(catalogs.first),
      );
    }
    final result = compile(catalogs, iosTarget);
    // A silently missing image would only show up on the user's phone.
    if (result.issues.isNotEmpty) {
      throw PodConversionUnsupported(
        'uncompiled_resource',
        result.issues.take(5).join('; '),
      );
    }
    return result.car;
  }

  /// Lays out Objective-C/C sources and the public and private header trees
  /// for [target] (plan §7.1, §8.5).
  void _layOutObjc({
    required String pod,
    required String version,
    required String target,
    required Map<String, Object?> attributes,
    required PodFileSelection selection,
    required Map<String, File> allFiles,
    required Map<String, File> sources,
    required Directory destination,
  }) {
    // Plan §8.5 item 2: public = `public_header_files` (else every header),
    // private = the rest, so private headers never reach the public tree.
    final headers = selection.headers;
    final publicPatterns = _strings(attributes['public_header_files']);
    final publicHeaderSet = publicPatterns.isEmpty
        ? headers
        : _matchingFiles(headers, publicPatterns);
    final privateHeaderSet = headers.difference(publicHeaderSet);
    PodSourceLayout(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
      linkFactory: linkFactory,
    ).layOutPod(
      packageDir: destination,
      podName: pod,
      version: version,
      moduleName: target,
      sourceFiles: sources,
      publicHeaders: {
        for (final relative in publicHeaderSet) relative: allFiles[relative]!,
      },
      privateHeaders: {
        for (final relative in privateHeaderSet) relative: allFiles[relative]!,
      },
      headerDir: attributes['header_dir']?.toString(),
      headerMappingsDir: attributes['header_mappings_dir']?.toString(),
      // `module_map` names a file of the pod (or is false: no module).
      customModuleMap: switch (attributes['module_map']) {
        final String path when allFiles.containsKey(_normal(path)) =>
          allFiles[_normal(path)]!.readAsStringSync(),
        _ => null,
      },
      moduleMapDisabled:
          attributes['module_map'] == false ||
          attributes['module_map'] == 'false',
    );
  }

  /// Splits a mixed pod into an Objective-C and a Swift target (plan §8.8):
  /// Objective-C that imports `<Module>-Swift.h` becomes `<Module>` over
  /// `<Module>_swift`; otherwise Swift is `<Module>` re-exporting
  /// `<Module>ObjC`. Two-way use cannot be expressed in SwiftPM.
  ///
  /// Returns the staged source and header paths, package-relative.
  List<String> _materializeMixed({
    required String pod,
    required String version,
    required String module,
    required Map<String, Object?> attributes,
    required PodFileSelection selection,
    required Map<String, File> allFiles,
    required List<String> swiftFiles,
    required List<String> nativeFiles,
    required PodTargetSettings settings,
    required PodSwiftLanguageMode languageMode,
    required String iosDeploymentTarget,
    required Directory destination,
    required ({List<String> packages, List<String> products}) deps,
    List<String> binaries = const [],
  }) {
    String text(String relative) => utf8.decode(
      allFiles[relative]!.readAsBytesSync(),
      allowMalformed: true,
    );
    final direction = PodMixedSplitter.detectDirection(
      module: module,
      objcSources: nativeFiles,
      swiftSources: swiftFiles,
      filesContent: {
        for (final relative in {
          ...nativeFiles,
          ...swiftFiles,
          ...selection.headers,
        })
          relative: text(relative),
      },
    );
    if (direction == PodMixedDirection.cyclic) {
      throw PodConversionUnsupported(
        'objc_uses_own_swift',
        'the Objective-C and Swift files of $pod use each other',
      );
    }
    final objcUsesSwift = direction == PodMixedDirection.objcUsesSwift;
    final objcTarget = objcUsesSwift ? module : '${module}ObjC';
    final swiftTarget = objcUsesSwift ? '${module}_swift' : module;

    _layOutObjc(
      pod: pod,
      version: version,
      target: objcTarget,
      attributes: attributes,
      selection: selection,
      allFiles: allFiles,
      sources: {
        for (final relative in nativeFiles) relative: allFiles[relative]!,
      },
      destination: destination,
    );
    if (objcUsesSwift) _publishSwiftHeader(module, swiftTarget, destination);
    final stagedSwift = [
      for (final relative in swiftFiles)
        _copy(allFiles[relative]!, destination, swiftTarget, relative),
    ];

    // Package-relative keys, so the splitter patches the staged copies.
    String staged(String target, String relative) =>
        p.posix.join('Sources', target, relative);
    final split =
        PodMixedSplitter(
          directoryFactory: directoryFactory,
          fileFactory: fileFactory,
        ).split(
          packageDir: destination,
          pod: pod,
          module: module,
          objcSources: [
            for (final path in nativeFiles) staged(objcTarget, path),
          ],
          swiftSources: stagedSwift,
          filesContent: {
            for (final path in [...nativeFiles, ...selection.headers])
              staged(objcTarget, path): text(path),
            for (final (index, path) in swiftFiles.indexed)
              stagedSwift[index]: text(path),
          },
        );
    final prefix = _prefixHeader(
      pod: pod,
      target: objcTarget,
      attributes: attributes,
      destination: destination,
    );

    // The Swift half reaches the pod's headers through a bridging header
    // (plan §8.8); swiftc takes it as an absolute path.
    String absolute(String relative) =>
        p.join(destination.path, relative).replaceAll(r'\', '/');
    final bridging = split.bridgingHeader;
    final swiftFlags = [
      if (bridging != null) ...[
        if (_exposesObjc(
          [for (final path in swiftFiles) allFiles[path]!],
          [for (final path in selection.headers) allFiles[path]!],
        ))
          '-import-objc-header'
        else
          // Targets that import the Swift half do not need the pod's private
          // headers then (flutter_braintree 4.0.0).
          '-internal-import-bridging-header',
        absolute('Sources/$swiftTarget/$bridging'),
        '-Xcc',
        '-I${absolute(PodSourcePackage.publicHeaders)}',
        // `<Module/Private.h>` too, as the Objective-C half has it
        // (Braintree 5.6.3, BTAPIHTTP.h).
        '-Xcc',
        '-I${absolute('Headers/Private')}',
        '-Xcc',
        '-I${absolute('Headers/Private/$objcTarget')}',
      ],
    ];
    final swiftDefines = {'COCOAPODS', ...settings.swiftDefines.keys};
    final swiftBlock = StringBuffer()
      ..writeln('        .target(')
      ..writeln('            name: "$swiftTarget",');
    final swiftDependencies = [
      if (!objcUsesSwift) '"$objcTarget"',
      ...deps.products,
    ];
    if (swiftDependencies.isNotEmpty) {
      swiftBlock.writeln('            dependencies: [');
      for (final dependency in swiftDependencies) {
        swiftBlock.writeln('                $dependency,');
      }
      swiftBlock.writeln('            ],');
    }
    swiftBlock.writeln('            path: "Sources/$swiftTarget",');
    if (bridging != null) {
      swiftBlock.writeln('            exclude: ["$bridging"],');
    }
    swiftBlock.writeln('            swiftSettings: [');
    for (final define in swiftDefines) {
      swiftBlock.writeln('                .define("$define"),');
    }
    if (swiftFlags.isNotEmpty) {
      swiftBlock.writeln(
        '                .unsafeFlags([${swiftFlags.map((f) => '"$f"').join(', ')}]),',
      );
    }
    swiftBlock
      ..writeln('            ]')
      ..writeln('        ),');

    final manifest =
        PodSourcePackage.manifest(
          pod: pod,
          product: module,
          iosDeploymentTarget: iosDeploymentTarget,
          packages: deps.packages,
          binaries: binaries,
          cLanguageStandard: settings.cLanguageStandard,
          cxxLanguageStandard: settings.cxxLanguageStandard,
          hasCxx: _hasCxx(nativeFiles),
          swiftHalf: objcUsesSwift ? swiftTarget : null,
          targets: [
            PodSourcePackage.cTarget(
              name: objcTarget,
              module: objcTarget,
              sources: ['Sources/$objcTarget'],
              settings: _withHeaderSearchPaths(settings, prefix.searchPaths),
              dependencies: [
                if (objcUsesSwift) '"$swiftTarget"',
                ...deps.products,
              ],
              exclude: [
                'Sources/$swiftTarget',
                ..._packageExclude(destination),
                ...prefix.exclude,
              ],
              extraCFlags: prefix.flags,
              hasCxx: _hasCxx(nativeFiles),
            ),
            swiftBlock.toString(),
          ],
        ).replaceFirst(
          '\n)',
          ',\n    swiftLanguageVersions: [${languageMode.code}]\n)',
        );
    final file = fileFactory(p.join(destination.path, 'Package.swift'));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(manifest);
    return [
      for (final path in [...nativeFiles, ...selection.headers])
        staged(objcTarget, path),
      ...stagedSwift,
    ];
  }

  /// Other pods import a mixed pod's Swift as `<Module/Module-Swift.h>`
  /// (BraintreeDropIn, 2026-12-22). SwiftPM writes no such header, so the pod
  /// carries one that imports its Swift target. The module map names it as
  /// textual: it is not part of the Objective-C module.
  void _publishSwiftHeader(
    String module,
    String swiftTarget,
    Directory destination,
  ) {
    final public = p.join(destination.path, PodSourcePackage.publicHeaders);
    final name = '$module/$module-Swift.h';
    fileFactory(p.join(public, name))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('@import $swiftTarget;\n');
    final map = fileFactory(p.join(public, 'module.modulemap'));
    if (!map.existsSync()) return;
    final text = map.readAsStringSync();
    final end = text.lastIndexOf('}');
    if (end < 0 || text.contains('$module-Swift.h')) return;
    map.writeAsStringSync(
      '${text.substring(0, end)}  textual header "$name"\n${text.substring(end)}',
    );
  }

  /// Copies [file] to `Sources/<target>/<relative>`; returns that path,
  /// package-relative.
  String _copy(
    File file,
    Directory destination,
    String target,
    String relative,
  ) {
    final staged = p.posix.join('Sources', target, relative);
    final output = fileFactory(p.join(destination.path, staged));
    output.parent.createSync(recursive: true);
    file.copySync(output.path);
    return staged;
  }

  static String _normal(String path) =>
      p.posix.normalize(path.replaceAll(r'\', '/'));

  /// The paths among [paths] that CocoaPods [patterns] select.
  static Set<String> _matchingFiles(
    Iterable<String> paths,
    List<String> patterns,
  ) => const PodFileSelector()
      .selectFiles(allRelativePaths: paths, preservePathsPatterns: patterns)
      .preservePaths;

  static bool _hasCxx(Iterable<String> files) => files.any(
    (path) =>
        path.endsWith('.mm') ||
        path.endsWith('.cc') ||
        path.endsWith('.cpp') ||
        path.endsWith('.cxx'),
  );

  List<String> _strings(Object? value) => switch (value) {
    final String string => [string],
    final List<Object?> values =>
      values.map((value) => value.toString()).toList(),
    _ => const [],
  };
}
