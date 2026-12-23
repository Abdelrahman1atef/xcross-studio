// studio: 006 — `xcross plugin list|shim`: podspec → Package.swift draft.
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:cli_kit/shared/errors/errors.dart';
import 'package:path/path.dart' as p;
import 'package:studio_ext/shared/plugins/plugin_command.dart';
import 'package:studio_ext/src/shared/plugins/package_swift_draft.dart';
import 'package:studio_ext/src/shared/plugins/podspec.dart';
import 'package:studio_ext/src/shared/pods/pod_patcher.dart';
import 'package:test/test.dart';

import '../../support/test_file_system.dart';

const _objcPodspec = '''
#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
#
Pod::Spec.new do |s|
  s.name             = 'legacy_maps'
  s.version          = '0.0.1'
  s.summary          = 'A plugin # with a hash in a string'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.public_header_files = 'Classes/**/*.h'
  s.dependency 'Flutter'
  s.dependency 'GoogleMaps', '~> 8.4'
  s.dependency 'Google-Maps-iOS-Utils', '~> 5.0.0'
  s.dependency 'SomeVendorSDK'
  s.frameworks = 'CoreLocation', 'UIKit'
  s.libraries = 'z'
  s.platform = :ios, '12.0'
  s.osx.dependency 'FlutterMacOS'
  s.resource_bundles = {'legacy_maps_privacy' => ['Resources/PrivacyInfo.xcprivacy']}
end
''';

const _mixedPodspec = '''
Pod::Spec.new do |spec|
  spec.name = "old_swift_plugin"
  spec.version = "1.2.0"
  spec.source_files = ['Classes/**/*.{h,m}', 'Classes/**/*.swift']
  spec.dependency "Flutter"
  spec.dependency "PusherSwift", ">= 10.1"
  spec.ios.deployment_target = "11.0"
  spec.swift_version = "5.0"
end
''';

void main() {
  test('AC-046-7 a draft keeps the macros its podspec sets', () {
    final spec = Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'blue'
  s.source_files = 'Classes/**/*'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'VALID_ARCHS[sdk=iphonesimulator*]' => 'x86_64', 'GCC_PREPROCESSOR_DEFINITIONS' => '\$(inherited) USE_FRAMEWORKS=1 PLAIN', }
end
''');
    expect(spec.defines, {'USE_FRAMEWORKS': '1', 'PLAIN': null});

    final manifest = draftPackageSwift(
      plugin: 'blue',
      spec: spec,
      files: ['Classes/Blue.h', 'Classes/Blue.m'],
    ).text;
    expect(manifest, contains('.define("USE_FRAMEWORKS", to: "1")'));
    expect(manifest, contains('.define("PLAIN")'));

    // Other targets read the plugin's headers without those flags.
    expect(
      patchHeaderDefines('#if USE_FRAMEWORKS\n#endif\n', spec.defines),
      '#ifndef USE_FRAMEWORKS\n#define USE_FRAMEWORKS 1\n#endif\n'
      '#if USE_FRAMEWORKS\n#endif\n',
    );
    expect(patchHeaderDefines('@class Blue;\n', spec.defines), isNull);
  });

  test('AC-046-23 converted pod draft carries marker and local package', () {
    final draft = draftPackageSwift(
      plugin: 'example',
      spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'example'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.dependency 'ObjectBox', '= 5.3.0'
end
'''),
      files: const ['Classes/Example.m'],
      convertedPods: const {'ObjectBox': 'ObjectBox'},
    );
    expect(draft.text, contains('// xcross: pod-converter v1'));
    expect(
      draft.text,
      contains('.package(name: "pod-ObjectBox", path: "../pod-ObjectBox")'),
    );
    expect(
      draft.text,
      contains('.product(name: "ObjectBox", package: "pod-ObjectBox")'),
    );
    expect(draft.text, isNot(contains("TODO: pod 'ObjectBox")));
  });
  test("AC-046-8 a plugin's Swift code sees a mixed pod's Swift half", () {
    expect(
      patchSwiftHalfImports('import UIKit\nimport Braintree\nlet a = 1\n', [
        'Braintree',
      ]),
      'import UIKit\nimport Braintree\n#if canImport(Braintree_swift)\n'
      'import Braintree_swift\n#endif\nlet a = 1\n',
    );
    expect(
      patchSwiftHalfImports('import BraintreeDropIn\n', ['Braintree']),
      isNull,
    );
  });
  test('AC-046-27 sibling plugin dependency links by relative path', () {
    final draft = draftPackageSwift(
      plugin: 'google_mlkit_text_recognition',
      spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'google_mlkit_text_recognition'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.dependency 'google_mlkit_commons'
end
'''),
      files: const ['Classes/TextRecognizer.m'],
      siblingPlugins: const {'google_mlkit_commons'},
    );
    expect(
      draft.text,
      contains(
        '.package(name: "google_mlkit_commons", path: "../google_mlkit_commons")',
      ),
    );
    expect(
      draft.text,
      contains(
        '.product(name: "google-mlkit-commons", package: "google_mlkit_commons")',
      ),
    );
    expect(draft.text, isNot(contains("TODO: pod 'google_mlkit_commons")));
    expect(
      patchFlatHeaderImports(
        '#import <google_mlkit_commons/GoogleMlKitCommonsPlugin.h>\n',
        draft.flatHeaderModules,
      ),
      '@import google_mlkit_commons;\n',
    );
  });
  group('AC-006-8 podspec parsing', () {
    test('declarative forms are read; macOS lines and comments ignored', () {
      final spec = Podspec.parse(_objcPodspec);
      expect(spec.name, 'legacy_maps');
      expect(spec.version, '0.0.1');
      expect(spec.sourceFiles, ['Classes/**/*']);
      expect(spec.publicHeaderFiles, ['Classes/**/*.h']);
      expect(spec.dependencies.map((d) => '$d'), [
        'Flutter',
        'GoogleMaps (~> 8.4)',
        'Google-Maps-iOS-Utils (~> 5.0.0)',
        'SomeVendorSDK',
      ]);
      expect(spec.frameworks, ['CoreLocation', 'UIKit']);
      expect(spec.libraries, ['z']);
      expect(spec.deploymentTarget, '12.0');
      expect(spec.resourceBundles, {
        'legacy_maps_privacy': ['Resources/PrivacyInfo.xcprivacy'],
      });

      final mixed = Podspec.parse(_mixedPodspec);
      expect(mixed.name, 'old_swift_plugin');
      expect(mixed.version, '1.2.0', reason: 'swift_version is not version');
      expect(mixed.sourceFiles, ['Classes/**/*.{h,m}', 'Classes/**/*.swift']);
      expect(mixed.deploymentTarget, '11.0');
      expect(mixed.dependencies.last.requirement, '>= 10.1');
    });

    test(
      'AC-046-18 merges own subspecs into the plugin podspec (stripe_ios)',
      () {
        final spec = Podspec.parse('''
Pod::Spec.new do |s|
  s.name             = 'stripe_ios'
  s.version          = '0.0.1'
  s.summary          = 'Stripe iOS plugin'
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.dependency 'stripe_ios/stripe_objc'

  s.subspec 'stripe_objc' do |ss|
    ss.source_files = 'stripe-objc/**/*.{h,m}'
    ss.dependency 'Stripe', '~> 23.0'
    ss.frameworks = 'Security'
  end
end
''');

        expect(spec.name, 'stripe_ios');
        expect(spec.sourceFiles, ['Classes/**/*', 'stripe-objc/**/*.{h,m}']);
        expect(spec.frameworks, ['Security']);
        // Internal dependency 'stripe_ios/stripe_objc' is resolved and dropped,
        // and external 'Stripe' dependency from the subspec is merged.
        expect(spec.dependencies.map((d) => d.name), ['Flutter', 'Stripe']);
        expect(spec.dependencies.last.requirement, '~> 23.0');
      },
    );

    test('AC-046-4 a requirement kept in a variable is read', () {
      final spec = Podspec.parse("""
stripe_version = '~> 23.30.0'
Pod::Spec.new do |s|
  s.name = 'stripe_ios'
  s.dependency 'Stripe', stripe_version
  s.dependency 'StripeCore', unknown_version
end
""");
      expect(
        [for (final pod in spec.dependencies) (pod.name, pod.requirement)],
        [('Stripe', '~> 23.30.0'), ('StripeCore', null)],
      );
    });

    test('CocoaPods requirements map to SwiftPM requirements', () {
      expect(swiftRequirement('~> 8.4'), '.upToNextMajor(from: "8.4.0")');
      expect(swiftRequirement('~> 5.0.0'), '.upToNextMinor(from: "5.0.0")');
      expect(swiftRequirement('>= 10.1'), 'from: "10.1.0"');
      expect(swiftRequirement('2.3'), 'exact: "2.3.0"');
      expect(swiftRequirement(null), contains('TODO'));
      // No version in the podspec: the known package's own (a client app's
      // `from: "1.0.0"` SDWebImage clashed with file_picker's 5.x).
      expect(
        swiftRequirement(
          null,
          defaultVersion: knownPackageFor('SDWebImage')!.defaultVersion,
        ),
        'from: "5.0.0"',
      );
      expect(
        swiftRequirement('~> 5.1', defaultVersion: '9.0'),
        contains('5.1'),
      );
      for (final (pod, product) in [
        ('Mantle', 'Mantle'),
        ('SDWebImageWebPCoder', 'SDWebImageWebPCoder'),
      ]) {
        expect(knownPackageFor(pod)?.product, product);
        expect(knownPackageFor(pod)?.defaultVersion, isNotNull);
      }
      expect(
        knownPackageFor('Firebase/Messaging')?.product,
        'FirebaseMessaging',
      );
      expect(knownPackageFor('FirebaseCore')?.package, 'firebase-ios-sdk');
      expect(knownPackageFor('SomeVendorSDK'), isNull);
    });

    test(
      'AC-046-17 Duplicate rule: infrastructure pods map to their remote Swift packages',
      () {
        expect(
          knownPackageFor('GoogleUtilities/Environment')?.product,
          'GULEnvironment',
        );
        expect(knownPackageFor('GoogleUtilities/Logger')?.product, 'GULLogger');
        expect(
          knownPackageFor('GoogleUtilities/UserDefaults')?.product,
          'GULUserDefaults',
        );
        expect(
          knownPackageFor('GoogleDataTransport')?.product,
          'GoogleDataTransport',
        );
        expect(knownPackageFor('PromisesObjC')?.product, 'FBLPromises');
        expect(
          knownPackageFor('GTMSessionFetcher/Core')?.product,
          'GTMSessionFetcherCore',
        );
        expect(knownPackageFor('nanopb')?.package, 'nanopb');

        // Nanopb 3.x -> 2.x version mapping
        final draft = draftPackageSwift(
          plugin: 'my_plugin',
          spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'my_plugin'
  s.source_files = 'Classes/**/*'
  s.dependency 'nanopb', '~> 3.30910'
end
'''),
          files: const ['Classes/A.m'],
        );

        expect(
          draft.text,
          contains(
            '.package(url: "https://github.com/firebase/nanopb", .upToNextMajor(from: "2.30910.0"))',
          ),
        );
        expect(
          draft.text,
          contains('.product(name: "nanopb", package: "nanopb")'),
        );
      },
    );

    // flutter_facebook_auth (a client app, 2026-11-04): "no such module
    // 'FBSDKLoginKit'". The Swift package's products have other names, and it
    // needs a newer iOS than the podspec's, which SwiftPM refuses.
    test('Facebook pods use the facebook-ios-sdk products and raise the '
        'iOS minimum to what the package needs', () {
      final draft = draftPackageSwift(
        plugin: 'flutter_facebook_auth',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'flutter_facebook_auth'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.dependency 'FBSDKLoginKit', '18.0.2'
  s.dependency 'FBSDKCoreKit', '18.0.2'
  s.platform = :ios, '11.0'
end
'''),
        files: const ['Classes/FacebookAuth.swift'],
      );
      expect(draft.text, contains('platforms: [.iOS("12.0")]'));
      expect(
        RegExp('facebook-ios-sdk"').allMatches(draft.text).length,
        3,
        reason: 'one package line, two products',
      );
      expect(
        draft.text,
        contains(
          '.package(url: "https://github.com/facebook/facebook-ios-sdk", '
          'exact: "18.0.2")',
        ),
      );
      expect(
        draft.text,
        contains(
          '.product(name: "FacebookLogin", package: "facebook-ios-sdk")',
        ),
      );
      expect(
        draft.text,
        contains('.product(name: "FacebookCore", package: "facebook-ios-sdk")'),
      );
      expect(draft.text, isNot(contains('TODO')));
    });

    // A client app's TikTok bridge (2026-11-15): "A build leaves out the
    // native code of <plugin>: no Swift package is known for
    // TikTokBusinessSDK".
    test('TikTokBusinessSDK uses the official tiktok-business-ios-sdk '
        'package', () {
      final draft = draftPackageSwift(
        plugin: 'tiktok_bridge',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'tiktok_bridge'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.dependency 'TikTokBusinessSDK', '1.7.2'
  s.platform = :ios, '11.0'
  s.libraries = 'c++'
end
'''),
        files: const [
          'Classes/TikTokBridgePlugin.m',
          'Classes/TikTokBridgePlugin.h',
        ],
      );
      expect(
        draft.text,
        contains(
          '.package(url: "https://github.com/tiktok/tiktok-business-ios-sdk", '
          'exact: "1.7.2")',
        ),
      );
      expect(
        draft.text,
        contains(
          '.product(name: "TikTokBusinessSDK", '
          'package: "tiktok-business-ios-sdk")',
        ),
      );
      expect(draft.text, contains('platforms: [.iOS("12.0")]'));
      expect(draft.text, contains('.linkedLibrary("c++")'));
      expect(draft.text, isNot(contains('TODO')));
      expect(draft.moduleRenames, isEmpty);
      expect(
        swiftRequirement(
          null,
          defaultVersion: knownPackageFor('TikTokBusinessSDK')!.defaultVersion,
        ),
        'from: "1.7.0"',
      );
    });

    test('a release older than the first Swift package is left out, not '
        'drafted into a package SwiftPM cannot resolve', () {
      expect(requirementReaches(null, '1.3.4'), isTrue);
      expect(requirementReaches('1.7.2', '1.3.4'), isTrue);
      expect(requirementReaches('1.3.4', '1.3.4'), isTrue);
      expect(requirementReaches('1.2.0', '1.3.4'), isFalse);
      expect(requirementReaches('= 1.2', '1.3.4'), isFalse);
      // ~> 6.3 allows every 6.x; ~> 6.0.3 only 6.0.x.
      expect(requirementReaches('~> 6.3', '6.21.0'), isTrue);
      expect(requirementReaches('~> 5.9', '6.21.0'), isFalse);
      expect(requirementReaches('~>6.0.3', '5.0.0'), isTrue);
      expect(requirementReaches('~> 1.2.1', '1.3.4'), isFalse);
      expect(requirementReaches('>= 1.0', '1.3.4'), isTrue);

      expect(swiftPackageFor('TikTokBusinessSDK', '1.2.0'), isNull);
      expect(swiftPackageFor('TikTokBusinessSDK', '1.7.2'), isNotNull);
      expect(swiftPackageFor('Kingfisher', '1.0.0'), isNotNull);

      final draft = draftPackageSwift(
        plugin: 'old_tiktok',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.source_files = 'Classes/**/*'
  s.dependency 'TikTokBusinessSDK', '1.2.0'
end
'''),
        files: const ['Classes/Plugin.m'],
      );
      expect(draft.text, contains('TODO'));
      expect(draft.text, isNot(contains('tiktok-business-ios-sdk')));
    });

    // The most used pub.dev plugins that still ship only a podspec
    // (2026-11-15): each pod maps to the vendor's own Swift package.
    test("popular podspec-only plugins get their vendors' Swift "
        'packages', () {
      String draftFor(String pod, String? version, {String ios = '13.0'}) =>
          draftPackageSwift(
            plugin: 'p',
            spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.source_files = 'Classes/**/*'
  s.dependency '$pod'${version == null ? '' : ", '$version'"}
  s.platform = :ios, '$ios'
end
'''),
            files: const ['Classes/Plugin.swift'],
          ).text;

      for (final (pod, version, package, requirement, product) in [
        (
          'OrderedSet',
          '~>6.0.3',
          'https://github.com/Weebly/OrderedSet',
          '.upToNextMinor(from: "6.0.3")',
          '.product(name: "OrderedSet", package: "OrderedSet")',
        ),
        (
          'PhoneNumberKit/PhoneNumberKitCore',
          '3.8.0',
          'https://github.com/marmelroy/PhoneNumberKit',
          'exact: "3.8.0"',
          '.product(name: "PhoneNumberKit", package: "PhoneNumberKit")',
        ),
        (
          'libwebp',
          null,
          'https://github.com/SDWebImage/libwebp-Xcode',
          'from: "1.1.0"',
          '.product(name: "libwebp", package: "libwebp-Xcode")',
        ),
        (
          'JWTDecode',
          '4.0.0',
          'https://github.com/auth0/JWTDecode.swift',
          'exact: "4.0.0"',
          '.product(name: "JWTDecode", package: "JWTDecode.swift")',
        ),
        (
          'IOSSecuritySuite',
          null,
          'https://github.com/securing/IOSSecuritySuite',
          'from: "2.0.0"',
          '.product(name: "IOSSecuritySuite", package: "IOSSecuritySuite")',
        ),
        (
          'Instabug',
          '16.0.3',
          'https://github.com/Instabug/Instabug-SP',
          'exact: "16.0.3"',
          '.product(name: "Instabug", package: "Instabug-SP")',
        ),
        (
          'AppLovinSDK',
          '13.6.3',
          'https://github.com/AppLovin/AppLovin-MAX-Swift-Package',
          'exact: "13.6.3"',
          '.product(name: "AppLovinSDK", '
              'package: "AppLovin-MAX-Swift-Package")',
        ),
        (
          'FBAudienceNetwork',
          '~> 6.3',
          'https://github.com/facebook/FBAudienceNetwork',
          '.upToNextMajor(from: "6.3.0")',
          '.product(name: "FBAudienceNetwork", package: "FBAudienceNetwork")',
        ),
        (
          'WebRTC-SDK',
          '137.7151.04',
          'https://github.com/webrtc-sdk/Specs',
          'exact: "137.7151.04"',
          '.product(name: "WebRTC", package: "Specs")',
        ),
        (
          'WeScan',
          null,
          'https://github.com/WeTransfer/WeScan',
          'from: "3.0.0"',
          '.product(name: "WeScan", package: "WeScan")',
        ),
      ]) {
        final text = draftFor(pod, version);
        expect(text, contains('.package(url: "$package", $requirement)'));
        expect(text, contains(product), reason: pod);
        expect(text, isNot(contains('TODO')), reason: pod);
      }
      // Meta's package needs iOS 15.
      expect(
        draftFor('FBAudienceNetwork', '~> 6.3'),
        contains('platforms: [.iOS("15.0")]'),
      );
      // An exact pin from before the Swift package stays out.
      expect(draftFor('FBAudienceNetwork', '6.3.0'), contains('TODO'));
    });

    // Older versions of plugins that now ship Package.swift: the pods map to
    // what the plugins' own Package.swift uses.
    test('AC-046-13 files of a requires_arc = false subspec build in their own '
        'target without ARC (flutter_blue)', () {
      final spec = Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'blue'
  s.source_files = 'Classes/**/*', 'gen/**/*'
  s.public_header_files = 'Classes/**/*.h', 'gen/**/*.h'
  s.subspec "Protos" do |ss|
    ss.source_files = "gen/*.pbobjc.{h,m}"
    ss.requires_arc = false
  end
end
''');
      final draft = draftPackageSwift(
        plugin: 'blue',
        spec: spec,
        files: const [
          'Classes/BluePlugin.h',
          'Classes/BluePlugin.m',
          'gen/Blue.pbobjc.h',
          'gen/Blue.pbobjc.m',
        ],
      );
      final [_, noArc, main] = draft.text.split('        .target(');
      expect(noArc, contains('name: "blue_noarc"'));
      expect(noArc, contains('"gen/Blue.pbobjc.m"'));
      expect(noArc, contains('.unsafeFlags(["-fno-objc-arc"])'));
      expect(noArc, contains('publicHeadersPath: "blue_noarc"'));
      expect(draft.generatedFiles.keys, contains('blue_noarc/blue_noarc.h'));
      expect(main, contains('name: "blue"'));
      expect(main, contains('"blue_noarc"'));
      expect(main, isNot(contains('-fno-objc-arc')));

      final whole = draftPackageSwift(
        plugin: 'old',
        spec: Podspec.parse(
          "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
          '  s.requires_arc = false\nend\n',
        ),
        files: const ['Classes/Old.h', 'Classes/Old.m'],
      );
      expect(whole.text, contains('.unsafeFlags(["-fno-objc-arc"])'));
      expect(whole.text, isNot(contains('_noarc')));
    });

    test("SDK pods of older plugin versions map like the plugins' own "
        'Package.swift', () {
      String draftFor(List<String> pods) => draftPackageSwift(
        plugin: 'p',
        spec: Podspec.parse(
          [
            'Pod::Spec.new do |s|',
            "  s.source_files = 'Classes/**/*'",
            ...pods.map((pod) => '  s.dependency $pod'),
            'end',
          ].join('\n'),
        ),
        files: const ['Classes/Plugin.m'],
      ).text;

      for (final (pod, product) in [
        ("'TOCropViewController', '~> 2.6.1'", 'TOCropViewController'),
        ("'CryptoSwift'", 'CryptoSwift'),
        ("'GoogleSignIn', '~> 7.1'", 'GoogleSignIn'),
        ("'Google-Mobile-Ads-SDK', '~> 11.2.0'", 'GoogleMobileAds'),
        ("'AppAuth', '1.7.5'", 'AppAuth'),
        ("'PurchasesHybridCommon', '13.5.2'", 'PurchasesHybridCommon'),
        ("'Intercom'", 'Intercom'),
        ("'CleverTap-iOS-SDK', '6.2.1'", 'CleverTapSDK'),
        ("'Mixpanel-swift', '4.2.0'", 'Mixpanel'),
        ("'BrazeKit', '~> 9.0.0'", 'BrazeKit'),
        ("'SwiftProtobuf', '~> 1.0'", 'SwiftProtobuf'),
      ]) {
        final text = draftFor([pod]);
        expect(text, contains('.product(name: "$product"'), reason: pod);
        expect(text, isNot(contains('TODO')), reason: pod);
      }
      expect(
        draftFor(["'Intercom'"]),
        contains(
          '.package(url: "https://github.com/intercom/intercom-ios-sp", '
          'from: "19.0.0")',
        ),
      );

      // Packages whose headers are not in a <Module>/ folder: image_cropper
      // 8.0.2 failed on `#import <TOCropViewController/…>` (probe build).
      for (final pod in [
        'TOCropViewController',
        'AppAuth',
        'CleverTap-iOS-SDK',
      ]) {
        expect(knownPackageFor(pod)!.flatHeaders, isTrue, reason: pod);
      }

      // The Main and Strict subspecs are one product.
      final appsFlyer = draftFor([
        "'AppsFlyerFramework/Main', '6.15.3'",
        "'AppsFlyerFramework/Strict', '6.15.3'",
      ]);
      expect(RegExp('name: "AppsFlyerLib"').allMatches(appsFlyer).length, 1);

      // The whole OneSignal pod is four products; a subspec is one.
      final oneSignal = draftFor(["'OneSignalXCFramework', '5.2.0'"]);
      for (final product in [
        'OneSignalFramework',
        'OneSignalInAppMessages',
        'OneSignalLocation',
        'OneSignalExtension',
      ]) {
        expect(oneSignal, contains('.product(name: "$product"'));
      }
      final inApp = draftFor([
        "'OneSignalXCFramework/OneSignalInAppMessages', '5.2.0'",
      ]);
      expect(inApp, contains('name: "OneSignalInAppMessages"'));
      expect(inApp, isNot(contains('name: "OneSignalLocation"')));

      // Releases from before the vendor's Swift package stay out.
      for (final pod in [
        "'OneSignalXCFramework', '3.12.4'",
        "'PurchasesHybridCommon', '4.3.0'",
        "'BranchSDK', '2.2.1'",
        "'Intercom', '14.0.0'",
      ]) {
        expect(draftFor([pod]), contains('TODO'), reason: pod);
      }
    });

    test('a podspec above the package minimum keeps its own iOS version', () {
      final draft = draftPackageSwift(
        plugin: 'newer',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.source_files = 'Classes/**/*'
  s.dependency 'FBSDKLoginKit', '18.0.2'
  s.platform = :ios, '15.5'
end
'''),
        files: const ['Classes/A.swift'],
      );
      expect(draft.text, contains('platforms: [.iOS("15.5")]'));
    });
  });

  group('AC-006-9 Package.swift draft', () {
    test('Objective-C plugin: one target, headers, pods, linker, notes', () {
      final draft = draftPackageSwift(
        plugin: 'legacy_maps',
        spec: Podspec.parse(_objcPodspec),
        files: const [
          'Classes/LegacyMapsPlugin.h',
          'Classes/LegacyMapsPlugin.m',
          'Resources/PrivacyInfo.xcprivacy',
          'legacy_maps.podspec',
        ],
        pluginVersion: '0.0.1',
      );
      final text = draft.text;
      expect(text, startsWith('// swift-tools-version: 5.9\n'));
      expect(text, contains('platforms: [.iOS("12.0")]'));
      expect(
        text,
        contains('.library(name: "legacy-maps", targets: ["legacy_maps"])'),
      );
      expect(
        text,
        contains(
          '.package(url: "https://github.com/googlemaps/ios-maps-sdk", '
          '.upToNextMajor(from: "8.4.0"))',
        ),
      );
      expect(
        text,
        contains(
          '.product(name: "GoogleMapsUtils", '
          'package: "google-maps-ios-utils")',
        ),
      );
      expect(text, contains("// TODO: pod 'SomeVendorSDK'"));
      expect(text, contains('path: "Classes"'));
      expect(text, contains('publicHeadersPath: "."'));
      expect(text, contains('.linkedFramework("CoreLocation")'));
      expect(text, contains('.linkedLibrary("z")'));
      expect(
        RegExp(r',\s*\n\s*\),').hasMatch(text),
        isFalse,
        reason: 'no trailing comma before a closing parenthesis',
      );
      expect(text, isNot(contains('FlutterMacOS')));
      expect(text, isNot(contains('"legacy_maps_swift"')));
      expect(draft.notes.single, contains('SomeVendorSDK'));
    });

    // fluttertoast 8.2.14 (2026-11-05): `release check` found no manifest in
    // the app although the plugin ships one, in a folder the target can't see.
    test('AC-006-16 a privacy manifest outside the target folder is copied '
        'into it and declared', () {
      final draft = draftPackageSwift(
        plugin: 'legacy_maps',
        spec: Podspec.parse(_objcPodspec),
        files: const [
          'Classes/LegacyMapsPlugin.m',
          'Resources/PrivacyInfo.xcprivacy',
        ],
      );
      expect(draft.resourceCopies, {
        'Resources/PrivacyInfo.xcprivacy': 'Classes/PrivacyInfo.xcprivacy',
      });
      expect(draft.text, contains('.process("PrivacyInfo.xcprivacy")'));
      expect(draft.notes.join(), isNot(contains('PrivacyInfo.xcprivacy')));
    });

    test('AC-006-16 a mixed plugin: the Objective-C target declares the '
        'manifest and the Swift target excludes it', () {
      final draft = draftPackageSwift(
        plugin: 'old_swift_plugin',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'old_swift_plugin'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.resource_bundles = {'old_swift_plugin_privacy' => ['Resources/PrivacyInfo.xcprivacy']}
end
'''),
        files: const [
          'Classes/OldSwiftPlugin.m',
          'Classes/SwiftOldSwiftPlugin.swift',
          'Resources/PrivacyInfo.xcprivacy',
        ],
      );
      final swiftTarget = draft.text.substring(
        draft.text.indexOf('name: "old_swift_plugin_swift"'),
        draft.text.lastIndexOf('name: "old_swift_plugin",'),
      );
      expect(swiftTarget, contains('"PrivacyInfo.xcprivacy"'));
      expect(swiftTarget, isNot(contains('.process(')));
      expect(
        draft.text.substring(draft.text.indexOf('resources: [')),
        contains('.process("PrivacyInfo.xcprivacy")'),
      );
    });

    test('AC-006-16 what cannot be copied stays a review note', () {
      final draft = draftPackageSwift(
        plugin: 'legacy_maps',
        spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'legacy_maps'
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.resource_bundles = {'a' => ['Resources/PrivacyInfo.xcprivacy'], 'b' => ['Assets/logo.png']}
end
'''),
        // The podspec names a manifest the plugin doesn't have.
        files: const ['Classes/LegacyMapsPlugin.m', 'Assets/logo.png'],
      );
      expect(draft.resourceCopies, isEmpty);
      expect(draft.text, isNot(contains('resources: [')));
      expect(draft.notes.join(), contains('Resources/PrivacyInfo.xcprivacy'));
      expect(draft.notes.join(), contains('Assets/logo.png'));
    });

    test('Swift + Objective-C plugin: split targets with excludes', () {
      final draft = draftPackageSwift(
        plugin: 'old_swift_plugin',
        spec: Podspec.parse(_mixedPodspec),
        files: const [
          'Classes/OldSwiftPlugin.h',
          'Classes/OldSwiftPlugin.m',
          'Classes/SwiftOldSwiftPlugin.swift',
        ],
      );
      final text = draft.text;
      expect(text, contains('name: "old_swift_plugin_swift"'));
      expect(text, contains('"old_swift_plugin_swift",'));
      expect(text, contains('"SwiftOldSwiftPlugin.swift"'));
      expect(text, contains('"OldSwiftPlugin.m"'));
      expect(text, contains('pusher-websocket-swift'));
      expect(text, contains('from: "10.1.0"'));
      expect(draft.notes.single, contains('"old_swift_plugin_swift"'));
      expect(draft.objcSources, [
        'Classes/OldSwiftPlugin.m',
        'Classes/OldSwiftPlugin.h',
      ]);
      // Like the pod's own module in Xcode: Flutter (UIKit, UserNotifications)
      // in every Swift file, as flutter_foreground_task 9.2.2 expects.
      final swiftTarget = text.substring(
        text.indexOf('name: "old_swift_plugin_swift"'),
        text.lastIndexOf('name: "old_swift_plugin",'),
      );
      expect(
        swiftTarget,
        contains(
          '.unsafeFlags(["-Xfrontend", "-import-module", "-Xfrontend", '
          '"Flutter"])',
        ),
      );
    });

    group('Swift that calls the Objective-C side back', () {
      // flutter_background_service_ios 5.0.3: the Swift workers call
      // `FlutterBackgroundServicePlugin.register(engine)` (2026-11-11).
      const header =
          '#import <Flutter/Flutter.h>\n\n'
          '@interface OldSwiftPlugin : NSObject<FlutterPlugin>\n'
          '+ (void)registerEngine:(FlutterEngine*)engine;\n'
          '@end\n';
      const swift =
          'import Flutter\n'
          'public class SwiftOldSwiftPlugin: NSObject, FlutterPlugin {\n'
          '  func run(_ engine: FlutterEngine) {\n'
          '    OldSwiftPlugin.register(engine)\n'
          '  }\n'
          '}\n';

      test('the headers it uses are found; its own classes, comments, '
          'forward declarations and Swift-importing headers do not count', () {
        expect(
          swiftUsedHeaders(
            plugin: 'old_swift_plugin',
            swift: const [swift],
            headers: const {
              'OldSwiftPlugin.h': header,
              'Unused.h': '@interface Unused : NSObject\n@end\n',
              'Forward.h': '@protocol OldSwiftPlugin;\n',
              'Cycle.h':
                  '#import "old_swift_plugin-Swift.h"\n'
                  '@interface OldSwiftPlugin (Cycle)\n@end\n',
            },
          ),
          ['OldSwiftPlugin.h'],
        );
        const mentionsOnly =
            '// OldSwiftPlugin.register(engine)\n'
            'public class SwiftOldSwiftPlugin {}\n';
        expect(
          swiftUsedHeaders(
            plugin: 'old_swift_plugin',
            swift: const [mentionsOnly],
            headers: const {'OldSwiftPlugin.h': header},
          ),
          isEmpty,
          reason: 'only a comment and a longer name mention it',
        );
      });

      test('the Swift target reads the one header it uses', () {
        final sources = {
          'Classes/OldSwiftPlugin.h': header,
          'Classes/OldSwiftPlugin.m': '#import "OldSwiftPlugin.h"\n',
          'Classes/SwiftOldSwiftPlugin.swift': swift,
        };
        final draft = draftPackageSwift(
          plugin: 'old_swift_plugin',
          spec: Podspec.parse(_mixedPodspec),
          files: sources.keys.toList(),
          read: (path) => sources[path],
        );
        final text = draft.text;
        expect(text, contains('let packageDirectory = String('));
        expect(text, contains('"-import-objc-header",'));
        expect(
          text,
          contains('packageDirectory + "/Classes/OldSwiftPlugin.h",'),
        );
        // lastIndexOf: the package itself has the same name first.
        final swiftTarget = text.substring(
          text.indexOf('name: "old_swift_plugin_swift"'),
          text.lastIndexOf('name: "old_swift_plugin",'),
        );
        expect(swiftTarget, contains('swiftSettings: ['));
        expect(
          text.substring(text.lastIndexOf('name: "old_swift_plugin",')),
          isNot(contains('swiftSettings')),
          reason: 'only the Swift target',
        );
        expect(draft.generatedFiles, isEmpty);
        expect(draft.notes.last, contains('OldSwiftPlugin.h'));
      });

      test('several headers go through a bridging header the draft writes', () {
        final sources = {
          'Classes/OldSwiftPlugin.h': header,
          'Classes/Helper.h': '@interface Helper : NSObject\n@end\n',
          'Classes/OldSwiftPlugin.m': '#import "OldSwiftPlugin.h"\n',
          'Classes/SwiftOldSwiftPlugin.swift': '$swift\nlet h = Helper()\n',
        };
        final draft = draftPackageSwift(
          plugin: 'old_swift_plugin',
          spec: Podspec.parse(_mixedPodspec),
          files: sources.keys.toList(),
          read: (path) => sources[path],
        );
        const bridging = 'old_swift_plugin_swift-Bridging.h';
        expect(draft.generatedFiles.keys, ['Classes/$bridging']);
        expect(
          draft.generatedFiles.values.single,
          allOf(
            contains('#import "Helper.h"'),
            contains('#import "OldSwiftPlugin.h"'),
          ),
        );
        expect(draft.text, contains('packageDirectory + "/Classes/$bridging"'));
        // Neither target compiles or publishes it.
        expect('"$bridging"'.allMatches(draft.text), hasLength(2));
      });

      test('without the sources (or with no back-calls) nothing changes', () {
        final draft = draftPackageSwift(
          plugin: 'old_swift_plugin',
          spec: Podspec.parse(_mixedPodspec),
          files: const [
            'Classes/OldSwiftPlugin.h',
            'Classes/OldSwiftPlugin.m',
            'Classes/SwiftOldSwiftPlugin.swift',
          ],
        );
        expect(draft.text, isNot(contains('import-objc-header')));
        expect(draft.text, isNot(contains('packageDirectory')));
      });
    });

    test('AC-006-9 the Swift-header imports become @import of the Swift '
        'target', () {
      const pusherStyle = '''
#import "PusherChannelsFlutterPlugin.h"
#if __has_include(<pusher_channels_flutter/pusher_channels_flutter-Swift.h>)
#import <pusher_channels_flutter/pusher_channels_flutter-Swift.h>
#else
// fallback comment
#import "pusher_channels_flutter-Swift.h"
#endif

@implementation PusherChannelsFlutterPlugin
@end
''';
      final patched = patchSwiftHeaderImports(
        pusherStyle,
        'pusher_channels_flutter',
      );
      expect(patched, isNotNull);
      expect(patched, contains('@import pusher_channels_flutter_swift;'));
      expect(patched, isNot(contains('-Swift.h')));
      expect(patched, contains('#import "PusherChannelsFlutterPlugin.h"'));
      expect(patched, contains('@implementation PusherChannelsFlutterPlugin'));
      expect(
        patchSwiftHeaderImports(
          '#import "Other.h"\n',
          'pusher_channels_flutter',
        ),
        isNull,
      );
      expect(
        patchSwiftHeaderImports('  #import "x-Swift.h"\n', 'x'),
        '@import x_swift;\n',
      );
    });
  });

  test('AC-006-9 public headers in include/ set publicHeadersPath', () {
    final draft = draftPackageSwift(
      plugin: 'spm_layout',
      spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'spm_layout'
  s.source_files = 'spm_layout/Sources/spm_layout/**/*.{h,m}'
  s.public_header_files = 'spm_layout/Sources/spm_layout/include/**/*.h'
  s.dependency 'Flutter'
end
'''),
      files: const [
        'spm_layout/Sources/spm_layout/Plugin.m',
        'spm_layout/Sources/spm_layout/include/spm_layout/Plugin.h',
      ],
    );
    expect(draft.text, contains('path: "spm_layout/Sources/spm_layout"'));
    expect(draft.text, contains('publicHeadersPath: "include"'));
    expect(draft.notes, isEmpty);
  });

  test("AC-006-9 the pod's own umbrella header is replaced by a stub and "
      'its module map excluded', () {
    // google_maps_flutter_ios 2.16.0: `s.module_map` points at a framework
    // module map; its umbrella header imports <google_maps_flutter_ios/X.h>,
    // a folder a flat Classes/ has no such directory for. SwiftPM's module
    // map is `umbrella "<folder>"`: clang reads every header of the folder,
    // so an `exclude:` of the header does not keep it out ("file not found",
    // 2026-11-18). The draft writes an empty header over it instead.
    final draft = draftPackageSwift(
      plugin: 'flat_pod',
      spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'flat_pod'
  s.source_files = 'Classes/**/*.{h,m}'
  s.public_header_files = 'Classes/**/*.h'
  s.module_map = 'Classes/flat_pod.modulemap'
  s.dependency 'Flutter'
end
'''),
      files: const [
        'Classes/Plugin.h',
        'Classes/Plugin.m',
        'Classes/flat_pod-umbrella.h',
        'Classes/flat_pod.modulemap',
      ],
    );
    expect(draft.text, contains('"flat_pod.modulemap"'));
    expect(draft.text, isNot(contains('"flat_pod-umbrella.h"')));
    expect(draft.text, isNot(contains('"Plugin.h"')));
    final stub = draft.generatedFiles['Classes/flat_pod-umbrella.h'];
    expect(stub, isNotNull);
    expect(stub, isNot(contains('<flat_pod/')));
    expect(stub, contains('#import <Foundation/Foundation.h>'));
    expect(draft.objcSources, isNot(contains('Classes/flat_pod-umbrella.h')));
    expect(draft.notes.join('\n'), contains('umbrella header'));
  });

  test('AC-006-9 resources come before publicHeadersPath (Swift argument '
      'order)', () {
    // google_maps_flutter_ios 2.18.3: a privacy manifest plus include/.
    final draft = draftPackageSwift(
      plugin: 'spm_layout',
      spec: Podspec.parse('''
Pod::Spec.new do |s|
  s.name = 'spm_layout'
  s.source_files = 'spm_layout/Sources/spm_layout/**/*.{h,m}'
  s.public_header_files = 'spm_layout/Sources/spm_layout/include/**/*.h'
  s.resource_bundles = {'spm_layout_privacy' => ['spm_layout/Sources/spm_layout/Resources/PrivacyInfo.xcprivacy']}
  s.frameworks = 'CoreLocation'
  s.dependency 'Flutter'
end
'''),
      files: const [
        'spm_layout/Sources/spm_layout/Plugin.m',
        'spm_layout/Sources/spm_layout/include/spm_layout/Plugin.h',
      ],
    );
    final text = draft.text;
    final resources = text.indexOf('resources: [');
    final headers = text.indexOf('publicHeadersPath:');
    final cSettings = text.indexOf('cSettings: [');
    final linker = text.indexOf('linkerSettings:');
    expect(resources, isNonNegative);
    expect(headers, greaterThan(resources));
    expect(cSettings, greaterThan(headers));
    expect(linker, greaterThan(cSettings));
    // `#import "Plugin.h"` from another folder, as CocoaPods allows.
    expect(text, contains('.headerSearchPath("include/spm_layout")'));
  });

  group('AC-006-10 xcross plugin list / shim', () {
    late Directory temp;
    late String project;
    late List<String> out;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('xcross_plugin_shim_');
      project = p.join(temp.path, 'app');
      out = [];
      final pub = p.join(temp.path, 'pub');
      void plugin(String name, String version, Map<String, String> files) {
        final root = p.join(pub, name);
        File(p.join(root, 'pubspec.yaml'))
          ..createSync(recursive: true)
          ..writeAsStringSync('name: $name\nversion: $version\n');
        for (final MapEntry(:key, :value) in files.entries) {
          File(p.join(root, 'ios', key))
            ..createSync(recursive: true)
            ..writeAsStringSync(value);
        }
      }

      plugin('legacy_maps', '0.0.1', {
        'legacy_maps.podspec': _objcPodspec,
        'Classes/LegacyMapsPlugin.h': '',
        'Classes/LegacyMapsPlugin.m': '',
      });
      plugin('modern_plugin', '2.0.0', {
        'modern_plugin.podspec': _objcPodspec,
        'modern_plugin/Package.swift': '// swift-tools-version: 5.9',
      });
      File(p.join(project, '.flutter-plugins-dependencies'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'plugins': {
              'ios': [
                {'name': 'modern_plugin', 'path': p.join(pub, 'modern_plugin')},
                {'name': 'legacy_maps', 'path': p.join(pub, 'legacy_maps')},
              ],
            },
          }),
        );
    });
    tearDown(() => temp.deleteSync(recursive: true));

    CommandRunner<void> runner() =>
        CommandRunner<void>('xcross', 'test')..addCommand(
          PluginCommand(
            fileSystem: const IoFileSystem(),
            paths: p.context,
            write: out.add,
            home: p.join(temp.path, 'home'),
          ),
        );

    test('AC-006-10 a mixed plugin gets patched Objective-C files, also with '
        'Windows long-path names', () async {
      final root = p.join(temp.path, 'pub', 'mixed_plugin');
      File(p.join(root, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: mixed_plugin\nversion: 1.0.0\n');
      void ios(String path, String text) =>
          File(p.joinAll([root, 'ios', ...path.split('/')]))
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
      ios(
        'mixed_plugin.podspec',
        "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
            "  s.dependency 'Flutter'\nend\n",
      );
      ios('Classes/MixedPlugin.h', '#import <Flutter/Flutter.h>\n');
      ios(
        'Classes/MixedPlugin.m',
        '#import "MixedPlugin.h"\n#import "mixed_plugin-Swift.h"\n',
      );
      ios('Classes/SwiftMixedPlugin.swift', 'public class X {}\n');
      File(p.join(project, '.flutter-plugins-dependencies')).writeAsStringSync(
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'mixed_plugin', 'path': root},
            ],
          },
        }),
      );
      // The host file system on Windows lists \\?\-prefixed paths.
      await (CommandRunner<void>('xcross', 'test')..addCommand(
            PluginCommand(
              fileSystem: const IoFileSystem(longPathPrefix: true),
              paths: p.context,
              write: out.add,
              home: p.join(temp.path, 'home'),
            ),
          ))
          .run(['plugin', 'shim', 'mixed_plugin', '--project', project]);
      final folder = p.join(
        project,
        'xcross_overrides',
        'mixed_plugin',
        '1.0.0',
      );
      expect(out.join(), isNot(contains('No Swift or Objective-C sources')));
      expect(
        File(p.join(folder, 'Package.swift')).readAsStringSync(),
        contains('name: "mixed_plugin_swift"'),
      );
      expect(
        File(p.join(folder, 'Classes', 'MixedPlugin.m')).readAsStringSync(),
        '#import "MixedPlugin.h"\n@import mixed_plugin_swift;\n',
      );
      expect(
        File(p.join(folder, 'Classes', 'MixedPlugin.h')).existsSync(),
        isFalse,
      );
      expect(out.join(), contains('✔ Patched Classes/MixedPlugin.m'));
    });

    // audio_waveforms and video_compress (a client app, 2026-11-04): a pod's Swift
    // files see its umbrella header (Foundation, UIKit, Flutter) without
    // importing it; under SwiftPM "cannot find type 'FlutterResult' in scope".
    test('AC-006-13 Swift files get the imports CocoaPods gave them', () async {
      final root = p.join(temp.path, 'pub', 'pod_swift');
      File(p.join(root, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: pod_swift\nversion: 1.0.0\n');
      void ios(String path, String text) => File(p.join(root, 'ios', path))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
      ios(
        'pod_swift.podspec',
        "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
            "  s.dependency 'Flutter'\nend\n",
      );
      ios(
        'Classes/Plugin.swift',
        'import Flutter\nclass P: FlutterPlugin {}\n',
      );
      ios(
        'Classes/Player.swift',
        '// Copyright\nimport AVKit\n\nvar r: FlutterResult?\n',
      );
      ios('Classes/Utility.swift', 'class U { let u: URL? = nil }\n');
      File(p.join(project, '.flutter-plugins-dependencies')).writeAsStringSync(
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'pod_swift', 'path': root},
            ],
          },
        }),
      );
      await runner().run(['plugin', 'shim', 'pod_swift', '--project', project]);
      final folder = p.join(
        project,
        'xcross_overrides',
        'pod_swift',
        '1.0.0',
        'Classes',
      );
      expect(
        File(p.join(folder, 'Player.swift')).readAsStringSync(),
        '// Copyright\nimport Flutter\nimport AVKit\n\nvar r: FlutterResult?\n',
      );
      expect(
        File(p.join(folder, 'Utility.swift')).readAsStringSync(),
        'import Foundation\nclass U { let u: URL? = nil }\n',
      );
      expect(File(p.join(folder, 'Plugin.swift')).existsSync(), isFalse);
      expect(
        out.join(),
        contains('✔ Patched Classes/Player.swift (import Flutter)'),
      );
    });

    // permission_handler_apple (a client app, 2026-11-04): "use of undeclared
    // identifier 'UIApplication'". A pod's prefix header gave each Objective-C
    // file UIKit.
    test('AC-006-13 Objective-C files get the UIKit their prefix header '
        'gave them, also when nothing else needs patching', () async {
      final root = p.join(temp.path, 'pub', 'pod_objc');
      File(p.join(root, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: pod_objc\nversion: 1.0.0\n');
      void ios(String path, String text) => File(p.join(root, 'ios', path))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
      ios(
        'pod_objc.podspec',
        "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
            "  s.dependency 'Flutter'\nend\n",
      );
      ios('Classes/Plugin.h', '#import <Flutter/Flutter.h>\n');
      ios(
        'Classes/Phone.m',
        '//  Phone\n\n#import "Plugin.h"\n[UIApplication sharedApplication];\n',
      );
      ios('Classes/Native.c', 'int UIFake = 1;\n');
      File(p.join(project, '.flutter-plugins-dependencies')).writeAsStringSync(
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'pod_objc', 'path': root},
            ],
          },
        }),
      );
      await runner().run(['plugin', 'shim', 'pod_objc', '--project', project]);
      final folder = p.join(
        project,
        'xcross_overrides',
        'pod_objc',
        '1.0.0',
        'Classes',
      );
      expect(
        File(p.join(folder, 'Phone.m')).readAsStringSync(),
        '//  Phone\n\n#import <UIKit/UIKit.h>\n#import "Plugin.h"\n'
        '[UIApplication sharedApplication];\n',
      );
      expect(File(p.join(folder, 'Plugin.h')).existsSync(), isFalse);
      expect(File(p.join(folder, 'Native.c')).existsSync(), isFalse);
      expect(out.join(), contains('✔ Patched Classes/Phone.m (import UIKit)'));
    });

    // flutter_image_compress_common (a client app, 2026-11-04): "'Mantle/Mantle.h'
    // file not found". Mantle and SDWebImageWebPCoder keep flat headers in
    // their Swift packages, so only their modules can be imported.
    test('AC-006-14 pods with flat headers in their Swift package are '
        'imported as modules', () async {
      final root = p.join(temp.path, 'pub', 'pod_flat');
      File(p.join(root, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: pod_flat\nversion: 1.0.0\n');
      void ios(String path, String text) => File(p.join(root, 'ios', path))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
      ios(
        'pod_flat.podspec',
        "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
            "  s.dependency 'Flutter'\n  s.dependency 'Mantle'\n"
            "  s.dependency 'SDWebImage'\n  s.dependency 'SDWebImageWebPCoder'\n"
            'end\n',
      );
      ios('Classes/Base.h', '#import <Mantle/Mantle.h>\nint a;\n');
      ios(
        'Classes/Coder.m',
        '#import <SDWebImage/SDWebImage.h>\n'
            '#import <SDWebImageWebPCoder/SDImageWebPCoder.h>\n'
            '  #include <Mantle/MTLModel.h> // model\n'
            'int b;\n',
      );
      File(p.join(project, '.flutter-plugins-dependencies')).writeAsStringSync(
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'pod_flat', 'path': root},
            ],
          },
        }),
      );
      await runner().run(['plugin', 'shim', 'pod_flat', '--project', project]);
      final folder = p.join(
        project,
        'xcross_overrides',
        'pod_flat',
        '1.0.0',
        'Classes',
      );
      expect(
        File(p.join(folder, 'Base.h')).readAsStringSync(),
        '@import Mantle;\nint a;\n',
      );
      expect(
        File(p.join(folder, 'Coder.m')).readAsStringSync(),
        '#import <SDWebImage/SDWebImage.h>\n'
        '@import SDWebImageWebPCoder;\n'
        '@import Mantle;\n'
        'int b;\n',
      );
      expect(
        out.join(),
        contains('✔ Patched Classes/Base.h (@import Mantle;)'),
      );
    });

    // permission_handler_apple (a client app, 2026-11-04): "'AudioVideoPermission
    // Strategy.h' file not found" when another module imports the plugin.
    // CocoaPods flattens a pod's headers, so a bare name finds any of them.
    test('AC-006-15 headers importing a header in another folder get its '
        'relative path', () {
      const headers = [
        'Classes/Manager.h',
        'Classes/Base.h',
        'Classes/strategies/Strategy.h',
        'Classes/strategies/Near.h',
        'Classes/one/Same.h',
        'Classes/two/Same.h',
      ];
      expect(
        patchHeaderPaths(
          '#import "Strategy.h"\n#import "Base.h"\n'
          '  #include "Near.h" // near\n#import <Flutter/Flutter.h>\n',
          file: 'Classes/Manager.h',
          headers: headers,
        ),
        '#import "strategies/Strategy.h"\n#import "Base.h"\n'
        '  #include "strategies/Near.h" // near\n#import <Flutter/Flutter.h>\n',
      );
      expect(
        patchHeaderPaths(
          '#import "Base.h"\n#import "Near.h"\n',
          file: 'Classes/strategies/Strategy.h',
          headers: headers,
        ),
        '#import "../Base.h"\n#import "Near.h"\n',
      );
      // Unknown, ambiguous, already a path, or next to the file: unchanged.
      expect(
        patchHeaderPaths(
          '#import "Other.h"\n#import "Same.h"\n#import "strategies/Near.h"\n'
          '#import "Base.h"\n',
          file: 'Classes/Manager.h',
          headers: headers,
        ),
        isNull,
      );
    });

    test('implicit Objective-C imports: what counts as imported and used', () {
      // Flutter's header brings UIKit; a comment is not a use.
      for (final source in [
        '#import <UIKit/UIKit.h>\nUIView *v;\n',
        '@import UIKit;\nUIView *v;\n',
        '#import <Flutter/Flutter.h>\nUIView *v;\n',
        '@import Flutter;\nUIView *v;\n',
        '// UIView\n#import "A.h"\nint x;\n',
        '#import "A.h"\nNSString *s;\n',
      ]) {
        expect(patchImplicitObjcImports(source), isNull, reason: source);
      }
      // No import at all: Foundation for its NS types.
      expect(
        patchImplicitObjcImports('NSString *s;\n'),
        '#import <Foundation/Foundation.h>\nNSString *s;\n',
      );
      // And its NS_ macros: permission_handler_apple's enums header, as a
      // module, "type specifier missing" at `typedef NS_ENUM(int, Group)`.
      expect(
        patchImplicitObjcImports(
          '#ifndef X\n#define X 0\n#endif\n'
          'typedef NS_ENUM(int, Group) { GroupA };\n',
          header: true,
        ),
        '#ifdef __OBJC__\n#import <Foundation/Foundation.h>\n#endif\n'
        '#ifndef X\n#define X 0\n#endif\n'
        'typedef NS_ENUM(int, Group) { GroupA };\n',
      );
      // A header can be included from plain C: guarded.
      expect(
        patchImplicitObjcImports(
          '#ifndef A_H\n#define A_H\nUIView *v;\n#endif\n',
          header: true,
        ),
        '#ifdef __OBJC__\n#import <UIKit/UIKit.h>\n#endif\n'
        '#ifndef A_H\n#define A_H\nUIView *v;\n#endif\n',
      );
    });

    test('implicit imports: what counts as imported and used', () {
      // UIKit and Flutter bring Foundation; only what is used is added.
      expect(patchImplicitImports('import UIKit\nlet u: URL? = nil\n'), isNull);
      expect(patchImplicitImports('import Foundation\nlet x = 1\n'), isNull);
      expect(
        patchImplicitImports('import Foundation\nlet v: UIView? = nil\n'),
        'import UIKit\nimport Foundation\nlet v: UIView? = nil\n',
      );
      // No code, nothing to add; an import inside #if counts.
      expect(patchImplicitImports('// nothing here\n'), isNull);
      expect(
        patchImplicitImports(
          '#if os(iOS)\n  import Flutter\n#endif\nvar r: FlutterResult?\n',
        ),
        isNull,
      );
      // After a block comment, and with CRLF files keeping their line ends.
      expect(
        patchImplicitImports(
          '/* License\n text */\r\nvar r: FlutterResult?\r\n',
        ),
        '/* License\n text */\r\nimport Flutter\r\nvar r: FlutterResult?\r\n',
      );
    });

    test('AC-006-12 a pod whose Objective-C module is renamed in its Swift '
        'package gets patched imports', () async {
      // google_maps_flutter_ios: `@import GoogleMapsUtils;` must become
      // `@import GoogleMapsUtilsObjC;` under SwiftPM.
      final root = p.join(temp.path, 'pub', 'maps_plugin');
      File(p.join(root, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: maps_plugin\nversion: 1.0.0\n');
      void ios(String path, String text) =>
          File(p.joinAll([root, 'ios', ...path.split('/')]))
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
      ios(
        'maps_plugin.podspec',
        "Pod::Spec.new do |s|\n  s.source_files = 'Classes/**/*'\n"
            "  s.dependency 'Flutter'\n"
            "  s.dependency 'Google-Maps-iOS-Utils', '>= 5.0'\nend\n",
      );
      ios('Classes/Trampoline.h', '@import GoogleMapsUtils;\n');
      ios('Classes/MapsPlugin.m', '#import "Trampoline.h"\n');
      File(p.join(project, '.flutter-plugins-dependencies')).writeAsStringSync(
        jsonEncode({
          'plugins': {
            'ios': [
              {'name': 'maps_plugin', 'path': root},
            ],
          },
        }),
      );
      await runner().run([
        'plugin',
        'shim',
        'maps_plugin',
        '--project',
        project,
      ]);
      final folder = p.join(
        project,
        'xcross_overrides',
        'maps_plugin',
        '1.0.0',
      );
      expect(
        File(p.join(folder, 'Classes', 'Trampoline.h')).readAsStringSync(),
        '@import GoogleMapsUtilsObjC;\n',
      );
      expect(
        File(p.join(folder, 'Classes', 'MapsPlugin.m')).existsSync(),
        isFalse,
        reason: 'unchanged files are not copied',
      );
      expect(
        out.join(),
        contains(
          '✔ Patched Classes/Trampoline.h (@import GoogleMapsUtilsObjC;',
        ),
      );
    });

    test('list shows how each plugin is built', () async {
      await runner().run(['plugin', 'list', '--project', project]);
      final text = out.join();
      expect(text, contains('✖ legacy_maps 0.0.1  (podspec only)'));
      expect(text, contains('✔ modern_plugin 2.0.0  (swiftpm)'));
      expect(text, contains('xcross plugin shim <plugin>'));
    });

    test('shim writes the versioned draft and refuses to overwrite', () async {
      await runner().run([
        'plugin',
        'shim',
        'legacy_maps',
        '--project',
        project,
      ]);
      final draft = File(
        p.join(
          project,
          'xcross_overrides',
          'legacy_maps',
          '0.0.1',
          'Package.swift',
        ),
      );
      expect(draft.existsSync(), isTrue);
      expect(draft.readAsStringSync(), contains('DRAFT generated'));
      expect(out.join(), contains('Review before building:'));
      expect(out.join(), contains('SomeVendorSDK'));

      await expectLater(
        runner().run(['plugin', 'shim', 'legacy_maps', '--project', project]),
        throwsA(
          isA<CliError>().having(
            (e) => e.message,
            'message',
            startsWith('[plugin.override_exists]'),
          ),
        ),
      );
      await runner().run([
        'plugin',
        'shim',
        'legacy_maps',
        '--project',
        project,
        '--force',
      ]);

      out.clear();
      await runner().run(['plugin', 'list', '--project', project]);
      expect(out.join(), contains('✔ legacy_maps 0.0.1  (override)'));
    });

    test('AC-006-16 shim --force gives an older draft the privacy manifest of '
        'the plugin, byte for byte', () async {
      // Binary plists are valid manifests, so this must not go through text.
      const manifest = [0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0xff, 0x00];
      File(
          p.join(
            temp.path,
            'pub',
            'legacy_maps',
            'ios',
            'Resources',
            'PrivacyInfo.xcprivacy',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsBytesSync(manifest);
      final folder = p.join(
        project,
        'xcross_overrides',
        'legacy_maps',
        '0.0.1',
      );
      final package = File(p.join(folder, 'Package.swift'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '// swift-tools-version: 5.9\n'
          '// DRAFT generated by `xcross plugin shim` from an older xcross, '
          'without the manifest\n',
        );

      await runner().run([
        'plugin',
        'shim',
        'legacy_maps',
        '--project',
        project,
        '--force',
      ]);

      expect(
        File(
          p.join(folder, 'Classes', 'PrivacyInfo.xcprivacy'),
        ).readAsBytesSync(),
        manifest,
      );
      expect(
        package.readAsStringSync(),
        contains('.process("PrivacyInfo.xcprivacy")'),
      );
      expect(
        out.join(),
        contains('copied from Resources/PrivacyInfo.xcprivacy'),
      );
    });

    test('--global writes under ~/.xcross/overrides', () async {
      await runner().run([
        'plugin',
        'shim',
        'modern_plugin',
        '--project',
        project,
        '--global',
      ]);
      expect(
        File(
          p.join(
            temp.path,
            'home',
            '.xcross',
            'overrides',
            'modern_plugin',
            '2.0.0',
            'Package.swift',
          ),
        ).existsSync(),
        isTrue,
      );
      expect(out.join(), contains('overrides the Package.swift'));
    });

    test('unknown plugin and missing project are coded errors', () async {
      Matcher coded(String code) => throwsA(
        isA<CliError>().having(
          (e) => e.message,
          'message',
          startsWith('[$code]'),
        ),
      );
      await expectLater(
        runner().run(['plugin', 'shim', 'nope', '--project', project]),
        coded('plugin.not_found'),
      );
      await expectLater(
        runner().run(['plugin', 'list', '--project', temp.path]),
        coded('plugin.no_project'),
      );
      await expectLater(
        runner().run(['plugin', 'shim', '--project', project]),
        throwsA(isA<UsageException>()),
      );
    });
  });
}
