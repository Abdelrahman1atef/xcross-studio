import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:studio_ext/src/shared/pods/pod_version.dart';

/// Google's shared libraries, published both as pods and as Swift packages.
///
/// Firebase's Swift packages and ML Kit's pods need the same ones. Built from
/// both sources, SwiftPM refuses the graph ("multiple similar targets") or the
/// app gets every Objective-C class twice. The pod is therefore replaced by a
/// package that only points at the Swift package's products (plan §10.2).
@internal
final class PodSwiftPackageTwin {
  const PodSwiftPackageTwin._({
    required this.url,
    required this.identity,
    required this.since,
    required this.products,
    this.defaults,
    this.major,
    this.compatible,
  });

  final String url;

  /// SwiftPM's name for the package: the last part of its URL.
  final String identity;

  /// The first pod version whose Swift package has these products.
  final String since;

  /// Products by subspec; the pod's own name stands for a pod without any.
  final Map<String, String> products;

  /// Subspecs a request without one means; every subspec when null.
  final List<String>? defaults;

  /// The Swift package's major version when it differs from the pod's.
  final int? major;

  /// A later major series the pod's binaries also run with.
  final ({String from, String below, int ios})? compatible;

  static const _twins = <String, PodSwiftPackageTwin>{
    'GoogleUtilities': PodSwiftPackageTwin._(
      url: 'https://github.com/google/GoogleUtilities.git',
      identity: 'GoogleUtilities',
      since: '7.4.0',
      products: {
        'AppDelegateSwizzler': 'GULAppDelegateSwizzler',
        'Environment': 'GULEnvironment',
        'Logger': 'GULLogger',
        'MethodSwizzler': 'GULMethodSwizzler',
        'NSData+zlib': 'GULNSData',
        'Network': 'GULNetwork',
        'Reachability': 'GULReachability',
        'UserDefaults': 'GULUserDefaults',
      },
    ),
    'GoogleDataTransport': PodSwiftPackageTwin._(
      url: 'https://github.com/google/GoogleDataTransport.git',
      identity: 'GoogleDataTransport',
      since: '9.0.1',
      products: {'GoogleDataTransport': 'GoogleDataTransport'},
    ),
    'nanopb': PodSwiftPackageTwin._(
      url: 'https://github.com/firebase/nanopb.git',
      identity: 'nanopb',
      since: '2.30909.0',
      products: {'nanopb': 'nanopb'},
      major: 2,
    ),
    'PromisesObjC': PodSwiftPackageTwin._(
      url: 'https://github.com/google/promises.git',
      identity: 'promises',
      since: '2.0.0',
      products: {'PromisesObjC': 'FBLPromises'},
    ),
    'GTMSessionFetcher': PodSwiftPackageTwin._(
      url: 'https://github.com/google/gtm-session-fetcher.git',
      identity: 'gtm-session-fetcher',
      since: '2.1.0',
      products: {
        'Core': 'GTMSessionFetcherCore',
        'Full': 'GTMSessionFetcherFull',
        'LogView': 'GTMSessionFetcherLogView',
      },
      defaults: ['Full'],
      // ML Kit's pods stop at 3.x and Firebase 13 starts at 4.0. The public
      // headers of 3.5.0 and 5.3.1 differ in nullability and one generic
      // argument only (compared 2026-12-22); 5.x needs iOS 15.
      compatible: (from: '3.0.0', below: '6.0.0', ios: 15),
    ),
  };

  /// The Swift package standing in for [pod] at [version], or null.
  static PodSwiftPackageTwin? of(String pod, String version) {
    final twin = _twins[pod];
    final parsed = PodVersion.tryParse(version);
    if (twin == null || parsed == null || parsed.isPrerelease) return null;
    return parsed.compareTo(PodVersion(twin.since)) < 0 ? null : twin;
  }

  /// The product dependents link. Not the pod's module name: SwiftPM wants
  /// product and target names to be unique across the graph.
  static String productName(String pod) =>
      '${pod.replaceAll(RegExp('[^A-Za-z0-9_]'), '_')}_xcross_twin';

  /// The `Package.swift` pointing at the Swift package's products.
  String manifest({
    required String pod,
    required String version,
    required Set<String> subspecs,
    required String iosDeploymentTarget,
  }) {
    // `GoogleUtilities/Logger` and `Logger` both name the subspec.
    final wanted = {
      for (final subspec in subspecs)
        subspec.startsWith('$pod/')
            ? subspec.substring(pod.length + 1)
            : subspec,
    }..remove(pod);
    final names = wanted.isEmpty ? [...?defaults] : wanted.toList();
    final linked = {
      for (final name in names.isEmpty ? products.keys : names)
        // `Privacy` and the like carry no code, so no product.
        ?products[name.split('/').first],
    }.toList()..sort();
    final name = productName(pod);
    return '''
// swift-tools-version: 5.9
// xcross: pod-converter v1
import PackageDescription

let package = Package(
    name: ${jsonEncode('pod-$pod')},
    platforms: [.iOS(${jsonEncode(iosDeploymentTarget)})],
    products: [.library(name: ${jsonEncode(name)}, targets: [${jsonEncode(name)}])],
    dependencies: [
        .package(url: ${jsonEncode(url)}, ${_requirement(version, iosDeploymentTarget)}),
    ],
    targets: [
        .target(
            name: ${jsonEncode(name)},
            dependencies: [
${[for (final product in linked) '                .product(name: ${jsonEncode(product)}, package: ${jsonEncode(identity)}),'].join('\n')}
            ],
            path: "Sources/$name"
        ),
    ]
)
''';
  }

  String _requirement(String version, String iosDeploymentTarget) {
    final from = jsonEncode(packageVersion(version));
    final wider = compatible;
    final ios = int.tryParse(iosDeploymentTarget.split('.').first) ?? 0;
    final widens =
        wider != null &&
        ios >= wider.ios &&
        PodVersion(version).compareTo(PodVersion(wider.from)) >= 0 &&
        PodVersion(version).compareTo(PodVersion(wider.below)) < 0;
    return widens ? '$from..<${jsonEncode(wider.below)}' : 'from: $from';
  }

  /// The lowest Swift package version accepted for the pod's [version].
  ///
  /// The patch is dropped: not every pod patch has a Swift package tag
  /// (GoogleDataTransport 9.4.1 has none), and `from:` still picks the newest.
  String packageVersion(String version) {
    final numbers = PodVersion(version).segments.cast<int>().toList();
    if (major != null) numbers[0] = major!;
    return '${numbers[0]}.${numbers.length > 1 ? numbers[1] : 0}.0';
  }
}
