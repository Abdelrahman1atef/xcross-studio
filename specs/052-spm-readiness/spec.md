# Feature Specification: Swift Package Manager readiness check

**Feature Branch**: `052-spm-readiness` | **Created**: 2026-11-26 | **Status**: Implemented and verified locally on 2026-11-29. Studio PR screenshot attachment remains open. Owner answers: Q1 upgrade button
yes, with the rename/removal guard (plan §13); Q2 free for every user.

**Files in this folder**

| File | What it is |
|---|---|
| [spec.md](spec.md) | This file: the problem, goals, scope, what the developer sees, acceptance criteria |
| [research.md](research.md) | Every fact the plan relies on, with its source and how it was checked |
| [plan.md](plan.md) | The design, decision by decision: data sources, algorithm, JSON, caching, reuse, risks |
| [tasks.md](tasks.md) | The ordered task list by phase, with "done when" for each task |
| [finish-plan.md](finish-plan.md) | The order used to finish the remaining implementation |
| [test-plan.md](test-plan.md) | Automated tests, host results, and Studio screenshots |

**Input**: CocoaPods trunk becomes read-only on 2026-12-02: no new pods or pod versions, so pod-only libraries get no
more fixes. Flutter made Swift Package Manager (SwiftPM) the default in 3.44 (May 2026). 3.50 (Nov 2026) warns on every
command when a project opts out and announces that the opt-out and the CocoaPods fallback will be removed. On
2026-11-26 the owner asked for "the best and most efficient way" to check **any** project, old or new, inside Studio.

## 1. The problem in one paragraph

A developer cannot easily see, for **their** project, which iOS plugins support SwiftPM **at the version they actually
use**, whether XEasy Studio builds each one (own Package.swift, drafted, converted pod, or left out), whether a newer
version of the plugin fixes it, and which Flutter version that newer version needs. Flutter prints a list of
CocoaPods-only plugins only during a Mac build. pub.dev's tags describe only the **latest** version of a package. The
one existing checker (`flutter_spm_doctor`) needs a GitHub token, does not read the exact resolved versions, and knows
nothing about the project's Flutter version. Today xcross answers part of this (`plugin status`: kind and unknown pods)
but never says "upgrade X to 2.4.0 (needs Flutter 3.22)" and never looks at project-level blockers.

## 2. Goals

- **G1** One report per project: every iOS plugin at its **resolved** version, with a verdict and one next step.
- **G2** Exact: the verdict applies Flutter's own rule (`<ios|darwin>/<name>/Package.swift`) to the files of the
  resolved version, not to the latest version on pub.dev.
- **G3** Offline first and fast: the background check never uses the network and needs no `flutter pub get`; target
  < 1 s for 50 plugins from local files. Upgrade advice (network) target: < 10 s cold, < 1 s warm (cache).
- **G4** Works for any project shape: new and old Flutter, FVM, pub workspaces / monorepos, no `pub get` yet, offline,
  path / git / private-hosted dependencies, federated plugins, FFI plugins, add-to-app modules (research.md §8).
- **G5** Upgrade advice names the target version, the Flutter version it needs, and whether the pubspec constraint must
  change (a major upgrade). When no version supports SwiftPM, name a checked alternative if one is known.
- **G6** Inside Studio only (one app); the CLI owns the logic and Studio stays presentational (AGENTS.md).
- **G7** Read-only. The only write is the optional upgrade action (Phase 4), which asks first and backs up
  `pubspec.yaml` and `pubspec.lock`.

## 3. Non-goals

- macOS, tvOS, watchOS plugin slices (Studio builds iOS).
- Running CocoaPods, Ruby, Xcode or `flutter pub get` as part of the check.
- A hosted status database or server (Studio is local-only). No GitHub API (tokens, rate limits).
- Upgrading anything without asking; forking or patching third-party plugins.
- App-level Podfile pods being **built** (deferred, `046 app-level-pods-design-note.md`); this feature only **lists**
  them.

## 4. What the developer sees

CLI (`xcross plugin readiness --project <app>`; `--json` gives `plugin_readiness`):

```
Swift Package Manager readiness: 18 of 21 iOS plugins ready
Flutter 3.41.2 (from .fvmrc): SwiftPM is opt-in on this version; it is the default from 3.44.

✔ firebase_core 3.8.0            SwiftPM
! google_maps_flutter 2.10.0     CocoaPods only (google_maps_flutter_ios 2.13.2). Studio drafts it today.
    no version supports SwiftPM yet. Alternative: google_maps_flutter_ios_sdk10 (needs iOS 16)
! flutter_local_notifications 17.2.4   CocoaPods only. Studio drafts it today.
    fix: upgrade to 19.4.2 (SwiftPM since 19.0.0; needs Flutter 3.22; pubspec constraint must change)
✖ flutter_braintree 4.0.0         CocoaPods only. Left out of Studio builds: pod "Braintree" has no Swift package.
    no version supports SwiftPM. Alternative: braintree_flutter_plus
i ios/Podfile has 1 app-level pod (OneSignalXCFramework): Studio does not build app-level pods yet.
```

Studio: a "Swift Package Manager" card on Project → Plugins (count + per-plugin chip and next step), the same items in
"Needs your attention" (spec 028 `AttentionList`), one summary line in Settings → Doctor, and a "Check for updates"
button for the online advice.

## 5. Acceptance criteria

1. **AC-052-1** `xcross plugin readiness --project <p> --json --offline` prints one `plugin_readiness` event listing every
   plugin with native iOS code (method-channel or FFI) at its resolved version, with `spm` (`yes`, `no`, `unknown`), the
   reason, and `studioBuild` (`swiftpm`, `drafted`, `converted`, `left_out`), with no network access (test with a client
   that throws on any request).
2. **AC-052-2** The check works with no `.flutter-plugins-dependencies` and no `.dart_tool/package_config.json`, from
   `pubspec.lock` plus the pub cache; a package missing from the cache is `unknown` with the hint to run `pub get`.
3. **AC-052-3** A federated plugin is judged by its iOS implementation package as locked (e.g. `url_launcher` →
   `url_launcher_ios`), and both names are reported.
4. **AC-052-4** `spm: yes` exactly when Flutter's rule holds for the resolved files: iOS platform declared and
   `ios/<name>/Package.swift`, or `darwin/<name>/Package.swift` with `sharedDarwinSource: true`. Fixtures cover a plugin
   with both Package.swift and podspec, podspec only, Package.swift only, `sharedDarwinSource`, `ffiPlugin`, and a Dart-only
   plugin (not listed).
5. **AC-052-5** Project checks: Flutter version (installed SDK, `.fvmrc`, `.fvm/fvm_config.json`), pubspec SwiftPM opt-out
   (`flutter: config: enable-swift-package-manager: false` is a warning; legacy `disable-swift-package-manager` is an
   error on Flutter ≥ 3.35), app-level Podfile pods, minimum iOS versus Flutter (15 from 3.47) and versus the highest
   plugin minimum, and an add-to-app module.
6. **AC-052-6** Online advice: for a plugin with `spm: no`, the report gives the newest version that supports SwiftPM
   **and** fits the project's Dart and Flutter versions, the app-facing version that pulls it in (federated), whether the
   pubspec constraint allows it, and otherwise the first SwiftPM version and the Flutter version it needs.
7. **AC-052-7** Network use is bounded: at most one `GET /api/packages/<name>` per package per 24 h (ETag, 304 reuse), at
   most 4 requests at once, archive downloads only to judge a candidate version, and a version's verdict is cached
   forever (published versions never change). A warm run makes no requests.
8. **AC-052-8** Offline or pub.dev down: the report still comes out, from cache (`stale: true`) or without advice, never an
   error exit.
9. **AC-052-9** `xcross flutter doctor` shows one "Swift Package Manager" check (ok / warning with counts) from the
   offline check.
10. **AC-052-10** Studio shows the card, chips and attention items from `plugin_readiness`, refreshes it offline with the
    existing project-health triggers, and runs the online check only on "Check for updates" or once a day.
11. **AC-052-11** (Phase 4) `xcross plugin upgrade <package> --to <version> [--dry-run]` backs up `pubspec.yaml` and
    `pubspec.lock` to `.xcross/plugin-backups/<stamp>/`, runs the matching `flutter pub` command, and reports the new
    verdict. Studio asks first and shows the changelog link and the files that use the package.
12. **AC-052-12** The protocol schema (`docs/protocol/xcross-events-v1.*`) lists `plugin_readiness` (and, in Phase 4,
    `plugin_upgrade`) in both repos and Studio's contract test passes.
13. **AC-052-13** (Phase 4, owner condition) When an upgrade renames or removes a function the app uses, the result lists
    each **new** analyzer error (file, line, message) compared with a baseline taken before the upgrade. It offers the
    package's automatic fixes (`dart fix`) when there are any, and **Undo** restores `pubspec.yaml`, `pubspec.lock` and
    any fixed files from the backup. An upgrade with no new errors says so.
14. **AC-052-14** The check, the card, the attention items, the Doctor line and the upgrade button are free: no licence
    or trial gate (owner, 2026-11-26).
