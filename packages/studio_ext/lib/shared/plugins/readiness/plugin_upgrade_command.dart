// studio: 052 — guarded single-package upgrade and reversible backup.
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:studio_ext/shared/plugins/readiness/locked_plugin_resolver.dart';
import 'package:yaml/yaml.dart';

typedef UpgradeProcess =
    Future<UpgradeProcessResult> Function(
      String executable,
      List<String> arguments, {
      required String workingDirectory,
    });

final class UpgradeProcessResult {
  const UpgradeProcessResult(this.exitCode, this.stdout, this.stderr);
  final int exitCode;
  final String stdout;
  final String stderr;
}

final class PluginUpgradeCommand extends Command<void> {
  PluginUpgradeCommand({
    required this.fileSystem,
    required this.paths,
    required this.write,
    required this.runProcess,
    this.readiness,
    this.now = DateTime.now,
  }) {
    argParser
      ..addOption('project', defaultsTo: '.')
      ..addOption('to')
      ..addOption('undo')
      ..addOption('apply-fixes')
      ..addFlag('dry-run', negatable: false)
      ..addFlag('json', negatable: false);
  }

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final void Function(String) write;
  final UpgradeProcess runProcess;
  final Future<Map<String, Object?>?> Function(String project, String package)?
  readiness;
  final DateTime Function() now;

  @override
  String get name => 'upgrade';

  @override
  String get description => 'Upgrade one plugin with a backup and undo path.';

  @override
  Future<void> run() async {
    final args = argResults!;
    final project = paths.normalize(paths.absolute(args.option('project')!));
    final undo = args.option('undo');
    if (undo != null) {
      await _undo(project, undo);
      return;
    }
    final applyFixes = args.option('apply-fixes');
    if (applyFixes != null) {
      await _applyFixes(project, applyFixes);
      return;
    }
    final rest = args.rest;
    if (rest.length != 1) usageException('Pass exactly one package name.');
    final package = rest.single;
    if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(package) ||
        package.startsWith('-')) {
      usageException('Pass a valid pub package name.');
    }
    final target = args.option('to');
    if (target == null ||
        !RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$').hasMatch(target)) {
      usageException('Pass an exact target using --to x.y.z.');
    }
    final pubspecPath = paths.join(project, 'pubspec.yaml');
    final lockPath = _lockPath(project);
    final pubspec = fileSystem.file(pubspecPath);
    if (!pubspec.existsSync()) throw StateError('No pubspec.yaml in $project');
    final imports = _importers(project, package);
    final change = _constraintChange(
      pubspec.readAsStringSync(),
      package,
      target,
    );
    final lock = fileSystem.file(lockPath);
    if (!args.flag('dry-run') && !lock.existsSync()) {
      throw StateError('Run flutter pub get before upgrading a plugin.');
    }
    final lockData = lock.existsSync()
        ? loadYaml(lock.readAsStringSync())
        : null;
    final packages = lockData is Map ? lockData['packages'] : null;
    final locked = packages is Map ? packages[package] : null;
    final from = locked is Map ? locked['version']?.toString() : null;
    final stamp = _stamp(now());
    final backup = paths.join(project, '.xcross', 'plugin-backups', stamp);
    if (args.flag('dry-run')) {
      write(
        jsonEncode({
          'v': 1,
          'type': 'plugin_upgrade',
          'project': project,
          'package': package,
          'from': from,
          'to': target,
          'filesUsingPackage': imports.length,
          'files': imports,
          'constraintChange': change,
          if (change)
            'message':
                'This upgrade may break your code. Functions can be renamed or removed.',
          'backup': paths.relative(backup, from: project),
          'state': 'dry_run',
        }),
      );
      return;
    }
    final baseline = await _analyze(project);
    final backupDirectory = fileSystem.directory(backup);
    if (backupDirectory.existsSync()) {
      throw StateError('An upgrade backup already exists at $backup.');
    }
    backupDirectory.createSync(recursive: true);
    for (final path in [pubspecPath, lockPath]) {
      final file = fileSystem.file(path);
      if (file.existsSync()) {
        file.copySync(paths.join(backup, paths.basename(path)));
      }
    }
    fileSystem
        .file(paths.join(backup, 'upgrade.json'))
        .writeAsStringSync(
          jsonEncode({'package': package, 'to': target, 'files': imports}),
        );
    fileSystem
        .file(paths.join(backup, 'analyzer-before.json'))
        .writeAsStringSync(jsonEncode(baseline));
    final result = await runProcess(_flutterExecutable(project), [
      'pub',
      'add',
      '$package:^$target',
    ], workingDirectory: project);
    if (result.exitCode != 0) {
      throw StateError(
        'flutter pub add failed; backup is $backup\n${result.stderr}',
      );
    }
    final after = await _analyze(project);
    final errors = _newErrors(baseline, after);
    final fixes = await _fixes(project);
    final verdict = await readiness?.call(project, package);
    write(
      jsonEncode({
        'v': 1,
        'type': 'plugin_upgrade',
        'project': project,
        'package': package,
        'from': from,
        'to': target,
        'backup': paths.relative(backup, from: project),
        'filesUsingPackage': imports.length,
        'files': imports,
        if (verdict != null) 'readiness': verdict,
        'newErrors': errors,
        'fixes': fixes,
        'fixesAvailable': fixes.isNotEmpty,
        'fixesApplied': false,
        'state': errors.isEmpty ? 'ok' : 'needs_fixes',
        'message': errors.isEmpty
            ? 'No new analyzer errors.'
            : 'New analyzer errors were found. Undo with --undo $stamp.',
      }),
    );
  }

  List<Map<String, Object?>> _decodeAnalyzer(File file) {
    if (!file.existsSync()) return const [];
    try {
      final value = jsonDecode(file.readAsStringSync());
      if (value is! List) return const [];
      return [
        for (final item in value)
          if (item is Map<String, Object?>) item,
      ];
    } on FormatException {
      return const [];
    }
  }

  String _lockPath(String project) => paths.join(
    LockedPluginResolver(
      fileSystem: fileSystem,
      paths: paths,
    ).lockRoot(project),
    'pubspec.lock',
  );

  Future<void> _undo(String project, String stamp) async {
    if (!RegExp(r'^\d{8}-\d{6}$').hasMatch(stamp)) {
      usageException('Pass the backup timestamp.');
    }
    final backup = paths.join(project, '.xcross', 'plugin-backups', stamp);
    final backupInfo = fileSystem.file(paths.join(backup, 'upgrade.json'));
    if (!backupInfo.existsSync()) {
      throw StateError('No plugin upgrade backup exists for $stamp.');
    }
    for (final (name, target) in [
      ('pubspec.yaml', paths.join(project, 'pubspec.yaml')),
      ('pubspec.lock', _lockPath(project)),
    ]) {
      final source = fileSystem.file(paths.join(backup, name));
      if (source.existsSync()) source.copySync(target);
    }
    final Object? info = jsonDecode(backupInfo.readAsStringSync());
    if (info case {'fixedFiles': final List<Object?> fixedFiles}) {
      final files = fixedFiles.whereType<String>();
      for (final relative in files) {
        final target = paths.normalize(paths.join(project, relative));
        if (paths.isAbsolute(relative) || !paths.isWithin(project, target)) {
          throw StateError('Invalid path in the upgrade backup: $relative');
        }
        final source = fileSystem.file(
          paths.join(backup, 'fixed-files', relative),
        );
        if (source.existsSync()) source.copySync(target);
      }
    }
    final result = await runProcess(_flutterExecutable(project), [
      'pub',
      'get',
      '--enforce-lockfile',
    ], workingDirectory: project);
    if (result.exitCode != 0) {
      throw StateError('flutter pub get failed after undo: ${result.stderr}');
    }
    write(
      jsonEncode({
        'v': 1,
        'type': 'plugin_upgrade',
        'project': project,
        'backup': paths.relative(backup, from: project),
        'state': 'undone',
      }),
    );
  }

  Future<void> _applyFixes(String project, String stamp) async {
    if (!RegExp(r'^\d{8}-\d{6}$').hasMatch(stamp)) {
      usageException('Pass the backup timestamp.');
    }
    final backup = paths.join(project, '.xcross', 'plugin-backups', stamp);
    final infoFile = fileSystem.file(paths.join(backup, 'upgrade.json'));
    if (!infoFile.existsSync()) {
      throw StateError('No plugin upgrade backup exists for $stamp.');
    }
    final fixPreview = await _fixes(project);
    if (fixPreview.isEmpty) {
      throw StateError('No automatic fixes are available.');
    }
    final info =
        jsonDecode(infoFile.readAsStringSync()) as Map<String, Object?>;
    final fixedRoot = paths.join(backup, 'fixed-files');
    final candidates = _dartFiles(project);
    for (final relative in candidates) {
      final original = fileSystem.file(paths.join(project, relative));
      if (!original.existsSync()) continue;
      final saved = fileSystem.file(paths.join(fixedRoot, relative));
      saved.parent.createSync(recursive: true);
      if (!saved.existsSync()) original.copySync(saved.path);
    }
    final UpgradeProcessResult result;
    try {
      result = await runProcess(_dartExecutable(project), [
        'fix',
        '--apply',
      ], workingDirectory: project);
    } finally {
      final previous = info['fixedFiles'];
      info['fixedFiles'] = {
        if (previous is List) ...previous.whereType<String>(),
        for (final relative in candidates)
          if (_changedSinceBackup(
            fileSystem.file(paths.join(project, relative)),
            fileSystem.file(paths.join(fixedRoot, relative)),
          ))
            relative,
      }.toList();
      infoFile.writeAsStringSync(jsonEncode(info));
    }
    if (result.exitCode != 0) {
      throw StateError('dart fix --apply failed: ${result.stderr}');
    }
    final errors = _newErrors(
      _decodeAnalyzer(
        fileSystem.file(paths.join(backup, 'analyzer-before.json')),
      ),
      await _analyze(project),
    );
    write(
      jsonEncode({
        'v': 1,
        'type': 'plugin_upgrade',
        'project': project,
        'backup': paths.relative(backup, from: project),
        'fixes': fixPreview,
        'fixesApplied': true,
        'newErrors': errors,
        'state': errors.isEmpty ? 'ok' : 'needs_fixes',
        'message': errors.isEmpty
            ? 'Fixes applied; no new analyzer errors remain.'
            : 'New analyzer errors remain. Undo is available.',
      }),
    );
  }

  bool _changedSinceBackup(File current, File backup) {
    if (!backup.existsSync()) return false;
    if (!current.existsSync() || current.lengthSync() != backup.lengthSync()) {
      return true;
    }
    final currentBytes = current.readAsBytesSync();
    final savedBytes = backup.readAsBytesSync();
    for (var index = 0; index < currentBytes.length; index++) {
      if (currentBytes[index] != savedBytes[index]) return true;
    }
    return false;
  }

  List<String> _importers(String project, String package) {
    final found = <String>[];
    for (final folder in ['lib', 'test']) {
      final directory = fileSystem.directory(paths.join(project, folder));
      if (!directory.existsSync()) continue;
      for (final entity in directory.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        if (RegExp(
          "package:${RegExp.escape(package)}/",
        ).hasMatch(entity.readAsStringSync())) {
          found.add(
            paths.relative(entity.path, from: project).replaceAll('\\', '/'),
          );
        }
      }
    }
    return found..sort();
  }

  List<String> _dartFiles(String project) {
    final pending = [fileSystem.directory(project)];
    final sources = <String>[];
    while (pending.isNotEmpty) {
      for (final entity in pending.removeLast().listSync(followLinks: false)) {
        if (entity is Directory &&
            !paths.basename(entity.path).startsWith('.') &&
            paths.basename(entity.path) != 'build') {
          pending.add(entity);
        } else if (entity is File && entity.path.endsWith('.dart')) {
          sources.add(
            paths.relative(entity.path, from: project).replaceAll('\\', '/'),
          );
        }
      }
    }
    return sources;
  }

  Future<List<Map<String, Object?>>> _analyze(String project) async {
    final result = await runProcess(_flutterExecutable(project), [
      'analyze',
      '--no-pub',
      '--machine',
    ], workingDirectory: project);
    final lines = '${result.stdout}\n${result.stderr}'.split(RegExp(r'\r?\n'));
    if (result.exitCode != 0 &&
        !lines.any(
          (line) => RegExp(r'^(?:ERROR|WARNING|INFO)\|').hasMatch(line),
        )) {
      throw StateError(
        'Could not read machine output from the project analyzer.',
      );
    }
    return [
      for (final line in lines)
        if (line.isNotEmpty)
          if (_parseAnalyzerLine(line) case final parsed?) parsed,
    ];
  }

  Future<List<String>> _fixes(String project) async {
    final result = await runProcess(_dartExecutable(project), [
      'fix',
      '--dry-run',
    ], workingDirectory: project);
    if (result.exitCode != 0) return const [];
    return result.stdout
        .split(RegExp(r'\r?\n'))
        .where((line) => RegExp(r'\b\d+ fix(?:es)?\b').hasMatch(line))
        .toList();
  }

  Map<String, Object?>? _parseAnalyzerLine(String line) {
    final parts = line.split('|');
    if (parts.length < 8 || parts[0] != 'ERROR') return null;
    return {
      'file': parts[3],
      'line': int.tryParse(parts[4]) ?? 0,
      'message': parts.skip(7).join('|'),
      'code': parts[2],
    };
  }

  List<Map<String, Object?>> _newErrors(
    List<Map<String, Object?>> before,
    List<Map<String, Object?>> after,
  ) {
    (Object?, Object?, Object?) key(Map<String, Object?> issue) =>
        (issue['file'], issue['code'], issue['message']);
    final old = <(Object?, Object?, Object?), int>{};
    for (final issue in before) {
      old.update(key(issue), (count) => count + 1, ifAbsent: () => 1);
    }
    final result = <Map<String, Object?>>[];
    for (final issue in after) {
      final signature = key(issue);
      final count = old[signature] ?? 0;
      if (count == 0) {
        result.add(issue);
      } else {
        old[signature] = count - 1;
      }
    }
    return result;
  }

  bool _constraintChange(String source, String package, String target) {
    final doc = loadYaml(source);
    if (doc is Map) {
      for (final section in ['dependencies', 'dev_dependencies']) {
        final dependencies = doc[section];
        final constraint = dependencies is Map ? dependencies[package] : null;
        if (constraint is String) {
          return !VersionConstraint.parse(
            constraint,
          ).allows(Version.parse(target));
        }
      }
    }
    return true;
  }

  String _flutterExecutable(String project) {
    final candidate = paths.join(
      project,
      '.fvm',
      'flutter_sdk',
      'bin',
      'flutter${paths.separator == r'\' ? '.bat' : ''}',
    );
    return fileSystem.file(candidate).existsSync() ? candidate : 'flutter';
  }

  String _dartExecutable(String project) {
    final candidate = paths.join(
      project,
      '.fvm',
      'flutter_sdk',
      'bin',
      'cache',
      'dart-sdk',
      'bin',
      'dart${paths.separator == r'\' ? '.exe' : ''}',
    );
    return fileSystem.file(candidate).existsSync() ? candidate : 'dart';
  }

  String _stamp(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}${value.month.toString().padLeft(2, '0')}${value.day.toString().padLeft(2, '0')}-${value.hour.toString().padLeft(2, '0')}${value.minute.toString().padLeft(2, '0')}${value.second.toString().padLeft(2, '0')}';
}
