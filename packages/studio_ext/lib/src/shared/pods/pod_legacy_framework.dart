import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:studio_ext/src/shared/pods/pod_binary_slices.dart';
import 'package:studio_ext/src/shared/pods/pod_framework_module_map.dart';

/// Re-wraps an old-style vendored `.framework` as an `.xcframework` holding
/// only the arm64 slice this build needs (plan §9.2).
@internal
final class PodLegacyFramework {
  const PodLegacyFramework({
    required this.directoryFactory,
    required this.fileFactory,
  });

  final Directory Function(String) directoryFactory;
  final File Function(String) fileFactory;

  static const _arm64 = 0x0100000c;

  /// Writes `<Name>.xcframework` for [framework] at [destination].
  void wrap({
    required String pod,
    required Directory framework,
    required Directory destination,
    required bool simulator,
  }) {
    final name = path.basenameWithoutExtension(framework.path);
    final binary = fileFactory(path.join(framework.path, name));
    if (!binary.existsSync()) {
      throw FileSystemException('Missing framework binary', binary.path);
    }
    final needed = simulator ? 'ios-arm64-simulator' : 'ios-arm64';
    final slices = _slices(binary.readAsBytesSync());
    final arm64 = slices.where((slice) => slice.cpu == _arm64).firstOrNull;
    final platform = arm64 == null ? null : _platform(arm64.bytes);
    // Objects without a build version predate arm64 simulators: a device.
    if (arm64 == null || (platform ?? 2) != (simulator ? 7 : 2)) {
      throw PodNoSlice(pod, [
        for (final slice in slices)
          '${_cpuName(slice.cpu)} (platform ${_platform(slice.bytes) ?? 'unknown'})',
      ], needed);
    }

    final copy = directoryFactory(
      path.join(destination.path, needed, '$name.framework'),
    )..createSync(recursive: true);
    for (final entity in framework.listSync(
      recursive: true,
      followLinks: false,
    )) {
      final relative = path.relative(entity.path, from: framework.path);
      final target = path.join(copy.path, relative);
      if (entity is Directory) {
        directoryFactory(target).createSync(recursive: true);
      } else if (relative == name) {
        fileFactory(target).writeAsBytesSync(arm64.bytes);
      } else if (entity is File) {
        fileFactory(target).parent.createSync(recursive: true);
        entity.copySync(target);
      }
    }
    PodFrameworkModuleMap(
      directoryFactory: directoryFactory,
      fileFactory: fileFactory,
    ).ensureModuleMap(copy);
    fileFactory(
      path.join(destination.path, 'Info.plist'),
    ).writeAsStringSync(_infoPlist(name, needed, simulator: simulator));
  }

  /// Every architecture of a fat, thin or static-archive binary.
  static List<({int cpu, Uint8List bytes})> _slices(Uint8List bytes) {
    if (bytes.length < 8) throw const FormatException('Not a Mach-O binary');
    final data = ByteData.sublistView(bytes);
    final magic = data.getUint32(0);
    if (magic != 0xcafebabe && magic != 0xcafebabf) {
      final header = _firstObject(bytes);
      if (header == null) throw const FormatException('Not a Mach-O binary');
      return [(cpu: header.getUint32(4, Endian.little), bytes: bytes)];
    }
    final wide = magic == 0xcafebabf;
    final entry = wide ? 32 : 20;
    final count = data.getUint32(4);
    if (count > 32 || 8 + count * entry > bytes.length) {
      throw const FormatException('Invalid universal binary');
    }
    return [
      for (var at = 8; at < 8 + count * entry; at += entry)
        (
          cpu: data.getUint32(at),
          bytes: _range(
            bytes,
            wide ? data.getUint64(at + 8) : data.getUint32(at + 8),
            wide ? data.getUint64(at + 16) : data.getUint32(at + 12),
          ),
        ),
    ];
  }

  static Uint8List _range(Uint8List bytes, int offset, int size) {
    if (offset < 0 || size < 0 || offset + size > bytes.length) {
      throw const FormatException('Invalid universal binary');
    }
    return Uint8List.sublistView(bytes, offset, offset + size);
  }

  /// The Mach-O platform number (2 iOS, 7 iOS simulator); null when unknown.
  static int? _platform(Uint8List bytes) {
    final data = _firstObject(bytes);
    if (data == null || data.lengthInBytes < 32) return null;
    var at = data.getUint32(0, Endian.little) == 0xfeedfacf ? 32 : 28;
    final count = data.getUint32(16, Endian.little);
    for (var i = 0; i < count && at + 12 <= data.lengthInBytes; i++) {
      final command = data.getUint32(at, Endian.little);
      if (command == 0x32) return data.getUint32(at + 8, Endian.little);
      if (command == 0x25) return 2;
      final size = data.getUint32(at + 4, Endian.little);
      if (size < 8) return null;
      at += size;
    }
    return null;
  }

  /// The Mach-O itself, or the first Mach-O member of a static archive.
  static ByteData? _firstObject(Uint8List bytes) {
    bool isObject(int at) {
      if (at + 28 > bytes.length) return false;
      final magic = ByteData.sublistView(bytes).getUint32(at, Endian.little);
      return magic == 0xfeedfacf || magic == 0xfeedface;
    }

    if (isObject(0)) return ByteData.sublistView(bytes);
    if (bytes.length < 8 || latin1.decode(bytes.sublist(0, 8)) != '!<arch>\n') {
      return null;
    }
    var at = 8;
    while (at + 60 <= bytes.length) {
      String field(int from, int to) =>
          latin1.decode(bytes.sublist(at + from, at + to)).trim();
      final size = int.tryParse(field(48, 58));
      if (size == null) return null;
      final name = field(0, 16);
      final skip = name.startsWith('#1/')
          ? int.tryParse(name.substring(3)) ?? 0
          : 0;
      final start = at + 60 + skip;
      if (isObject(start)) return ByteData.sublistView(bytes, start);
      at += 60 + size + (size.isOdd ? 1 : 0);
    }
    return null;
  }

  static String _cpuName(int cpu) => switch (cpu) {
    _arm64 => 'arm64',
    0x01000007 => 'x86_64',
    12 => 'armv7',
    7 => 'i386',
    _ => 'cpu $cpu',
  };

  static String _infoPlist(
    String name,
    String identifier, {
    required bool simulator,
  }) =>
      '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>AvailableLibraries</key>
  <array>
    <dict>
      <key>BinaryPath</key>
      <string>$name.framework/$name</string>
      <key>LibraryIdentifier</key>
      <string>$identifier</string>
      <key>LibraryPath</key>
      <string>$name.framework</string>
      <key>SupportedArchitectures</key>
      <array>
        <string>arm64</string>
      </array>
      <key>SupportedPlatform</key>
      <string>ios</string>
${simulator ? '      <key>SupportedPlatformVariant</key>\n      <string>simulator</string>\n' : ''}    </dict>
  </array>
  <key>CFBundlePackageType</key>
  <string>XFWK</string>
  <key>XCFrameworkFormatVersion</key>
  <string>1.0</string>
</dict>
</plist>
''';
}
