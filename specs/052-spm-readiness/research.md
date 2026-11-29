# Research: Swift Package Manager readiness (052)

Checked 2026-11-26. "Live" means fetched from pub.dev or the source that day. **[unverified]** marks a fact seen only in
a search snippet or a secondary source. Every design decision in plan.md points back to a section here.

## 1. CocoaPods trunk becomes read-only

- Date **2026-12-02**; a test run was held 2–6 Nov 2026. "No new versions or pods will be added to trunk"; the server
  rejects new podspecs and the CocoaPods/Specs GitHub repo is archived. Since May 2025 new pods with `prepare_command`
  are already refused. Source: https://blog.cocoapods.org/CocoaPods-Specs-Repo/
- Existing installs keep working: "This will keep all existing builds working… Specs repo and the CDN would still
  operate as long as GitHub and jsDelivr continue to exist." jsDelivr has "no plans to stop serving existing CocoaPods
  packages" (https://www.jsdelivr.com/blog/jsdelivr-will-continue-to-serve-cocoapods-packages/, 2026-01-27).
- Remaining risk (inference): pod sources and binaries are hosted by each vendor and can disappear; no pod gets fixes
  after 2026-12-02. Firebase stopped publishing pods in Oct 2026 (https://firebase.google.com/docs/ios/cocoapods-deprecation).
- Effect on xcross: the engine never runs CocoaPods. `PodsCdn` (spec 046) reads cdn.cocoapods.org, which stays up, so
  drafted and converted plugins keep building. The risk is stale native code, not a broken build.

## 2. Flutter SwiftPM timeline (checked in flutter_tools `features.dart` at each release tag)

| Flutter | SwiftPM state | How to turn it off |
|---|---|---|
| ≤ 3.24 | master only | n/a |
| 3.27 (Dec 2024) | opt-in on stable: `flutter config --enable-swift-package-manager` | `flutter: disable-swift-package-manager: true` (3.27–3.32) |
| 3.35 | opt-in | `flutter: config: enable-swift-package-manager: false`; the old key is now a **pubspec error**; env var `FLUTTER_SWIFT_PACKAGE_MANAGER` |
| 3.44 (May 2026) | **default on** for stable | same |
| 3.47 | default on; minimum iOS **15** (was 13) | same |
| 3.50 (Nov 2026) | default on; turning it off warns on every command; opt-out and the CocoaPods fallback "will be removed" in a future release | same |

Sources: https://docs.flutter.dev/packages-and-plugins/swift-package-manager/for-app-developers ,
https://flutter.dev/blog/saying-goodbye-to-cocoapods-swift-package-manager-is-soon-the-default-in-flutter ,
https://flutter.dev/blog/whats-new-in-flutter-3-47 , https://flutter.dev/blog/whats-new-in-flutter-3-50 .
Order of precedence for the switch (`flutter_features_config.dart`): pubspec → `flutter config` → env var.

## 3. How Flutter decides, per plugin (flutter_tools source)

Files: `lib/src/plugins.dart`, `lib/src/macos/darwin_dependency_management.dart`, `lib/src/macos/swift_package_manager.dart`,
`lib/src/xcode_project.dart`, `lib/src/migrations/swift_package_manager_integration_migration.dart`.

- Platform folder: `darwin` when the plugin's pubspec has `sharedDarwinSource: true`, else `ios`.
- **SwiftPM support** = the iOS platform is declared **and** `<plugin>/<folder>/<plugin_name>/Package.swift` exists.
- **CocoaPods support** = `<plugin>/<folder>/<plugin_name>.podspec` exists. A plugin can have both. Plugins with neither
  are skipped.
- Project: with SwiftPM on, `useCocoapods = swiftPackageCount < totalCount`: one CocoaPods-only plugin keeps the Podfile
  and `pod install` for that plugin; the others still go through the generated package. Warning text: "The following
  plugins do not support Swift Package Manager for ios… This will become an error in a future version of Flutter."
- Generated package: `ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift`. The migration edits
  `project.pbxproj` (`XCLocalSwiftPackageReference` with that relative path) and the scheme's pre-action. Detection
  hint: `project.pbxproj` contains `FlutterGeneratedPluginSwiftPackage`.
- Flutter 3.44+ warns when a plugin's Package.swift lacks a dependency on `FlutterFramework`; adding it makes the plugin
  need Flutter ≥ 3.41 (https://docs.flutter.dev/packages-and-plugins/swift-package-manager/for-plugin-authors).
  firebase_core 5.2.0 has it; url_launcher_ios 6.4.2 and google_mobile_ads 9.2.0 do not.

xcross already implements the same file rule: `IosPlugin.usesSwiftPackageManager`
(`packages/xcross/lib/src/shared/flutter/build/ios_plugins.dart:48-68`) and `hasSwiftPackage`
(`packages/studio_ext/lib/shared/plugins/plugin_command.dart:136`).

## 4. Known app-side pitfalls (flutter/flutter issues)

- #181303: a CocoaPods-only plugin depending on a SwiftPM plugin breaks `pod install` (google_mobile_ads); guided error in
  #182392.
- #186804 (open), #189422: the generated package's deployment target is not raised (Firebase needs iOS 15).
- #162196 (open): `xcodebuild` alone does not refresh the generated package; also causes false "no SwiftPM" warnings
  (firebase/flutterfire#18315).
- #146957 (open): add-to-app modules are not supported.
- #148424 (open): SwiftPM target name collisions. #189585: App Clip / several Flutter apps name collision.
- If the app's Podfile has its own pods, `pod install` still runs; when every plugin is SwiftPM and the Podfile is not
  Flutter's template, Flutter says it "uses a non-standard Podfile and will need to be migrated… manually".

## 5. pub.dev: what it tells us and what it does not

- Tags (pana `lib/src/tag/pana_tags.dart`): `is:swiftpm-plugin` = SwiftPM-ready; `is:darwin-legacy-native-build` = native
  Apple code, no Package.swift. Neither tag = no Darwin `pluginClass` (pure Dart, build-hook FFI, **and `ffiPlugin`
  packages with a podspec: a blind spot**, e.g. `tflite_flutter`).
- pana's rule follows `default_package` one hop, so an app-facing package gets the status of its endorsed implementation.
- **Tags describe only the latest analysed version.** Old versions' per-version score returns `is:obsolete` with no
  platform tags (url_launcher_ios 6.2.0). So an old project cannot rely on tags for what it actually uses.
- Live check (2026-11-26): `GET https://pub.dev/api/packages/url_launcher_ios/score` → tags include `is:swiftpm-plugin`;
  `flutter_braintree` → `is:darwin-legacy-native-build`. Responses: `Cache-Control: public, max-age=120`, weak `ETag`;
  `If-None-Match` returns 304.
- Live check: `GET https://pub.dev/api/packages/url_launcher` (`Accept: application/vnd.pub.v2+json`) = 142 KB, 130
  versions, each with `version`, `pubspec`, `archive_url`, `archive_sha256`, `published` (and `retracted` when set). The
  pubspec carries `environment` (`sdk: ^3.11.0`, `flutter: >=3.41.0` for 6.3.3) and the implementation constraint
  (`url_launcher_ios: ^6.2.4`). So **one request per package** answers "which version fits this Flutter" and "which
  app-facing version pulls in which implementation", with no archive download.
- Archives: `https://pub.dev/api/archives/<name>-<ver>.tar.gz` (max-age 7200), 15 KB to 19 MB, gzip so the whole file is
  read; immutable, cache by `archive_sha256`.
- Officially supported: `/api/packages/<p>`, `/api/packages/<p>/versions/<v>`, archives (repository spec v2) and
  `/api/packages/<p>/score`. `/metrics`, per-version score and `/api/search` may change without notice
  (https://pub.dev/help/api). No documented read rate limit; ~350 requests at ≤ 6/s gave no 429. The spec asks for a
  custom User-Agent (`name/version (+url)`) and exponential backoff from 200 ms
  (https://github.com/dart-lang/pub/blob/master/doc/repository-spec-v2.md).

## 6. Ecosystem coverage

- Flutter team (2026-04-30): 61% of the top 100 iOS plugins migrated. Live count 2026-11-26: top 100 `is:plugin
  platform:ios` by downloads → **92 SwiftPM, 5 not ready, 3 no native code**. Whole pub.dev: 2,944 `is:swiftpm-plugin`
  vs 8,420 `is:darwin-legacy-native-build` (~26%). Popular apps are mostly fine; **the long tail is not**, which is where
  xcross drafts and the 046 converter matter.
- Not ready at the top: `google_maps_flutter_ios` (but `google_maps_flutter_ios_sdk9` / `_sdk10` are SwiftPM, opt-in,
  sdk10 needs iOS 16), `flutter_inappwebview` stable (beta 6.2.0-beta.3 has Package.swift), `flutter_tts`.
- First SwiftPM version and the Flutter it needs (archive- or changelog-checked):

| Package (holds Package.swift) | First SwiftPM | Needs Flutter |
|---|---|---|
| firebase_core (each FlutterFire plugin) | 3.5.0 (2024-09) | ≥ 3.3 |
| url_launcher_ios, shared_preferences_foundation, video_player_avfoundation | 6.3.0, 2.4.0, 2.6.0 (2024-05) | ≥ 3.16.6 |
| image_picker_ios | 0.8.12 (0.8.11 had it, 0.8.11+2 removed it) | ≥ 3.19 |
| camera_avfoundation / webview_flutter_wkwebview | 0.9.17 / 3.14.0 (2024-07) | ≥ 3.16.6 |
| connectivity_plus / device_info_plus / package_info_plus / share_plus | 6.1.0 / 11.1.0 / 8.1.0 / 10.1.0 | ≥ 3.3 to ≥ 3.19 |
| sqflite_darwin | 2.4.1 (2024-11) | — |
| mobile_scanner (iOS) | 7.0.0 (2025-05) | ≥ 3.29 |
| stripe_ios | 11.4.0 (2025-01) | ≥ 3.0 |
| flutter_local_notifications | 19.0.0 (2025-03) | ≥ 3.22 |
| purchases_flutter / agora_rtc_engine | 9.5.0 / 6.5.3 (2025-09) | — |
| onesignal_flutter / google_mobile_ads | 5.5.0 / 8.0.0 (2026-04) | — |
| sign_in_with_apple | 8.0.0 (2026-05) | ≥ 3.41 |
| permission_handler_apple / flutter_facebook_auth | 9.4.8 / 7.1.7 (2026-05/06) | — |
| appsflyer_sdk / flutter_webrtc | 6.18.1 / 1.6.0 (2026-07/08) | — |
| google_mlkit_commons (all google_mlkit_*) | 1.0.0 (2026-11-05), community `google-mlkit-swiftpm`, experimental | ≥ 3.44 |

- Holdouts and checked alternatives: `flutter_braintree` (last release 2024-03) → `braintree_flutter_plus` is SwiftPM;
  `go_sell_sdk_flutter` / `card_flutter` → Tap's `checkout_flutter` 1.0.5 is SwiftPM; `myfatoorah_flutter` 3.3.3 not ready
  (native MFSDK has SwiftPM via Azure DevOps); `flutter_vlc_player`, `media_kit_libs_ios_video`, `awesome_notifications`,
  `apple_maps_flutter`, `flutter_paytabs_bridge` not ready; `tflite_flutter` is ffiPlugin + podspec (no pub.dev tag).
  Native ML Kit: CocoaPods only per Google docs **[unverified]**.
- These overlap the "unknown pods" list in memory/046 research (MLKit, Braintree, TensorFlowLite, MobileVLCKit,
  goSellSDK, MyFatoorah): the readiness check should send those users to the newer plugin version or the alternative.

## 7. Old Flutter versions are common

- No published statistics on Flutter versions in apps. Proxy (path_provider_foundation weekly downloads, week of
  2026-11-24): 70% on the line needing ≥ 3.38.4, ~30% on older lines (lockfiles and CI inflate this).
- Consequence: advice must always say which Flutter the suggested version needs; "just upgrade the plugin" is wrong for
  ~1 in 3 projects. xcross has release compilers for every Flutter 3.x except 3.13.x (memory), so "upgrade Flutter" is
  a real option inside Studio (`xcross flutter sdk install/use`).

## 8. Project shapes the check must handle

| Shape | Where the facts are | Handling |
|---|---|---|
| Normal app after `pub get` | `.dart_tool/package_config.json`, `.flutter-plugins-dependencies` | exact paths |
| No `pub get` on this PC (cloned repo, old SDK not installed) | `pubspec.lock` + pub cache `<PUB_CACHE>/hosted/pub.dev/<name>-<ver>` | exact if cached, else `unknown` / online by version |
| Pub workspace / monorepo (`resolution: workspace`) | lock and package_config at the workspace root | walk up to the root |
| FVM | `.fvmrc` (`flutter`), `.fvm/fvm_config.json` (`flutterSdkVersion`), `.fvm/flutter_sdk` | read declared version; engine reads only the symlink today |
| path dependency | local folder | judge on disk; no upgrade advice |
| git dependency | `<PUB_CACHE>/git/<name>-<hash>` | judge on disk; no upgrade advice |
| private hosted (`hosted: url`) | its own server | judge on disk; online advice only for pub.dev |
| `dependency_overrides` | already reflected in `pubspec.lock` | as locked |
| add-to-app module (`flutter: module:`) | pubspec | warn: Flutter SwiftPM does not support it (#146957) |
| app-level Podfile pods | `ios/Podfile` | list; map to known Swift packages; not built (046 note) |

## 9. Existing tools

- Flutter: warns during a Mac build only; no standalone report.
- pub.dev: tags, API and "SwiftPM plugin" filter, latest version only.
- `flutter_spm_doctor` 0.2.0 (https://pub.dev/packages/flutter_spm_doctor, 97 downloads/30 days): reads `pubspec.lock`,
  checks sources via the GitHub API (token needed), falls back to a bundled JSON, else "Unknown"; no pub cache, Podfile
  or Flutter-version awareness.
- Very Good CLI: no SwiftPM checker found.

## 10. Material / Cupertino split (side note, same post)

- Deprecated (not removed) in stable 3.50; opt-in packages from 3.47; framework copies frozen in 3.44. Migration:
  `dart fix --apply --code=migrate_design_widgets`; packages `material_ui`, `cupertino_ui`. No removal date. Source:
  https://docs.flutter.dev/release/breaking-changes/material-ui-and-cupertino-ui
- No native/iOS build impact mentioned in any source (Dart-only change). Only an optional info item here (plan D11).
  Studio's own app will need the same migration before Flutter removes the old libraries.
