import 'dart:io';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;

@internal
final class UnsafePodArchive implements Exception {
  const UnsafePodArchive(this.entry);
  final String entry;
  @override
  String toString() => 'Unsafe pod archive entry: $entry';
}

@internal
final class PodLfsPointer implements Exception {
  const PodLfsPointer(this.entry);
  final String entry;
  @override
  String toString() => 'Git LFS object required: $entry';
}

/// Extracts a pod source archive into a staging folder before publishing it.
@internal
final class PodArchive {
  const PodArchive({required this.directoryFactory, required this.fileFactory});

  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;

  Future<void> extract(
    List<int> bytes,
    String type,
    Directory destination, {
    bool flatten = false,
  }) async {
    final archive = switch (type) {
      'zip' => ZipDecoder().decodeBytes(bytes),
      'tar' => TarDecoder().decodeBytes(bytes),
      'tgz' || 'tar.gz' => TarDecoder().decodeBytes(
        const GZipDecoder().decodeBytes(bytes),
      ),
      'tbz' ||
      'tar.bz2' => TarDecoder().decodeBytes(BZip2Decoder().decodeBytes(bytes)),
      'txz' ||
      'tar.xz' => TarDecoder().decodeBytes(XZDecoder().decodeBytes(bytes)),
      _ => throw ArgumentError.value(type, 'type', 'Unsupported pod archive'),
    };
    final entries = archive.files
        .where((entry) => !_otherPlatform(entry.name))
        .toList();
    final prefix = flatten
        ? _singleRoot(entries.map((entry) => entry.name))
        : null;
    final staging = directoryFactory(
      '${destination.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    await staging.create(recursive: true);
    try {
      final links = <(String, String)>[];
      for (final entry in entries) {
        final name = prefix == null
            ? entry.name
            : entry.name == prefix.substring(0, prefix.length - 1)
            ? ''
            : entry.name.substring(prefix.length);
        if (name.isEmpty) continue;
        final relative = validateName(name);
        final target = path.join(staging.path, relative);
        if (entry.isSymbolicLink) {
          links.add((relative, entry.symbolicLink!));
          continue;
        }
        if (!entry.isFile) {
          await directoryFactory(target).create(recursive: true);
          continue;
        }
        await directoryFactory(path.dirname(target)).create(recursive: true);
        final content = entry.content as List<int>;
        if (_lfsPointer(content)) {
          throw PodLfsPointer(name);
        }
        await fileFactory(target).writeAsBytes(content);
      }
      // Links become copies. A framework bundle links folders
      // (`Headers -> Versions/Current/Headers`, `Current -> A`), and links
      // may point at other links, so they are resolved in rounds; a link
      // that leaves the archive or never resolves is refused.
      var pending = links;
      while (pending.isNotEmpty) {
        final unresolved = <(String, String)>[];
        for (final (name, link) in pending) {
          final target = path.normalize(path.join(path.dirname(name), link));
          final safeTarget = validateName(target);
          final source = path.join(staging.path, safeTarget);
          final copy = path.join(staging.path, name);
          if (fileFactory(source).existsSync()) {
            await fileFactory(copy).parent.create(recursive: true);
            await fileFactory(source).copy(copy);
          } else if (directoryFactory(source).existsSync()) {
            await _copyDirectory(source, copy);
          } else {
            unresolved.add((name, link));
          }
        }
        if (unresolved.length == pending.length) {
          throw UnsafePodArchive(unresolved.first.$1);
        }
        pending = unresolved;
      }
      if (destination.existsSync()) {
        await staging.delete(recursive: true);
      } else {
        await staging.rename(destination.path);
      }
    } on Object {
      if (staging.existsSync()) await staging.delete(recursive: true);
      rethrow;
    }
  }

  String validateName(String name) {
    final normalized = name.replaceAll(String.fromCharCode(92), '/');
    if (normalized.startsWith('/') ||
        RegExp('^[a-zA-Z]:').hasMatch(normalized)) {
      throw UnsafePodArchive(name);
    }
    final segments = normalized
        .split('/')
        .where((segment) => segment.isNotEmpty && segment != '.')
        .toList();
    if (segments.isEmpty ||
        segments.any((segment) {
          final trimmed = segment.replaceAll(RegExp(r'[. ]+$'), '');
          return trimmed.isEmpty || segment.contains(':');
        })) {
      throw UnsafePodArchive(name);
    }
    return path.joinAll(segments);
  }

  String? _singleRoot(Iterable<String> names) {
    final roots = names
        .map(
          (name) =>
              name.replaceAll(String.fromCharCode(92), '/').split('/').first,
        )
        .toSet();
    return roots.length == 1 ? '${roots.single}/' : null;
  }

  Future<void> _copyDirectory(String from, String to) async {
    await directoryFactory(to).create(recursive: true);
    for (final entity in directoryFactory(from).listSync(recursive: true)) {
      final target = path.join(to, path.relative(entity.path, from: from));
      if (entity is Directory) {
        await directoryFactory(target).create(recursive: true);
      } else if (entity is File) {
        await fileFactory(target).parent.create(recursive: true);
        await fileFactory(entity.path).copy(target);
      }
    }
  }

  bool _otherPlatform(String name) =>
      name.toLowerCase().contains('.xcframework/macos-') ||
      // Mac Catalyst slices are versioned macOS-style bundles, never used by
      // an iOS build (found with ObjectBox 5.3.0, 2026-12-21).
      RegExp(
        r'\.xcframework/[^/]*-maccatalyst/',
      ).hasMatch(name.toLowerCase()) ||
      name.toLowerCase().contains('.xcframework/tvos-') ||
      name.toLowerCase().contains('.xcframework/watchos-') ||
      name.toLowerCase().contains('.xcframework/xros-');

  bool _lfsPointer(List<int> content) {
    const marker = 'version https://git-lfs.github.com/spec/v1';
    if (content.length < marker.length || content.length > 1024) return false;
    for (var i = 0; i < marker.length; i++) {
      if (content[i] != marker.codeUnitAt(i)) return false;
    }
    return true;
  }
}
