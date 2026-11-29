// studio: 052 — persistent verdict cache behavior.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';
import 'package:studio_ext/shared/plugins/readiness/verdict_cache.dart';
import 'package:test/test.dart';

import '../../../support/test_file_system.dart';

void main() {
  late Directory temp;
  const fs = IoFileSystem();
  final paths = Platform.isWindows ? p.windows : p.posix;
  late VerdictCache cache;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('spm_cache_');
    cache = VerdictCache(fileSystem: fs, paths: paths, cacheRoot: temp.path);
  });
  tearDown(() => temp.deleteSync(recursive: true));

  test('AC-052-4 verdict cache reuses and tolerates corrupt files', () {
    const verdict = PluginVerdict(
      spm: 'yes',
      reason: 'Package.swift exists',
      frameworkDependency: true,
      iosMinimum: 15,
    );
    cache.write({'camera@1.2.3': verdict});
    expect(cache.read()['camera@1.2.3']?.spm, 'yes');
    File(cache.filePath).writeAsStringSync('{ broken');
    expect(cache.read(), isEmpty);
    File(cache.filePath).writeAsStringSync(
      '{"camera@1.2.3":{"spm":"yes","frameworkDependency":"invalid"}}',
    );
    expect(cache.read()['camera@1.2.3']?.frameworkDependency, isNull);
  });

  test('AC-052-4 replacement publishes the complete new cache', () {
    cache.write({
      'camera@1.0.0': const PluginVerdict(spm: 'no', reason: 'podspec only'),
    });
    cache.write({
      'camera@2.0.0': const PluginVerdict(
        spm: 'yes',
        reason: 'Package.swift exists',
      ),
    });

    final cached = cache.read();
    expect(cached.keys, ['camera@2.0.0']);
    expect(cached['camera@2.0.0']?.spm, 'yes');
    expect(
      File(
        cache.filePath,
      ).parent.listSync().map((entry) => paths.basename(entry.path)),
      ['verdicts.json'],
    );
  });
}
