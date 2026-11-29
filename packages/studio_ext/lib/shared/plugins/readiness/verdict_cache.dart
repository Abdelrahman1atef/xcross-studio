// studio: 052 — immutable per-version SwiftPM verdict cache.
import 'dart:convert';
import 'package:cli_kit/shared/platform/platform_host.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/readiness/plugin_verdict.dart';

final class VerdictCache {
  VerdictCache({
    required this.fileSystem,
    required this.paths,
    required this.cacheRoot,
  });

  final HostFileSystemInterface fileSystem;
  final p.Context paths;
  final String cacheRoot;

  String get filePath =>
      paths.join(cacheRoot, 'xcross', 'pub', 'verdicts.json');

  Map<String, PluginVerdict> read() {
    final file = fileSystem.file(filePath);
    if (!file.existsSync()) return {};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, Object?>) return {};
      return <String, PluginVerdict>{
        for (final entry in decoded.entries)
          if (entry.value case final Map<String, Object?> value)
            entry.key: PluginVerdict(
              spm: value['spm']?.toString() ?? 'unknown',
              reason: value['reason']?.toString() ?? '',
              frameworkDependency: switch (value['frameworkDependency']) {
                final bool present => present,
                _ => null,
              },
              iosMinimum: int.tryParse('${value['iosMinimum'] ?? ''}'),
              podAliases: switch (value['podAliases']) {
                final List<Object?> aliases =>
                  aliases.whereType<String>().toList(),
                _ => null,
              },
            ),
      };
    } on FormatException {
      return {};
    }
  }

  void write(Map<String, PluginVerdict> verdicts) {
    final file = fileSystem.file(filePath);
    file.parent.createSync(recursive: true);
    final staging = file.parent.createTempSync('verdicts-');
    final temporary = fileSystem.file(
      paths.join(staging.path, 'verdicts.json'),
    );
    try {
      temporary.writeAsStringSync(
        jsonEncode({
          for (final entry in verdicts.entries)
            entry.key: {
              'spm': entry.value.spm,
              'reason': entry.value.reason,
              'frameworkDependency': entry.value.frameworkDependency,
              'iosMinimum': entry.value.iosMinimum,
              'podAliases': entry.value.podAliases,
            },
        }),
      );
      temporary.renameSync(filePath);
    } finally {
      if (temporary.existsSync()) temporary.deleteSync();
      staging.deleteSync();
    }
  }
}
