// studio: 032 — `xcross ios prepare`: makes a fresh Flutter iOS project ready
// to build here, the way `pod install` does on a Mac, and says what a build
// would leave out. xcross builds plugins with SwiftPM, so nothing here runs
// CocoaPods; the step is about the project being complete and the plugins
// being buildable, found out in seconds instead of after a long build.
import 'dart:convert';

import 'package:args/command_runner.dart';
import 'package:cli_kit/shared/errors/errors.dart';
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/permission_macros.dart';
import 'package:studio_ext/shared/plugins/plugin_command.dart';
import 'package:studio_ext/shared/plugins/plugin_status.dart';
import 'package:studio_ext/shared/pods/pod_conversion_coordinator.dart'; // studio: 046

/// How one step ended.
enum PrepareState {
  ok('ok'),
  warning('warning'),
  failed('failed');

  const PrepareState(this.wire);

  final String wire;
}

/// One step of the preparation.
@immutable
final class PrepareStep {
  const PrepareStep(this.id, this.title, this.state, this.detail, {this.hint});

  /// `project`, `dependencies`, `plugins` or `settings`.
  final String id;
  final String title;
  final PrepareState state;
  final String detail;

  /// What to do about a failure.
  final String? hint;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'state': state.wire,
    'detail': detail,
    'hint': hint,
  };
}

/// What a build will do with one plugin.
@immutable
final class PreparedPlugin {
  const PreparedPlugin({
    required this.name,
    required this.state,
    required this.detail,
    this.version,
    this.kind,
  });

  final String name;
  final String? version;

  /// `swiftpm`, `draft`, `hand_written`, `podspec_only` or `no_ios_code`.
  final String? kind;

  /// `ready`, `drafted`, `left_out` or `attention`.
  final String state;
  final String detail;

  bool get leftOut => state == 'left_out';

  Map<String, Object?> toJson() => {
    'name': name,
    'version': version,
    'kind': kind,
    'state': state,
    'detail': detail,
  };
}

/// The result of preparing a project.
@immutable
final class PrepareReport {
  const PrepareReport({
    required this.steps,
    this.plugins = const [],
    this.bundleId,
    this.deploymentTarget,
    this.permissionMacros = const {},
    this.strict = false,
  });

  final List<PrepareStep> steps;
  final List<PreparedPlugin> plugins;
  final String? bundleId;
  final String? deploymentTarget;

  /// The `PERMISSION_*` switches a build gives permission_handler_apple.
  final Map<String, String> permissionMacros;
  final bool strict;

  List<PreparedPlugin> get leftOut => [
    for (final plugin in plugins)
      if (plugin.leftOut) plugin,
  ];

  /// No blocker, and with [strict] no plugin left out either.
  bool get ready =>
      steps.every((step) => step.state != PrepareState.failed) &&
      (!strict || leftOut.isEmpty);

  Map<String, Object?> toJson() => {
    'v': 1,
    'type': 'ios_prepare',
    'ready': ready,
    'steps': [for (final step in steps) step.toJson()],
    'plugins': [for (final plugin in plugins) plugin.toJson()],
    'leftOut': [for (final plugin in leftOut) plugin.name],
    'bundleId': bundleId,
    'deploymentTarget': deploymentTarget,
    'permissionMacros': permissionMacros,
  };

  String render() {
    final out = StringBuffer();
    String mark(PrepareState state) => switch (state) {
      PrepareState.ok => '✔',
      PrepareState.warning => '!',
      PrepareState.failed => '✖',
    };
    for (final step in steps) {
      out.writeln('${mark(step.state)} ${step.title}: ${step.detail}');
      if (step.hint != null) out.writeln('    ${step.hint}');
    }
    for (final plugin in plugins) {
      final mark = switch (plugin.state) {
        'left_out' => '✖',
        'attention' => '!',
        _ => '✔',
      };
      final label = '${plugin.name} ${plugin.version ?? ''}'.trimRight();
      out.writeln('  $mark $label  (${plugin.detail})');
    }
    out.writeln(
      ready
          ? leftOut.isEmpty
                ? 'Ready: a build needs nothing more.'
                : 'Ready, but a build leaves out the native code of '
                      '${leftOut.map((plugin) => plugin.name).join(', ')}.'
          : 'Not ready.',
    );
    return out.toString();
  }
}

/// What `flutter pub get` did.
final class PubGetResult {
  const PubGetResult({required this.ok, this.output = ''});

  final bool ok;

  /// What it printed (stdout and stderr), to say why it failed.
  final String output;

  /// The lines of [output] that say what went wrong: pub's progress lines
  /// and blank lines left out, at most the last [max].
  List<String> reason({int max = 6}) {
    final lines = [
      for (final line in const LineSplitter().convert(output))
        if (line.trim().isNotEmpty && !_progress.hasMatch(line.trim()))
          line.trim(),
    ];
    return lines.length <= max ? lines : lines.sublist(lines.length - max);
  }

  /// `The current Dart SDK version is 3.13.0.` and `… requires SDK version
  /// ^3.14.0 …`: the project needs another Dart (and so Flutter) than the one
  /// xcross runs. Null when pub said something else.
  ({String current, String required})? get sdkMismatch {
    final current = RegExp(
      r'current Dart SDK version is (\S+?)\.?\s*$',
      multiLine: true,
    ).firstMatch(output)?.group(1);
    final required = RegExp(
      r'requires SDK version (\S+?),? version solving failed',
    ).firstMatch(output)?.group(1);
    if (current == null || required == null) return null;
    return (current: current, required: required);
  }

  static final _progress = RegExp(
    '^(Resolving dependencies|Downloading packages|Got dependencies|'
    r'Changed \d+ dependenc|No dependencies changed|\d+ packages? ha(s|ve) '
    'newer versions|Try `flutter pub outdated`)',
  );
}

/// Runs `flutter pub get` in a project.
typedef PubGet = Future<PubGetResult> Function(String project);

/// Prepares a project. Only reads, except for `flutter pub get` and the
/// plugin drafts a build would write anyway (`xcross_overrides/`).
final class IosPrepare {
  IosPrepare({
    required this.fileSystem,
    required this.paths,
    this.pubGet,
    this.environment = const {},
    this.pods,
  });

  final HostFileSystemInterface fileSystem;
  final p.Context paths;

  /// studio: 046 — the CocoaPods converter; null when it is off.
  final PodConversionCoordinator? pods;

  /// `null` skips `flutter pub get`.
  final PubGet? pubGet;
  final Map<String, String> environment;

  static const metadataFile = '.flutter-plugins-dependencies';

  Future<PrepareReport> run(String project, {bool strict = false}) async {
    final steps = <PrepareStep>[];
    final ios = paths.join(project, 'ios');
    final hasProject =
        fileSystem
            .file(paths.join(ios, 'Runner.xcodeproj', 'project.pbxproj'))
            .existsSync() ||
        fileSystem.file(paths.join(ios, 'Runner', 'Info.plist')).existsSync();
    if (!hasProject) {
      steps.add(
        PrepareStep(
          'project',
          'iOS project',
          PrepareState.failed,
          fileSystem.directory(ios).existsSync()
              ? 'ios/ has no Runner project.'
              : 'This Flutter project has no ios/ folder.',
          hint: 'Run: flutter create --platforms=ios .',
        ),
      );
      return PrepareReport(steps: steps, strict: strict);
    }
    steps.add(
      const PrepareStep(
        'project',
        'iOS project',
        PrepareState.ok,
        'ios/ has a Runner project. No Podfile, Pods or workspace is needed: '
            'plugins are built with SwiftPM.',
      ),
    );

    steps.add(await _dependencies(project));
    if (steps.last.state == PrepareState.failed) {
      return PrepareReport(steps: steps, strict: strict);
    }

    final converted = await _pods(project, steps);
    final plugins = _plugins(project, convertedPods: converted);
    if (plugins == null) {
      steps.add(
        const PrepareStep(
          'plugins',
          'Plugins',
          PrepareState.failed,
          '$metadataFile cannot be read.',
          hint: 'Run: flutter pub get',
        ),
      );
      return PrepareReport(steps: steps, strict: strict);
    }
    final gone = [
      for (final plugin in plugins)
        if (plugin.leftOut) plugin.name,
    ];
    final attention = [
      for (final plugin in plugins)
        if (plugin.state == 'attention') plugin.name,
    ];
    steps.add(
      PrepareStep(
        'plugins',
        'Plugins',
        gone.isEmpty && attention.isEmpty
            ? PrepareState.ok
            : PrepareState.warning,
        plugins.isEmpty
            ? 'No plugins with iOS code.'
            : '${plugins.length} plugin${plugins.length == 1 ? '' : 's'}'
                  '${gone.isEmpty ? '' : ', the native code of ${gone.join(', ')} is left out'}'
                  '${attention.isEmpty ? '' : ', look at ${attention.join(', ')}'}.',
        hint: gone.isEmpty
            ? null
            : 'Run xcross plugin shim <plugin> and add a Swift package for '
                  'each pod, or use a plugin version that ships Package.swift.',
      ),
    );

    final settings = _settings(project);
    steps.add(settings.step);
    return PrepareReport(
      steps: steps,
      plugins: plugins,
      bundleId: settings.bundleId,
      deploymentTarget: settings.deploymentTarget,
      permissionMacros: settings.macros,
      strict: strict,
    );
  }

  /// studio: 046 — plan §13: `ios prepare` downloads and converts the pods of
  /// podspec-only plugins, so drafts can link them. Returns the converted
  /// pods by name with their module; adds a `pods` step when there were any.
  Future<Map<String, String>> _pods(
    String project,
    List<PrepareStep> steps,
  ) async {
    final converter = pods;
    if (converter == null) return const {};
    final projectPlugins = ProjectPlugins(fileSystem, paths);
    final List<ProjectPlugin> all;
    try {
      all = projectPlugins.read(project);
    } on PluginFailure {
      return const {};
    }
    final podspecs = {
      for (final plugin in all)
        if (projectPlugins.hasPodspec(plugin) &&
            !projectPlugins.hasSwiftPackage(plugin))
          plugin.name: projectPlugins.podspecPath(plugin),
    };
    if (podspecs.isEmpty) return const {};
    final PodConversionPlan plan;
    try {
      plan = await converter.prepare(
        projectRoot: project,
        iosDeploymentTarget: _settings(project).deploymentTarget ?? '13.0',
        pluginPodspecs: podspecs,
      );
    } on Object catch (error) {
      steps.add(
        PrepareStep(
          'pods',
          'Pods',
          PrepareState.warning,
          'Converting CocoaPods pods failed: $error',
        ),
      );
      return const {};
    }
    final converted = {
      for (final pod in plan.pods.values)
        if (pod.classification == 'converted' && pod.module != null)
          pod.name: pod.module!,
    };
    if (plan.pods.isEmpty) return converted;
    final reports = plan.reports();
    final detail = [
      '${converted.length} pod${converted.length == 1 ? '' : 's'} built '
          'from CocoaPods specs',
      for (final report in reports)
        '${report.plugin} is left out: pod ${report.pod} '
            '(${report.reason}${report.detail == null ? '' : ': ${report.detail}'})',
      ...plan.warnings,
    ].join('; ');
    steps.add(
      PrepareStep(
        'pods',
        'Pods',
        reports.isEmpty && plan.warnings.isEmpty
            ? PrepareState.ok
            : PrepareState.warning,
        '$detail.',
        hint: reports.isEmpty
            ? null
            : 'After a build, xcross pods report shows each one ready to '
                  'send; XCROSS_POD_SKIP=<Pod> leaves a pod out on purpose.',
      ),
    );
    return converted;
  }

  Future<PrepareStep> _dependencies(String project) async {
    final metadata = fileSystem.file(paths.join(project, metadataFile));
    final pub = pubGet == null ? null : await pubGet!(project);
    final pubOk = pub?.ok ?? true;
    // What pub said, so a failure names its cause (2026-11-15: a project
    // that needs Dart 3.14 said only "did not produce" the plugin list).
    final why = pub == null || pub.ok
        ? ''
        : switch (pub.reason()) {
            [] => '',
            final lines => ' It said:\n${lines.join('\n')}',
          };
    final hint = switch (pub?.sdkMismatch) {
      (:final current, :final required) =>
        'This project needs Dart $required, and the Flutter SDK xcross uses '
            'has Dart $current. Use a Flutter with that Dart for iOS builds '
            '(Studio: "Flutter for iOS builds" on Build & Run; or `xcross '
            'flutter sdk install <version>`, then `xcross flutter sdk use '
            '<version>`), or lower `environment: sdk:` in pubspec.yaml if the '
            'project does not need it.',
      _ => 'Run: flutter pub get, and fix what it reports.',
    };
    if (metadata.existsSync()) {
      return PrepareStep(
        'dependencies',
        'Dependencies',
        pubOk ? PrepareState.ok : PrepareState.warning,
        pubOk
            ? pubGet == null
                  ? 'Plugin list found ($metadataFile); flutter pub get skipped.'
                  : 'flutter pub get done.'
            : 'flutter pub get failed; the plugin list from the last run is '
                  'used.$why',
        hint: pubOk ? null : hint,
      );
    }
    return PrepareStep(
      'dependencies',
      'Dependencies',
      PrepareState.failed,
      pubGet == null
          ? '$metadataFile is missing, so no plugin would be built.'
          : pubOk
          ? 'flutter pub get did not produce $metadataFile.'
          : 'flutter pub get failed, so there is no plugin list '
                '($metadataFile).$why',
      hint: hint,
    );
  }

  /// Classifies every plugin, drafting a Package.swift for podspec-only ones
  /// (what a build does first). Null when the plugin list cannot be read.
  List<PreparedPlugin>? _plugins(
    String project, {
    Map<String, String> convertedPods = const {},
  }) {
    final projectPlugins = ProjectPlugins(fileSystem, paths);
    final writer = PluginDraftWriter(projectPlugins);
    final List<ProjectPlugin> all;
    try {
      all = projectPlugins.read(project);
    } on PluginFailure {
      return null;
    }
    final drafts = environment['XCROSS_PLUGIN_DRAFTS'] != 'off';
    final unknownByName = writer.unknownPodsOf(
      project,
      all,
      convertedPods: convertedPods,
    );
    final status = {
      for (final entry in readPluginStatus(projectPlugins, project))
        entry.name: entry,
    };
    final result = <PreparedPlugin>[];
    for (final plugin in all) {
      final known = status[plugin.name];
      final overridden = fileSystem
          .directory(paths.join(project, 'xcross_overrides', plugin.name))
          .existsSync();
      PreparedPlugin make(String state, String detail, {String? kind}) =>
          PreparedPlugin(
            name: plugin.name,
            version: plugin.version,
            kind: kind,
            state: state,
            detail: detail,
          );
      if (overridden && known != null) {
        if (known.problems.isEmpty) {
          result.add(
            make(
              'ready',
              known.kind == PluginKind.draft ? 'draft override' : 'override',
              kind: known.kind.wire,
            ),
          );
        } else {
          result.add(
            make(
              'attention',
              known.problems.map((problem) => problem.message).join(' '),
              kind: known.kind.wire,
            ),
          );
        }
      } else if (projectPlugins.hasSwiftPackage(plugin)) {
        result.add(make('ready', 'swiftpm', kind: 'swiftpm'));
      } else if (!projectPlugins.hasPodspec(plugin)) {
        result.add(make('ready', 'no iOS code', kind: 'no_ios_code'));
      } else {
        try {
          final unknown =
              unknownByName[plugin.name] ??
              writer.unknownPods(plugin, convertedPods: convertedPods);
          if (unknown.isNotEmpty) {
            result.add(
              make(
                'left_out',
                'podspec only, no Swift package for: ${unknown.join(', ')}',
                kind: 'podspec_only',
              ),
            );
          } else if (!drafts) {
            result.add(
              make(
                'left_out',
                'podspec only and drafts are switched off '
                    '(XCROSS_PLUGIN_DRAFTS=off)',
                kind: 'podspec_only',
              ),
            );
          } else {
            final written = writer.write(
              plugin,
              base: paths.join(project, 'xcross_overrides'),
              convertedPods: convertedPods,
            );
            result.add(
              make(
                'drafted',
                'podspec only: drafted ${paths.relative(written.path, from: project).replaceAll(r'\', '/')}',
                kind: 'draft',
              ),
            );
          }
          // A podspec the drafter cannot read is reported, not thrown.
          // ignore: avoid_catches_without_on_clauses
        } catch (error) {
          result.add(
            make(
              'left_out',
              'podspec could not be read: $error',
              kind: 'podspec_only',
            ),
          );
        }
      }
    }
    return result;
  }

  ({
    PrepareStep step,
    String? bundleId,
    String? deploymentTarget,
    Map<String, String> macros,
  })
  _settings(String project) {
    String? read(List<String> parts) {
      final file = fileSystem.file(paths.joinAll([project, ...parts]));
      return file.existsSync() ? file.readAsStringSync() : null;
    }

    final pbxproj = read(['ios', 'Runner.xcodeproj', 'project.pbxproj']);
    final bundleId = pbxproj == null
        ? null
        : RegExp(r'PRODUCT_BUNDLE_IDENTIFIER = ([^;\s]+);')
              .allMatches(pbxproj)
              .map((match) => match.group(1)!.replaceAll('"', ''))
              .where((id) => !id.toLowerCase().contains('tests'))
              .firstOrNull;
    final target = pbxproj == null
        ? null
        : RegExp(
            'IPHONEOS_DEPLOYMENT_TARGET = ([0-9.]+);',
          ).firstMatch(pbxproj)?.group(1);
    final macros = PermissionMacros.environment(
      infoPlist: read(['ios', 'Runner', 'Info.plist']),
      podfile: read(['ios', 'Podfile']),
    );
    final detail = [
      'bundle ID ${bundleId ?? 'not found in the project file'}',
      'iOS ${target ?? 'default'} or later',
      if (macros.isNotEmpty)
        'permissions on: ${[for (final entry in macros.entries)
          if (entry.value == '1') entry.key.replaceFirst('PERMISSION_', '').toLowerCase()].join(', ')}',
    ].join('; ');
    return (
      step: PrepareStep(
        'settings',
        'Settings',
        bundleId == null ? PrepareState.warning : PrepareState.ok,
        detail,
        hint: bundleId == null
            ? 'Set the bundle ID in Xcode or in ios/Runner.xcodeproj.'
            : null,
      ),
      bundleId: bundleId,
      deploymentTarget: target,
      macros: macros,
    );
  }
}

/// `xcross ios`: preparing a Flutter iOS project.
final class IosCommand extends Command<void> {
  IosCommand({
    required HostFileSystemInterface fileSystem,
    required p.Context paths,
    required String Function() currentDirectory,
    required void Function(String) write,
    required Map<String, String> environment,
    PubGet? pubGet,
    PodConversionCoordinator? pods,
  }) {
    addSubcommand(
      IosPrepareCommand(
        fileSystem: fileSystem,
        paths: paths,
        currentDirectory: currentDirectory,
        write: write,
        environment: environment,
        pubGet: pubGet,
        pods: pods,
      ),
    );
  }

  @override
  String get name => 'ios';

  @override
  String get description => 'Get a Flutter iOS project ready to build here.';
}

/// `xcross ios prepare [--project <dir>] [--no-pub] [--strict] [--json]`.
final class IosPrepareCommand extends Command<void> {
  IosPrepareCommand({
    required this.fileSystem,
    required this.paths,
    required this.currentDirectory,
    required this.write,
    required this.environment,
    this.pubGet,
    this.pods,
  }) {
    argParser
      ..addOption('project', help: 'Flutter project folder (default: here).')
      ..addFlag(
        'pub',
        defaultsTo: true,
        help: 'Run flutter pub get first, which writes the plugin list.',
      )
      ..addFlag(
        'strict',
        negatable: false,
        help: 'Also fail when a build would leave out a plugin.',
      )
      ..addFlag(
        'json',
        negatable: false,
        help: 'Print one JSON object (type ios_prepare).',
      );
  }

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final String Function() currentDirectory;
  final void Function(String) write;
  final Map<String, String> environment;
  final PubGet? pubGet;

  /// studio: 046 — the CocoaPods converter; null when it is off.
  final PodConversionCoordinator? pods;

  @override
  String get name => 'prepare';

  @override
  String get description =>
      'Make a fresh Flutter iOS project ready to build without a Mac: '
      'dependencies, plugin drafts, and what a build would leave out.';

  @override
  String get invocation =>
      'xcross ios prepare [--project <dir>] [--no-pub] [--strict] [--json]';

  @override
  Future<void> run() async {
    final results = argResults!;
    final project = paths.normalize(
      paths.absolute(results.option('project') ?? currentDirectory()),
    );
    final report = await IosPrepare(
      fileSystem: fileSystem,
      paths: paths,
      environment: environment,
      pubGet: results.flag('pub') ? pubGet : null,
      pods: pods,
    ).run(project, strict: results.flag('strict'));
    write(
      results.flag('json')
          ? '${jsonEncode(report.toJson())}\n'
          : report.render(),
    );
    if (!report.ready) {
      final failed = report.steps.where(
        (step) => step.state == PrepareState.failed,
      );
      throw CliError(
        failed.isEmpty
            ? 'A build would leave out the native code of '
                  '${report.leftOut.map((plugin) => plugin.name).join(', ')}.'
            : '${failed.first.title}: ${failed.first.detail}'
                  '${failed.first.hint == null ? '' : '\nhint: ${failed.first.hint}'}',
      );
    }
  }
}
