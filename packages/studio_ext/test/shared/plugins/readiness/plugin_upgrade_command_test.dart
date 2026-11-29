// studio: 052 — explicit upgrade and backup behavior.
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/plugin_upgrade_command.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

void main() {
  late Directory temp;
  late List<String> output;
  late List<List<String>> calls;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;
  final stamp = DateTime.utc(2026, 11, 29, 12, 30, 0);

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spm_upgrade_');
    output = [];
    calls = [];
    File(paths.join(temp.path, 'pubspec.yaml'))
      ..writeAsStringSync('name: app\ndependencies:\n  camera: ^1.2.0\n')
      ..createSync(recursive: true);
    File(paths.join(temp.path, 'pubspec.lock'))
      ..writeAsStringSync('lockfileVersion: 3\n')
      ..createSync(recursive: true);
    File(paths.join(temp.path, 'lib', 'main.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync("import 'package:camera/camera.dart';\n");
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Future<void> run(List<String> args) async {
    final runner = CommandRunner<void>('xcross', 'test')
      ..addCommand(
        PluginUpgradeCommand(
          fileSystem: fs,
          paths: paths,
          write: output.add,
          now: () => stamp,
          readiness: (_, package) async => {'name': package, 'spm': 'yes'},
          runProcess: (executable, arguments, {required workingDirectory}) async {
            calls.add([executable, ...arguments]);
            if (arguments.first == 'analyze') {
              final hasNew = File(
                paths.join(temp.path, 'pubspec.lock'),
              ).readAsStringSync().contains('upgraded');
              return UpgradeProcessResult(
                1,
                'ERROR|COMPILE_TIME_ERROR|old_error|lib/main.dart|${hasNew ? 3 : 2}|1|4|An existing error.\n'
                    '${hasNew ? 'ERROR|COMPILE_TIME_ERROR|undefined_method|lib/main.dart|4|1|4|The method was renamed.\n' : ''}',
                '',
              );
            }
            if (arguments.first == 'pub' && arguments[1] == 'add') {
              File(
                paths.join(temp.path, 'pubspec.lock'),
              ).writeAsStringSync('upgraded');
            }
            return const UpgradeProcessResult(0, '', '');
          },
        ),
      );
    await runner.run(['upgrade', ...args]);
  }

  test('AC-052-11 dry run changes no project files', () async {
    final pubspec = File(
      paths.join(temp.path, 'pubspec.yaml'),
    ).readAsStringSync();
    await run([
      'camera',
      '--to',
      '2.0.0',
      '--project',
      temp.path,
      '--dry-run',
      '--json',
    ]);
    expect(calls, isEmpty);
    expect(
      File(paths.join(temp.path, 'pubspec.yaml')).readAsStringSync(),
      pubspec,
    );
    final preview = jsonDecode(output.single) as Map;
    expect(preview['filesUsingPackage'], 1);
    expect(preview['constraintChange'], isTrue);
    expect(preview['message'], contains('may break your code'));
  });

  test('AC-052-13 compares the pre-upgrade analyzer baseline', () async {
    await run(['camera', '--to', '2.0.0', '--project', temp.path, '--json']);
    final result = jsonDecode(output.single) as Map<String, Object?>;
    expect(result['state'], 'needs_fixes');
    expect(result['readiness'], {'name': 'camera', 'spm': 'yes'});
    expect(
      ((result['newErrors']! as List<Object?>).single!
          as Map<String, Object?>)['message'],
      'The method was renamed.',
    );
    expect(
      File(
        paths.join(
          temp.path,
          '.xcross',
          'plugin-backups',
          '20261129-123000',
          'pubspec.lock',
        ),
      ).existsSync(),
      isTrue,
    );
  });

  test('AC-052-11 undo restores pubspec and lock byte for byte', () async {
    final beforePubspec = File(
      paths.join(temp.path, 'pubspec.yaml'),
    ).readAsBytesSync();
    final beforeLock = File(
      paths.join(temp.path, 'pubspec.lock'),
    ).readAsBytesSync();
    await run(['camera', '--to', '2.0.0', '--project', temp.path, '--json']);
    output.clear();
    await run(['--undo', '20261129-123000', '--project', temp.path, '--json']);
    expect(
      File(paths.join(temp.path, 'pubspec.yaml')).readAsBytesSync(),
      beforePubspec,
    );
    expect(
      File(paths.join(temp.path, 'pubspec.lock')).readAsBytesSync(),
      beforeLock,
    );
    expect((jsonDecode(output.single) as Map)['state'], 'undone');
  });

  test(
    'AC-052-13 Dart applies a package rename fix and Undo restores the source',
    () async {
      const oldSource =
          "import 'package:fixture_api/api.dart';\nvoid main() => Fixture().oldApi();\n";
      final appSource = File(paths.join(temp.path, 'lib', 'main.dart'));
      appSource.writeAsStringSync(oldSource);
      final unrelated = File(paths.join(temp.path, 'lib', 'unrelated.dart'))
        ..writeAsStringSync('const other = 1;\n');
      for (final (version, method) in [(1, 'oldApi'), (2, 'newApi')]) {
        final root = paths.join(temp.path, 'api_v$version');
        File(paths.join(root, 'pubspec.yaml'))
          ..createSync(recursive: true)
          ..writeAsStringSync(
            'name: fixture_api\nversion: $version.0.0\nenvironment:\n  sdk: ^3.0.0\n',
          );
        File(paths.join(root, 'lib', 'api.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('class Fixture { void $method() {} }\n');
      }
      File(
        paths.join(temp.path, 'api_v2', 'lib', 'fix_data.yaml'),
      ).writeAsStringSync('''
version: 1
transforms:
  - title: Rename oldApi
    date: 2026-11-29
    element:
      uris: ['package:fixture_api/api.dart']
      method: 'oldApi'
      inClass: 'Fixture'
    changes:
      - kind: 'rename'
        newName: 'newApi'
''');
      final pubspec = File(paths.join(temp.path, 'pubspec.yaml'));
      String dependency(int version) =>
          'name: app\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  fixture_api:\n    path: api_v$version\n';
      pubspec.writeAsStringSync(dependency(1));
      Future<UpgradeProcessResult> dart(List<String> command) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          command,
          workingDirectory: temp.path,
          environment: {
            'APPDATA': temp.path,
            'XDG_CONFIG_HOME': temp.path,
            'DART_SUPPRESS_ANALYTICS': 'true',
          },
        );
        return UpgradeProcessResult(
          result.exitCode,
          result.stdout as String,
          result.stderr as String,
        );
      }

      final preparation = await dart(['pub', 'get', '--offline']);
      expect(preparation.exitCode, 0, reason: preparation.stderr);
      final runner = CommandRunner<void>('xcross', 'test')
        ..addCommand(
          PluginUpgradeCommand(
            fileSystem: fs,
            paths: paths,
            write: output.add,
            now: () => stamp,
            runProcess: (_, arguments, {required workingDirectory}) async {
              if (arguments.first == 'pub') {
                if (arguments[1] == 'add') {
                  pubspec.writeAsStringSync(dependency(2));
                }
                return await dart(['pub', 'get', '--offline']);
              }
              if (arguments.first == 'analyze') {
                return await dart(['analyze', '--format', 'machine', 'lib']);
              }
              return await dart(arguments);
            },
          ),
        );
      Future<Map<String, Object?>> upgrade(List<String> arguments) async {
        output.clear();
        await runner.run([
          'upgrade',
          '--project',
          temp.path,
          '--json',
          ...arguments,
        ]);
        return jsonDecode(output.single) as Map<String, Object?>;
      }

      final upgraded = await upgrade(['fixture_api', '--to', '2.0.0']);
      expect(upgraded['state'], 'needs_fixes');
      expect(upgraded['fixesAvailable'], isTrue);
      expect(appSource.readAsStringSync(), oldSource);
      final applied = await upgrade(['--apply-fixes', '20261129-123000']);
      expect(applied['state'], 'ok');
      expect(applied['newErrors'], isEmpty);
      expect(appSource.readAsStringSync(), contains('Fixture().newApi()'));
      unrelated.writeAsStringSync('const other = 2;\n');
      final undone = await upgrade(['--undo', '20261129-123000']);
      expect(undone['state'], 'undone');
      expect(appSource.readAsStringSync(), oldSource);
      expect(unrelated.readAsStringSync(), 'const other = 2;\n');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
