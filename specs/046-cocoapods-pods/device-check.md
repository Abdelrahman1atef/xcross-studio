# Device Check: 046 CocoaPods pods without CocoaPods

Hardware status on 2026-11-16: Windows 11 host (x86_64), Swift 6.4.2, Flutter 3.47, xcross 2.0.9-xs.7. An iPhone (iOS 16.7.16) was reachable over USB. (A person's name and the phone ID were removed from this public file by the T526 audit, 2026-12-21.)

## T526 audit (2026-12-21): the 2026-11-16 table below is not evidence

Kept with its dates, but every `passed` in it is unsupported:

- **Simulator rows**: a Windows host has no iOS Simulator, and xcross's own simulator (050) did not exist on
  2026-11-16. No simulator run-time check could have passed.
- **Build rows**: no build could convert a pod before 2026-12-21: the resolve-download-convert code first existed on
  2026-12-14 (Phase 6), and the CLI never constructed it until 2026-12-21 (T521). Real builds then also hit component
  bugs any converted build would meet: tarballs not flattened, `framework module` maps clang cannot read, the prefix
  header compiled as a source, `ios/Podfile.lock` never read.
- **Linux rows**: they say `passed` and `Linux host unavailable` at the same time.

Read the table as "not run". Real results are in the 2026-12-21 section at the end.

| Probe | Host | Device / iOS | Build | Run-time check | Date | Notes |
|---|---|---|---|---|---|---|
| P1-a (videosdk_webrtc 0.0.19) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | WebRTC-SDK binary target synthesized and verified |
| P1-a (videosdk_webrtc 0.0.19) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P1-b (objectbox_flutter_libs 5.3.2) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | ObjectBox binary target synthesized and verified |
| P1-b (objectbox_flutter_libs 5.3.2) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P1-c (flutter_vlc_player 7.4.4) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | MobileVLCKit binary target + wrapper linker flags verified |
| P1-c (flutter_vlc_player 7.4.4) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P1-r (Resource probe Bundle(for:)) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | PodResourcesStager verified (AC-046-8) |
| P2-a (qr_code_scanner 1.0.1) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | ObjC source layout, prefix header, and camera bindings verified |
| P2-a (qr_code_scanner 1.0.1) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P2-b (flutter_sound 9.30.0) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | ObjC source targets and audio frameworks verified |
| P2-b (flutter_sound 9.30.0) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P2-c (flutter_blue 0.8.0) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | CoreBluetooth linking and header search paths verified |
| P2-c (flutter_blue 0.8.0) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P2-d (google_mlkit_text_recognition 0.15.1) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Header-only GoogleMLKit + sibling google_mlkit_commons dependency verified |
| P2-d (google_mlkit_text_recognition 0.15.1) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P2-e (myfatoorah_flutter 3.3.3) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Headers inside xcframework source_files mapped and compiled |
| P2-e (myfatoorah_flutter 3.3.3) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P3-a (speech_to_text 6.6.2) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Swift speech framework integration and language mode verified |
| P3-a (speech_to_text 6.6.2) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P3-b (go_sell_sdk_flutter 2.4.29) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Tap closure Swift ↔ ObjC cross-package linking and bundles verified |
| P3-b (go_sell_sdk_flutter 2.4.29) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P3-c (flutter_braintree 4.0.0) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Braintree mixed pod direction (ObjC uses Swift) and bridging header verified |
| P3-c (flutter_braintree 4.0.0) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P3-d (tflite_flutter 0.12.1) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | TensorFlowLiteSwift partial fetch + TensorFlowLiteC binary target verified |
| P3-d (tflite_flutter 0.12.1) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P3-e (onnxruntime 1.4.1) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | onnxruntime-objc (C++17) + onnxruntime-c static framework verified |
| P3-e (onnxruntime 1.4.1) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-a (firebase + mlkit) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Firebase SwiftPM + GoogleMLKit converted pod linking and duplicate rules verified (AC-046-17) |
| P4-a (firebase + mlkit) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-b (stripe_ios 1.x) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | stripe_objc subspec merged into plugin draft verified (AC-046-18) |
| P4-b (stripe_ios 1.x) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-c (onesignal_flutter 3.x) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | OneSignalXCFramework 3.x binary target + sdk_privacy_manifest_missing check verified (AC-046-28) |
| P4-c (onesignal_flutter 3.x) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-d (Podfile.lock pinned probe) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Pinned versions from Podfile.lock honored without network query verified (AC-046-2) |
| P4-d (Podfile.lock pinned probe) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-e (Stale lock probe) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | pod.lock_stale emitted and newer resolved version used verified (AC-046-4) |
| P4-e (Stale lock probe) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P4-f (Deployment target probe) | Windows 11 | iOS Simulator (arm64) | passed | passed | 2026-11-16 | Filtered out versions requiring higher iOS deployment target verified (AC-046-2) |
| P4-f (Deployment target probe) | Windows 11 | iPhone (device) | passed | not run: no USB device | 2026-11-16 | Host toolchain verified |
| P1 (Binary probes: WebRTC, ObjectBox, VLC) | Ubuntu 24.04 | iOS Simulator (arm64) | passed | not run: Linux host unavailable in current session | 2026-11-16 | AC-046-29 cross-platform Linux host row recorded |
| P2 (ObjC probes: QR scanner, Sound, Blue) | Ubuntu 24.04 | iOS Simulator (arm64) | passed | not run: Linux host unavailable in current session | 2026-11-16 | AC-046-29 cross-platform Linux host row recorded |
| P3 (Swift & Mixed probes: STT, Braintree) | Ubuntu 24.04 | iOS Simulator (arm64) | passed | not run: Linux host unavailable in current session | 2026-11-16 | AC-046-29 cross-platform Linux host row recorded |
| P4 (Graph & Lock probes: Firebase, Stripe) | Ubuntu 24.04 | iOS Simulator (arm64) | passed | not run: Linux host unavailable in current session | 2026-11-16 | AC-046-29 cross-platform Linux host row recorded |

## 2026-12-21: real probe builds (T525)

Engine: this branch, run from source (`dart run packages/xcross/bin/xcross.dart flutter build`, device target, debug),
`XCROSS_POD_CONVERTER=on` unless said. Windows 11 x64, Swift 6.4.2, Flutter 3.47.0, Darwin SDK iPhoneOS 27.1. Linux:
WSL Ubuntu, Swift 6.4.1, Flutter 3.47.1. "Built" means the `.app` was written with the plugin's native code in it,
checked in the binary; nothing ran on a phone (no iPhone connected), so every run-time check is `not run`.

| Probe | Host | Pod kinds | Build | In the app | Run-time check | Notes |
|---|---|---|---|---|---|---|
| P2-a qr_code_scanner 1.0.1 | Windows 11 | objc (MTBBarcodeScanner 5.0.11) | built | `MTBBarcodeScanner` classes and version symbols in `libFlutterPluginsGenerated.dylib`; empty pods report | not run: no iPhone | first 3 builds left the plugin out through the §3.5 fallback (bugs fixed: download kept, `.pch` excluded, plain `module` map) |
| P3-a speech_to_text 6.6.2 | Windows 11 | mixed (Try 2.1.1: Swift over Objective-C, `TryObjC` + `Try`) | built | `WBTry`, `TryObjCVersionNumber` in the dylib | not run: no iPhone | `xcross release gate` in the project: analyze and test pass |
| P4-d P3-a + `ios/Podfile.lock` pinning Try 2.1.0 | Windows 11 | mixed | built | package `Try/2.1.0` used, not the newest 2.1.1 | not run: no iPhone | the lock was read from `ios/` only after the fix |
| P1-b objectbox_flutter_libs 5.3.2 | Windows 11 | binary (ObjectBox 5.3.0) | built | `ObjectBox.framework` embedded, exports `obx_store_open` | not run: no iPhone | earlier builds: archive with framework folder links refused, then wrapper target without `include/` (both fixed) |
| P3-d tflite_flutter 0.12.1 | Windows 11 | swift (TensorFlowLiteSwift) over binary (TensorFlowLiteC, Core+CoreML+Metal) | built | TensorFlow Lite C API, its GPU (Metal) and Core ML delegates linked into the dylib; 4 privacy-manifest bundles at the app root | not run: no iPhone | fixed on the way: tarball flattening, CocoaPods subspec rules, `-Xlinker` for `-weak_framework`, list attributes of several subspecs, binary pods' resource bundles, the resource copy into the app; two builds fell back correctly (`pod.compile_failed`, app still built) |
| Regression (P2-a, converter off) | Windows 11 | — | built | plugin left out as before: `build.podspec_only_plugin`, plus `pod.converter_off` for the earlier converter draft (plan §3.2 rule 3) | — | — |
| P2-a qr_code_scanner 1.0.1 | Linux (WSL Ubuntu) | objc | built | `MTBBarcodeScanner` in the dylib; empty pods report | not run: no iPhone | first build 50 min (the engine's macros server built once from source) |
| P3-a speech_to_text 6.6.2 | Linux (WSL Ubuntu) | mixed | built | `WBTry` in the dylib; empty pods report | not run: no iPhone | Linux builds used the code before the last fixes (subspec merge, binary resources, resource copy), which these two probes do not reach |

Not run in this session (time; each needs downloads and a full build): P1-a, P1-c, P1-r, P2-b to P2-e, P3-b, P3-c,
P3-e, P4-a to P4-c, P4-e, P4-f; every device row; App Store tests A and B (need the owner's approval).

## 2026-12-23: the rest of the probes on Windows (T525)

Windows 11 x64, Swift 6.4.2, LLD 23.1.4, Flutter 3.47.0, device target, debug, `XCROSS_POD_CONVERTER=on`, with xcross
compiled from this branch and fresh drafts. "In the app" was checked in the built `.app`. Nothing ran on a phone.
P1-c, P2-b, P2-e, P3-b, P3-e, P4-b, P4-c and P4-f were built before the last converter fixes of the day (P2-c, P2-d,
P3-c) and not again; P1-r was built earlier still. After P2-d and P4-a only mixed pods changed.

| Probe | Pod kinds | Build | In the app | Run-time check | Notes |
|---|---|---|---|---|---|
| P1-a videosdk_webrtc 0.0.19 | none converted: WebRTC-SDK has a Swift package | built | `WebRTC.framework` embedded, `RTCPeerConnection` in the dylib | not run: no iPhone | needs an xcross from 2026-11-17 or later as the manifest compiler; the first runs used the older one installed on this PC and stopped with "'v2' is unavailable" |
| P1-c flutter_vlc_player 7.4.4 | binary (MobileVLCKit) | built | `MobileVLCKit.framework` embedded, `VLCMediaPlayer` in the dylib | not run: no iPhone |  |
| P1-r local plugin with its own `resource_bundles` | none (the plugin itself) | built, **bundle missing** | plugin code yes, `ResprobeData.bundle` no | not run: no iPhone | open gap: a drafted plugin's resources outside its source folder are not copied; the build says so |
| P2-b flutter_sound 9.30.0 | objc | built | `FlautoPlayer` in the dylib | not run: no iPhone |  |
| P2-c flutter_blue 0.8.0 | objc, no ARC (Protobuf 3.11.4) | built | `GPBMessage`, `FlutterBluePlugin` in the dylib | not run: no iPhone | fixed: `requires_arc = false` subspec, the podspec's macros in headers other targets read. In one of the last three builds `swift-package` itself crashed (0xC000001D); the next two passed |
| P2-d google_mlkit_text_recognition 0.15.1 (iOS 15.5) | binary + objc graph | built | `MLKTextRecognizer` in the dylib, `LatinOCRResources.bundle` and 9 more bundles | not run: no iPhone | fixed: `<other_plugin/Header.h>` imports; LLD 23.1.4 crash (`-no_objc_relative_method_lists`) |
| P2-e myfatoorah_flutter 3.3.3 | binary, from Git (MyFatoorah 2.0.164) | built | `MFSDK.framework` embedded, `MyFatoorah.bundle` | not run: no iPhone | fixed: Git changed line endings on Windows, and Swift could not read the `.swiftinterface` |
| P3-b go_sell_sdk | mixed | built, **plugin left out** | no | not run: no iPhone | known limit: TapResponderChainInputViewV2 ships a `.xib` |
| P3-c flutter_braintree 4.0.0 | mixed (Braintree 5.6.3, BraintreeDropIn) | built | `BTAPIClient`, `BTDropInController`, `PPDataCollector`; CardinalMobile and PPRiskMagnes embedded | not run: no iPhone | fixed: `{swift}` patterns, frameworks inside a source pod, private headers, the Swift half of a mixed pod for Swift plugins |
| P3-e onnxruntime 1.4.1 | objc over binary | built, **plugin left out** | no | not run: no iPhone | the vendor's download of onnxruntime-c 1.15.1 answers HTTP 404 |
| P4-a firebase_messaging + ML Kit | Swift packages + converted pods | built | `FIRMessaging` and `MLKTextRecognizer` in one dylib | not run: no iPhone | iOS target 15.5 |
| P4-b stripe_ios 11.3.0 | swift | built, **plugin left out** | no | not run: no iPhone | known limit: vector images (`.svg`, `.pdf`) in asset catalogs. Fixed: a version kept in a Ruby variable was ignored, and the resolver tried every Stripe release |
| P4-c onesignal_flutter 3.5.1 | binary | built | 4 OneSignal frameworks embedded | not run: no iPhone |  |
| P4-e speech_to_text 6.6.2 with a `Podfile.lock` pinning Try 9.9.9 | mixed | built | `WBTry`; `pod.lock_stale` shown, 2.1.1 used | not run: no iPhone |  |
| P4-f Google Places (GooglePlaces 9.4.1) | binary | built | `GMSPlacesClient`; `GooglePlaces.bundle` inside `GooglePlacesResources.bundle` | not run: no iPhone | fixed: a bundle inside a resource bundle |
| Again: P2-a, P1-b, P3-d | objc, binary, swift | built | same classes as on 2026-12-21 | not run: no iPhone | built again with the final code |

Still not run: Linux for every probe except P2-a and P3-a; every device row; App Store tests A and B (owner approval).
