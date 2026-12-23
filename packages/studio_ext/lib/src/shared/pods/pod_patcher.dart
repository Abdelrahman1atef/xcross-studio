import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// One patch applied to a pod's source or header file (§8.9).
@internal
@immutable
final class PodPatchRecord {
  const PodPatchRecord({
    required this.file,
    required this.kind,
    required this.original,
    required this.replacement,
  });

  final String file;
  final String kind;
  final String original;
  final String replacement;

  Map<String, Object?> toJson() => {
    'file': file,
    'kind': kind,
    'original': original,
    'replacement': replacement,
  };
}

/// The header [source] with the podspec's own macros ([defines]) set in it
/// where it uses them, or null when it uses none. They are flags of the
/// target itself, and other targets read its headers too
/// (`#if GPB_USE_PROTOBUF_FRAMEWORK_IMPORTS`, flutter_blue 0.8.0 and its pod
/// Protobuf 3.11.4).
@internal
String? patchHeaderDefines(String source, Map<String, String?> defines) {
  final used = [
    for (final MapEntry(:key, :value) in defines.entries)
      if (RegExp('\\b${RegExp.escape(key)}\\b').hasMatch(source))
        '#ifndef $key\n#define $key ${value ?? '1'}\n#endif\n',
  ];
  return used.isEmpty ? null : '${used.join()}$source';
}

/// Rewrites SWIFT_PACKAGE conditions so converted pods take the CocoaPods branch (§8.9.1).
@internal
final class PodSwiftPackagePatcher {
  const PodSwiftPackagePatcher();

  static const notSwiftPackagePlaceholder = 'XCROSS_POD_NOT_SWIFT_PACKAGE';

  static final RegExp _swiftPackageRegex = RegExp(r'\bSWIFT_PACKAGE\b');

  /// Rewrites `SWIFT_PACKAGE` macros in [content] for [relativePath].
  ({String content, List<PodPatchRecord> patches}) patchContent(
    String content,
    String relativePath,
  ) {
    if (!_swiftPackageRegex.hasMatch(content)) {
      return (content: content, patches: const []);
    }

    final patches = <PodPatchRecord>[];
    final lines = content.split('\n');
    final modifiedLines = <String>[];

    for (final line in lines) {
      if (_swiftPackageRegex.hasMatch(line) &&
          (line.trim().startsWith('#') || line.contains('defined('))) {
        final replaced = line.replaceAll(
          _swiftPackageRegex,
          notSwiftPackagePlaceholder,
        );
        patches.add(
          PodPatchRecord(
            file: relativePath.replaceAll(r'\', '/'),
            kind: 'swift_package_macro',
            original: line.trim(),
            replacement: replaced.trim(),
          ),
        );
        modifiedLines.add(replaced);
      } else {
        modifiedLines.add(line);
      }
    }

    return (content: modifiedLines.join('\n'), patches: patches);
  }

  /// Scans and patches [files] in place, returning all patch records.
  List<PodPatchRecord> patchFiles(
    Iterable<File> files, {
    String? baseDirectory,
    Map<String, String?> headerDefines = const {},
  }) {
    final allPatches = <PodPatchRecord>[];
    for (final file in files) {
      if (!file.existsSync()) continue;
      final text = file.readAsStringSync();
      final relPath = baseDirectory != null
          ? p.relative(file.path, from: baseDirectory)
          : file.path;
      final result = patchContent(text, relPath);
      final defined = p.extension(relPath) == '.swift'
          ? null
          : patchHeaderDefines(result.content, headerDefines);
      if (result.patches.isEmpty && defined == null) continue;
      file.writeAsStringSync(defined ?? result.content);
      allPatches.addAll([
        ...result.patches,
        if (defined != null)
          PodPatchRecord(
            file: relPath.replaceAll(r'\', '/'),
            kind: 'user_target_macro',
            original: '',
            replacement: defined.substring(
              0,
              defined.length - result.content.length,
            ),
          ),
      ]);
    }
    return allPatches;
  }

  /// Writes `xcross-pod.json` metadata file recording all applied patches.
  void writePodMetadata({
    required File metadataFile,
    required String pod,
    required String version,
    required List<PodPatchRecord> patches,
    Map<String, Object?> extra = const {},
  }) {
    metadataFile.parent.createSync(recursive: true);
    final data = {
      'pod': pod,
      'version': version,
      'patches': [for (final p in patches) p.toJson()],
      ...extra,
    };
    metadataFile.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(data),
    );
  }
}
