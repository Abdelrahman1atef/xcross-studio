import 'package:meta/meta.dart';

const _nativeExtensions = {'m', 'mm', 'c', 'cc', 'cpp', 'cxx'};

/// Classifies a pod's consumer attributes as `binary`, `objc`, `swift` or
/// `mixed` (plan §3.4). Brace globs such as `*.{h,m,swift}` are expanded so a
/// mixed pod is not mistaken for an Objective-C one, and vendored binaries
/// whose `source_files` only list headers stay `binary`.
@internal
String podKindOf(Map<String, Object?> attributes) {
  final extensions = <String>{};
  var unknown = false;
  for (final pattern in _strings(attributes['source_files'])) {
    final name = pattern.split('/').last.toLowerCase();
    final dot = name.lastIndexOf('.');
    if (dot < 0) {
      unknown = true;
      continue;
    }
    final extension = name.substring(dot + 1);
    if (extension.startsWith('{') && extension.endsWith('}')) {
      extensions.addAll(
        extension
            .substring(1, extension.length - 1)
            .split(',')
            .map((part) => part.trim()),
      );
    } else {
      extensions.add(extension);
    }
  }
  final swift = extensions.contains('swift');
  final native = extensions.any(_nativeExtensions.contains);
  final vendored =
      attributes['vendored_frameworks'] != null ||
      attributes['vendored_libraries'] != null;
  if (swift && native) return 'mixed';
  if (swift) return 'swift';
  if (native) return 'objc';
  if (vendored) return 'binary';
  if (unknown || extensions.isNotEmpty) return 'objc';
  return 'binary';
}

List<String> _strings(Object? value) => switch (value) {
  final String string => [string],
  final List<Object?> values => [for (final value in values) '$value'],
  _ => const [],
};
