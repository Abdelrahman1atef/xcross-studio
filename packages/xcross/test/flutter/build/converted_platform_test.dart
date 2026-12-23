import 'package:test/test.dart';
import 'package:xcross/src/shared/flutter/swiftpm/plugin_overlay.dart';

void main() {
  const marker = '// xcross: pod-converter v1\n';
  String raise(String manifest, String target) =>
      SwiftPmPluginOverlay.raiseConvertedPlatform(manifest, target);

  test('AC-046-2 a converted draft follows an app with a higher iOS', () {
    expect(
      raise('${marker}platforms: [.iOS("8.0")],', '15.5'),
      '${marker}platforms: [.iOS("15.5")],',
    );
    expect(raise('$marker.iOS(.v15)', '16.0'), '$marker.iOS("16.0")');
    expect(raise('$marker.iOS("9.0")', '15.0'), '$marker.iOS("15.0")');
  });

  test('AC-046-23 other manifests and higher minimums are unchanged', () {
    for (final manifest in [
      'platforms: [.iOS("8.0")],',
      '$marker.iOS("16.0")',
      '$marker.iOS("15.5")',
    ]) {
      expect(raise(manifest, '15.5'), manifest);
    }
  });
}
