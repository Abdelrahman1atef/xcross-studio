import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:meta/meta.dart';
import 'package:studio_ext/shared/pods/pod_report.dart'; // studio: 046
import 'package:xcross/src/shared/diagnostics/xcross_diagnostics.dart'; // studio: 002
import 'package:xcross/src/shared/flutter/build/dart_plugin_registrant.dart';
import 'package:xcross/src/shared/flutter/build/flutter_aot_snapshotter.dart';
import 'package:xcross/src/shared/flutter/build/flutter_debug_bundler.dart';
import 'package:xcross/src/shared/flutter/build/internal/swiftpm_workspace.dart';
import 'package:xcross/src/shared/flutter/build/ios_deployment_target.dart';
import 'package:xcross/src/shared/flutter/build/ios_native_assets.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugin_package.dart';
import 'package:xcross/src/shared/flutter/build/ios_plugins.dart';
import 'package:xcross/src/shared/flutter/build/plugin_auto_draft.dart'; // studio: 025
import 'package:xcross/src/shared/flutter/build/plugin_overrides.dart'; // studio: 006
import 'package:xcross/src/shared/flutter/build/pod_package_build.dart'; // studio: 046
import 'package:xcross/src/shared/flutter/errors.dart';
import 'package:xcross/src/shared/flutter/flutter_assets_compiler.dart';
import 'package:xcross/src/shared/flutter/flutter_build_runtime.dart';
import 'package:xcross/src/shared/flutter/flutter_build_steps.dart';
import 'package:xcross/src/shared/flutter/flutter_kernel_compiler.dart';
import 'package:xcross/src/shared/flutter/models/flutter/flutter_build_options.dart';

@internal
final class FlutterArtifactCompiler<T extends PlatformHostInterface>
    implements FlutterCompileStep<T> {
  FlutterArtifactCompiler(this.context);
  final FlutterBuildContext<T> context;
  FlutterBuildRuntime<T> get runtime => context.runtime;
  String get projectRoot => context.projectRoot;
  FlutterBuildOptions get options => context.options;
  bool get swiftPmArtifactJunctionCapability =>
      context.request.swiftPmArtifactJunctionCapability;
  bool get packageLocalArtifactJunctionCapability =>
      context.request.packageLocalArtifactJunctionCapability;
  ArtifactJunctionCapabilityResolver? get artifactJunctionCapabilityResolver =>
      context.request.artifactJunctionCapabilityResolver;
  String _buildDirectory(String name) =>
      runtime.policy.buildDirectory(projectRoot, name);
  @override
  @override
  Future<FlutterCompiledArtifacts> compile() async {
    await _draftPlugins();
    final flutterRoot = context.flutterRoot;
    final deploymentTarget = context.deploymentTarget;
    final appFramework = await _buildAppFramework(
      flutterRoot,
      deploymentTarget: deploymentTarget,
    );
    final nativeAssets = await runtime.runner.log.logStep(
      'Building native assets',
      () => IosNativeAssetsBuilder(
        nativeAssetFrameworks: runtime.nativeAssetFrameworks,
        hooks: runtime.nativeAssetHooks,
        runner: runtime.runner,
        tools: runtime.nativeTools,
        engineCache: runtime.engineCache(flutterRoot, mode: options.buildMode),
        renderer: runtime.toolShimRenderer,
        projectRoot: projectRoot,
        flutterRoot: flutterRoot,
        deploymentTarget: deploymentTarget,
        entrypoint: options.target,
        dartDefines: context.dartDefines,
        debugSymbols: runtime.debugSymbols,
      ).build(),
    );
    runtime.notices.copy(
      sourceFlutterAssetsDirectory: runtime.host.paths.context.dirname(
        nativeAssets.manifestPath,
      ),
      destinationFlutterAssetsDirectory: runtime.host.paths.context.join(
        appFramework,
        'flutter_assets',
      ),
    );
    await runtime.host.fileSystem
        .file(nativeAssets.manifestPath)
        .copy(
          runtime.host.fileSystem
              .file(
                runtime.host.paths.context.join(
                  appFramework,
                  'flutter_assets',
                  'NativeAssetsManifest.json',
                ),
              )
              .path,
        );
    final pluginsBuild = await _buildPlugins(
      flutterRoot,
      deploymentTarget: deploymentTarget,
      verbose: runtime.runner.log.isVerbose,
    );
    return FlutterCompiledArtifacts(
      appFramework: appFramework,
      nativeAssets: nativeAssets,
      plugins: pluginsBuild,
    );
  }

  Future<String> _buildAppFramework(
    String flutterRoot, {
    required IosDeploymentTarget deploymentTarget,
  }) async {
    final assembleOut = _buildDirectory(
      options.buildMode.intermediatesDirectory,
    );
    final assembleDir = runtime.host.fileSystem.directory(assembleOut);
    if (assembleDir.existsSync()) await assembleDir.delete(recursive: true);
    await assembleDir.create(recursive: true);

    final mode = options.buildMode;
    final snapshotter = aotSnapshotter();
    final debugBundle = await FlutterDebugBundler(
      runtime: runtime,
      assets: FlutterAssetsCompiler(
        paths: runtime.host.paths.context,
        fileSystem: runtime.host.fileSystem,
        projectRoot: projectRoot,
        flutterRoot: flutterRoot,
        flavor: options.flavor,
        warn: runtime.warnings.warn, // studio: 026
      ),
      kernel: FlutterKernelCompiler(
        runtime: runtime,
        registrant: DartPluginRegistrant(
          runtime.host.fileSystem,
          runtime.host.paths.context,
          onWarning: runtime.runner.log.logWarn,
        ),
        projectRoot: projectRoot,
        flutterRoot: flutterRoot,
        entrypoint: options.target,
        dartDefines: context.dartDefines,
        buildMode: mode,
      ),
      projectRoot: projectRoot,
      flutterRoot: flutterRoot,
      outputDir: assembleOut,
      deploymentTarget: deploymentTarget,
      entrypoint: options.target,
      treeShakeIcons: options.shakesIcons,
      snapshotter: snapshotter,
      splitDebugInfo: options.splitDebugInfo,
      obfuscate: options.obfuscate,
    ).build();
    return debugBundle;
  }

  /// Creates the AOT snapshotter from the engine the build uses, or `null`
  /// for debug builds.
  @visibleForTesting
  FlutterAotSnapshotterFactory<T>? aotSnapshotter() {
    final mode = options.buildMode.genSnapshotMode;
    if (mode == null) return null;
    final locate = runtime.aotCompilers;
    if (locate == null) {
      throw FlutterBuildError(
        '${options.buildMode.name} builds need the iOS AOT compiler, which '
        'this xcross host does not provide.',
      );
    }
    return (engineCache) async => FlutterAotSnapshotter(
      runtime: runtime,
      compiler: await locate(
        flutterRoot: engineCache.flutterRoot,
        engineDirectory: engineCache.engineDirectory,
        mode: mode,
      ),
      minimumOsVersion:
          engineCache.engineMinimumOsVersion ??
          FlutterAotSnapshotter.fallbackMinimumOsVersion,
    );
  }

  /// Plugins [_draftPlugins] could not draft and has warned about.
  Set<String> _undraftable = const {};
  List<IosPlugin>? _discoveredPlugins;
  PodPackageBuild? _podPackageBuild;

  bool get _distribution =>
      options.forDistribution ||
      runtime.host.environment.values['XCROSS_PLUGIN_BUILD'] == 'distribution';

  PluginOverrideLocator get _overrideLocator => PluginOverrideLocator(
    fileSystem: runtime.host.fileSystem,
    paths: runtime.host.paths.context,
    projectRoot: projectRoot,
    environment: runtime.host.environment.values,
  );

  // studio: 025 — first, so a plugin that will be left out is said in seconds.
  Future<void> _draftPlugins() async {
    final plugins = await PluginDiscovery(
      runtime.host.fileSystem,
    ).discover(projectRoot);
    _discoveredPlugins = plugins;
    final provider = runtime.podPackageProvider;
    final reported = <String>{};
    if (provider != null) {
      final pods = _podPackageBuild = await provider.prepare(
        projectRoot: projectRoot,
        plugins: plugins,
        deploymentTarget: context.deploymentTarget,
        distribution: _distribution,
      );
      // studio: 046 — plan §12.1: one clear four-part warning per left-out
      // plugin, and every build writes the report `release check` and
      // `xcross pods report` read.
      for (final note in pods?.warnings ?? const <String>[]) {
        runtime.warnings.warn(
          XcrossCodes.podLockStale,
          subject: note,
          message: note.replaceFirst('pod.lock_stale: ', ''),
        );
      }
      final reports = pods?.reports ?? const <PodReport>[];
      for (final report in reports) {
        reported.add(report.plugin);
        runtime.warnings.warn(
          XcrossCodes.buildPodUnsupported,
          subject: '${report.plugin}/${report.pod}',
          message: report.formatWarning(),
        );
      }
      const PodsReportFile().save(
        runtime.host.fileSystem.file(
          runtime.host.paths.context.join(
            projectRoot,
            PodsReportFile.defaultRelativePath,
          ),
        ),
        reports,
      );
    }
    _undraftable =
        PluginAutoDraft(
          fileSystem: runtime.host.fileSystem,
          paths: runtime.host.paths.context,
          projectRoot: projectRoot,
          locator: _overrideLocator,
          warnings: runtime.warnings,
          environment: runtime.host.environment.values,
        ).draftMissing(
          plugins,
          convertedPods: _podPackageBuild?.modules ?? const {},
          reported: reported,
        );
  }

  /// Discover the project's iOS plugins and build the aggregate Swift
  /// Package Manager plugins library, if any exist.
  ///
  /// Returns the built dylibs, or null when there's nothing to build — no
  /// plugins at all, or only CocoaPods-only ones xcross doesn't support (a
  /// warning is logged for those; matching Flutter's own tool, this doesn't
  /// fail the build).
  Future<GeneratedPluginsBuildResult?> _buildPlugins(
    String flutterRoot, {
    required IosDeploymentTarget deploymentTarget,
    required bool verbose,
  }) async {
    // studio: 025 — the environment switch is for an app signed for
    // distribution outside xcross.
    final distribution = _distribution;
    final workspace = SwiftPmWorkspace.forProject(
      projectRoot,
      policy: runtime.policy,
      distribution: distribution,
    );
    // studio: 006 — plugins with an xcross_overrides/ folder are re-rooted at
    // a staged copy that carries the user's Package.swift.
    final plugins =
        PluginOverrides(
          locator: _overrideLocator,
          warnings: runtime.warnings,
        ).apply(
          _discoveredPlugins ??
              await PluginDiscovery(
                runtime.host.fileSystem,
              ).discover(projectRoot),
          stagingRoot: runtime.host.paths.context.join(
            workspace.root,
            'overrides',
          ),
        );
    final spmPlugins = <IosPlugin>[];
    for (final plugin in plugins) {
      final dir = plugin.platformDirectoryName;
      if (plugin.usesSwiftPackageManager) {
        spmPlugins.add(plugin);
      } else if (_undraftable.contains(plugin.name)) {
        continue;
      } else if (plugin.usesCocoaPods) {
        // studio: 002 — coded, deduplicated warning with a fix hint.
        runtime.warnings.warn(
          XcrossCodes.buildPodspecOnlyPlugin,
          subject: plugin.name,
          message:
              'Plugin "${plugin.name}" only ships a CocoaPods podspec '
              '(no $dir/${plugin.name}/Package.swift); its native iOS code '
              'will not be included. xcross only supports Swift Package '
              'Manager plugins.',
        );
      } else if (plugin.declaresNativeIosCode) {
        // The plugin's pubspec claims a native iOS pluginClass, but neither a
        // Package.swift nor a podspec turned up where they were looked for.
        // Staying silent here is what made a dropped plugin present as a black
        // screen: the app launches, then the first method channel call to the
        // missing implementation never returns.
        runtime.warnings.warn(
          XcrossCodes.buildPluginManifestMissing, // studio: 002
          subject: plugin.name,
          message:
              'Plugin "${plugin.name}" declares native iOS code but no '
              '$dir/${plugin.name}/Package.swift or '
              '$dir/${plugin.name}.podspec was found under '
              '${plugin.packageRoot}; its plugin channels will not respond '
              'at runtime.',
        );
      }
    }
    if (spmPlugins.isEmpty) return null;

    final engine = runtime.engineCache(flutterRoot, mode: options.buildMode);
    final xcframework = engine.flutterXcframework;
    final capabilities =
        await artifactJunctionCapabilityResolver?.call() ??
        (
          swiftPmArtifact: swiftPmArtifactJunctionCapability,
          packageLocalArtifact: packageLocalArtifactJunctionCapability,
        );

    Future<GeneratedPluginsBuildResult?> build(
      List<IosPlugin> plugins,
      Map<String, String> podPackages,
      String? podGraphFingerprint,
    ) => runtime.plugins.build(
      projectRoot: projectRoot,
      workspace: workspace,
      plugins: plugins,
      flutterXcframework: xcframework,
      deploymentTarget: deploymentTarget,
      verbose: verbose,
      swiftPmArtifactJunctionCapability: capabilities.swiftPmArtifact,
      packageLocalArtifactJunctionCapability: capabilities.packageLocalArtifact,
      distribution: distribution,
      flutterEngineRevision: engine.engineHash,
      podPackages: podPackages,
      podGraphFingerprint: podGraphFingerprint,
    );

    var podPackages = _podPackageBuild?.packages ?? const <String, String>{};
    GeneratedPluginsBuildResult? builtPlugins;
    try {
      builtPlugins = await build(
        spmPlugins,
        podPackages,
        _podPackageBuild?.fingerprint,
      );
    } on Object catch (error) {
      // studio: 046 — plan §3.5: a converted pod that does not compile is
      // left out and the build runs once more; never in distribution builds.
      final pod = PodBuildFallback.failedPod('$error', podPackages);
      if (pod == null) rethrow;
      final firstError = PodBuildFallback.firstError('$error');
      final stop = PodBuildFallback.strictStop(
        pod,
        firstError,
        distribution: distribution,
      );
      if (stop != null) throw stop;
      final excludedPods = PodBuildFallback.podsNeeding(pod, podPackages, (
        path,
      ) {
        final manifest = runtime.host.fileSystem.file(
          runtime.host.paths.context.join(path, 'Package.swift'),
        );
        return manifest.existsSync() ? manifest.readAsStringSync() : null;
      });
      final excludedPlugins = {
        for (final plugin in spmPlugins)
          if (_manifestUsesAny(plugin, excludedPods)) plugin.name,
      };
      _reportCompileFailure(pod, firstError, excludedPlugins);
      podPackages = {
        for (final entry in podPackages.entries)
          if (!excludedPods.contains(entry.key)) entry.key: entry.value,
      };
      final remaining = [
        for (final plugin in spmPlugins)
          if (!excludedPlugins.contains(plugin.name)) plugin,
      ];
      if (remaining.isEmpty) return null;
      builtPlugins = await build(
        remaining,
        podPackages,
        '${_podPackageBuild?.fingerprint}|without:${(excludedPods.toList()..sort()).join(',')}',
      );
    }
    // studio: 046 — plan §8.7: converted pods' resources go into the app.
    return builtPlugins?.withResources([
      for (final package in podPackages.values)
        if (runtime.host.fileSystem
            .directory(runtime.host.paths.context.join(package, 'Resources'))
            .existsSync())
          runtime.host.paths.context.join(package, 'Resources'),
    ]);
  }

  bool _manifestUsesAny(IosPlugin plugin, Set<String> pods) {
    final manifest = runtime.host.fileSystem.file(plugin.swiftPackageManifest);
    return manifest.existsSync() &&
        PodBuildFallback.usesAny(manifest.readAsStringSync(), pods);
  }

  void _reportCompileFailure(
    String pod,
    String firstError,
    Set<String> plugins,
  ) {
    final file = runtime.host.fileSystem.file(
      runtime.host.paths.context.join(
        projectRoot,
        PodsReportFile.defaultRelativePath,
      ),
    );
    const reportFile = PodsReportFile();
    final reports = [
      for (final report in reportFile.load(file))
        if (report.pod != pod) report,
      for (final plugin in plugins.toList()..sort())
        PodReport(
          code: 'pod.compile_failed',
          reason: 'compile_failed',
          plugin: plugin,
          pod: pod,
          requiredBy: [plugin, pod],
          detail: firstError,
          mode: 'debug',
        ),
    ];
    reportFile.save(file, reports);
    for (final report in reports.where((report) => report.pod == pod)) {
      runtime.warnings.warn(
        XcrossCodes.podCompileFailed,
        subject: '${report.plugin}/$pod',
        message: report.formatWarning(),
      );
    }
  }
}
