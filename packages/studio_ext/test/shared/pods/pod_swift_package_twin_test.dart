import 'package:studio_ext/src/shared/pods/pod_swift_package_twin.dart';
import 'package:test/test.dart';

void main() {
  String manifest(
    String pod,
    String version,
    Set<String> subspecs, {
    String ios = '15.5',
  }) => PodSwiftPackageTwin.of(pod, version)!.manifest(
    pod: pod,
    version: version,
    subspecs: subspecs,
    iosDeploymentTarget: ios,
  );

  test('AC-046-19 only the chosen subspecs are linked', () {
    final text = manifest('GoogleUtilities', '8.1.5', {
      'GoogleUtilities/Logger',
      'NSData+zlib',
      'Privacy',
    });
    expect(text, contains('from: "8.1.0"'));
    expect(text, contains('"GULLogger"'));
    expect(text, contains('"GULNSData"'));
    expect(text, isNot(contains('GULNetwork')));
    expect(text, isNot(contains('Privacy')));
  });

  test('AC-046-19 nanopb follows the Swift package numbering', () {
    expect(manifest('nanopb', '3.30910.0', {}), contains('from: "2.30910.0"'));
  });

  test('AC-046-19 a pod patch without a Swift package tag still resolves', () {
    expect(
      manifest('GoogleDataTransport', '9.4.1', {}),
      contains('from: "9.4.0"'),
    );
  });

  test('AC-046-19 a bare GTMSessionFetcher means its default subspec', () {
    final text = manifest('GTMSessionFetcher', '3.5.0', {});
    expect(text, contains('"GTMSessionFetcherFull"'));
    expect(text, isNot(contains('GTMSessionFetcherLogView')));
  });

  test(
    'AC-046-19 the fetcher spans the majors ML Kit and Firebase ask for',
    () {
      expect(
        manifest('GTMSessionFetcher', '3.5.0', {'Core'}),
        contains('"3.5.0"..<"6.0.0"'),
      );
      expect(
        manifest('GTMSessionFetcher', '3.5.0', {'Core'}, ios: '13.0'),
        contains('from: "3.5.0"'),
      );
      expect(
        manifest('GTMSessionFetcher', '2.3.0', {'Core'}),
        contains('from: "2.3.0"'),
      );
    },
  );

  test('AC-046-19 other pods and older versions are still converted', () {
    expect(PodSwiftPackageTwin.of('Braintree', '6.0.0'), isNull);
    expect(PodSwiftPackageTwin.of('PromisesObjC', '1.2.12'), isNull);
    expect(PodSwiftPackageTwin.of('GoogleUtilities', 'odd'), isNull);
  });
}
