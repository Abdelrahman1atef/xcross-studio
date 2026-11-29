# Plan: Swift Package Manager readiness check (052)

## 1. Shape in one picture

```
             offline (default, background)                         online (button / once a day)
pubspec.lock ─┐
package_config├─► LockedPluginResolver ─► PluginVerdicts ─┐   PubDevClient (cache + ETag)
pub cache    ─┘      (exact files of the            │      │        │
.flutter-plugins-     resolved versions)            ▼      ▼        ▼
dependencies                                ReadinessReport ◄── UpgradeAdvisor
SDK / .fvmrc ─► FlutterVersionReader ─► ProjectChecks ──┘         (versions doc + verdict cache
Podfile, pbxproj, pubspec ───────────────────┘                     + at most a few archives)
                                                  │
                         `xcross plugin readiness [--json] [--offline|--refresh]`
                                                  │  plugin_readiness (v1)
               Studio: ProjectHealthController → Plugins card, attention items, Doctor line
```

Everything lives in the engine (`packages/studio_ext/lib/shared/plugins/readiness/`), next to `plugin status`, because
it reuses the plugin, podspec and pod-planner code there. Studio only reads the JSON.

## 2. Decisions

Decided under the owner's "make logical decisions" rule; each points to research.md.

- **D1: a new read-only command `xcross plugin readiness`, not more fields on `plugin status`.** `plugin status` answers
  "what does the build need from me now" and runs after every build. Readiness answers "is this project future-proof",
  has an online half, and must work before `pub get`. A separate event type keeps `plugin_status` and its Studio
  consumers unchanged. The offline readiness run reuses `readPluginStatus` for `studioBuild`, so nothing is computed
  twice in different ways.
- **D2: judge the resolved version's files with Flutter's own rule** (research §3), never the latest version's pub.dev
  tag (research §5: tags are latest-only). This is the main correctness gain over pub.dev and `flutter_spm_doctor`.
- **D3: offline first, and no `pub get` needed.** Order of sources for a plugin's folder: `.dart_tool/package_config.json`
  → `pubspec.lock` + pub cache (`PUB_CACHE` or the platform default: `%LOCALAPPDATA%\Pub\Cache` on Windows,
  `~/.pub-cache` elsewhere) → `unknown`. Running `pub get` can need another SDK and the network, and takes seconds;
  reading files takes milliseconds (research §8).
- **D4: a published version's verdict is cached forever.** pub.dev versions are immutable, so `(name, version) →
  {spm, frameworkDependency, iosMinimum}` is stored once in `<cacheRoot>/xcross/pub/verdicts.json`. After the first check
  of a project, almost every later check is cache hits.
- **D5: pub.dev usage is small and polite.**
  - One `GET /api/packages/<name>` per package, at most once a day, revalidated with `If-None-Match` (304).
  - `/score` only to read the tag of the **latest** version, and only when that version is the candidate.
  - An archive download only to judge one candidate version that is not latest and not cached.
  - At most 4 requests at once, a 20 s timeout, backoff from 200 ms with 5 retries.
  - User-Agent `xcross/<engine version> (+https://github.com/<public engine repo>)`, with no user or project data.
  - Pattern copied from `IosCompilerCatalog` (`fetched_at`, maxAge, `stale: true` fallback) and `PodsCdn` (proxy-aware
    `IOClient` from `runner.dart:295`).
- **D6: no GitHub API, no hosted database, no CI scan** (research §9, owner rule "local builds, not CI"). One curated
  alternatives table ships in code (D9).
- **D7: report federated plugins under the app-facing name**, with the implementation name and version beside it
  (research §5, AC-052-3). Upgrade advice targets the **app-facing** package, because that is what the developer edits.
- **D8: severity.**
  - `left_out` in Studio builds is an **error**: the feature is broken in the app.
  - CocoaPods-only but drafted or converted is a **warning**: it works in Studio today, but Mac builds and future Flutter
    need SwiftPM.
  - `spm: yes` is **ok**. `spm: yes` without a `FlutterFramework` dependency on Flutter ≥ 3.44 is **info**.
  - `unknown` is **info**.
- **D9: alternatives are curated, short, and dated.** A `const` table in `spm_alternatives.dart` holds only alternatives
  that research checked. Each entry is `{from, to, note, checked: '2026-11-26'}`. Start: `flutter_braintree` →
  `braintree_flutter_plus`; `go_sell_sdk_flutter` / `card_flutter` → `checkout_flutter`; `google_maps_flutter` →
  `google_maps_flutter_ios_sdk10` (iOS 16) or `_sdk9`; `flutter_inappwebview` → its 6.2.0 beta. A unit test fails when
  an entry is older than 180 days, as a reminder to re-check.
- **D10: the Flutter version comes from two places.** The **installed** version comes from the existing resolver and
  `FlutterSdkReleaseReader`. The **declared** version comes from `.fvmrc` and `.fvm/fvm_config.json` (new; the engine
  reads only the `.fvm/flutter_sdk` symlink today). When they differ, both are shown. The Dart version for constraint
  checks comes from the installed SDK. When the declared version is not installed, it comes from Flutter's releases JSON,
  fetched once and cached for 7 days.
- **D11: the Material/Cupertino item is optional info only.** It appears when Flutter ≥ 3.50 and `lib/` imports
  `package:flutter/material.dart` or `cupertino.dart`, with the `dart fix` command. It is not a SwiftPM concern
  (research §10) and never raises severity.
- **D12: the upgrade action is a separate Phase 4 command** (`xcross plugin upgrade`): it is the only writing path. It asks
  first in Studio, backs up first, and uses `flutter pub upgrade [--major-versions] <pkg>` or
  `flutter pub add <pkg>:^<ver>`. A dry run is available. It never upgrades several packages without listing them.
  Owner (2026-11-26) approved it, on one condition: a new version can **change or rename functions** the app uses.
  §13 is the guard for that.
- **D13: the check is free for every user** (owner, 2026-11-26). No licence or trial gate on `plugin readiness`, the
  Studio card, the attention items or the Doctor line. The upgrade button (Phase 4) is free too.

## 3. Plugin discovery without `pub get` (`LockedPluginResolver`)

1. Find the lock: `<project>/pubspec.lock`. For `resolution: workspace`, walk up to the folder whose pubspec has
   `workspace:` and use its lock and `.dart_tool`.
2. For each locked package: `source` `hosted` / `git` / `path` / `sdk`, plus its version. Skip `sdk` packages (flutter,
   flutter_test).
3. Resolve each package's folder: from package_config if present, else hosted →
   `<PUB_CACHE>/hosted/<host-dir>/<name>-<version>`, git → `<PUB_CACHE>/git/<name>-<resolved-ref>`, path → relative to the
   project.
4. Read the package's `pubspec.yaml` (`flutter.plugin.platforms.ios`). The package is a plugin with native iOS code when
   it has `pluginClass` or `ffiPlugin: true`. When it has only `default_package`, the locked implementation package
   carries the status: it is in the lock as a transitive dependency.
5. When `.flutter-plugins-dependencies` exists and is newer than `pubspec.lock`, cross-check against it (the same list
   flutter_tools uses) and prefer it on conflict.
6. Apply the file rule to the folder: `ios|darwin/<name>/Package.swift`, `<name>.podspec`. Read Package.swift once with a
   cheap regex for `FlutterFramework` and `.iOS(.v<N>)` / `.iOS("<N>")`. Store the result in the verdict cache (D4).

`ProjectPlugins.read` (`plugin_command.dart:83`) and `PluginDiscovery` (`ios_plugins.dart:269`) stay as they are. The
resolver produces the same plugin list, so `readPluginStatus` can run on it when `.flutter-plugins-dependencies` is
missing. That needs one small seam: an alternative constructor or source for `ProjectPlugins`.

## 4. Upgrade advice (`UpgradeAdvisor`, online)

For each plugin with `spm: no`, with implementation package `I` (= `A` when not federated):

1. Load the versions docs of `I` and `A`: one request each, cached for a day. Drop retracted versions and pre-releases,
   but remember the newest pre-release for the "beta has it" note.
2. Find the **compatible** versions: `environment.sdk` allows the project's Dart and `environment.flutter` (when present)
   allows the project's Flutter.
3. Look at the newest compatible version of `I`:
   - If it is the latest stable and has a fresh `/score` tag, use the tag.
   - Otherwise use the verdict cache.
   - Otherwise download its archive, list the entries, store the verdict, and delete the archive (only the verdict is
     kept).
4. If it supports SwiftPM, it is the target. Federated: find the newest compatible `A` whose dependency constraint on `I`
   allows the target. Then check whether the project's own constraint on `A` (from `pubspec.yaml`) allows that version;
   if not, report `constraintChange: true`, which means a major upgrade.
5. If not, but the latest stable `I` supports SwiftPM, bisect the versions between them for the **first** SwiftPM version
   (≤ log2(n) archives, each cached forever; usually 3 to 5). Report "needs Flutter ≥ X" from that version's
   `environment.flutter` (or its Dart version mapped to Flutter). For research.md §6 packages this is known in advance;
   seed the cache from that table so common plugins need no archive at all.
6. If no stable version supports SwiftPM, report "no version supports SwiftPM yet", plus the D9 alternative and the
   beta note when there is one.
7. path / git / non-pub.dev hosted packages get no advice ("check with the plugin's author").

Budget for a 50-plugin app where 5 plugins are not ready: about 10 small JSON requests cold, 0 to 5 archives (most of
them seeded or cached), 0 requests warm.

## 5. Project checks (offline)

| id | Check | Level |
|---|---|---|
| `flutter_version` | < 3.27: SwiftPM not available on this Flutter (Mac builds use CocoaPods only). 3.27–3.43: opt-in. ≥ 3.44: default. Show installed vs declared (D10). | warning / info / ok |
| `spm_opt_out` | pubspec `flutter: config: enable-swift-package-manager: false`; legacy `disable-swift-package-manager` on ≥ 3.35 | warning / error |
| `app_level_pods` | `pod '…'` lines in `ios/Podfile` outside `flutter_install_all_ios_pods`, mapped with `knownPackageFor`; Studio does not build them (046 note) | info / warning |
| `minimum_ios` | `IPHONEOS_DEPLOYMENT_TARGET` vs Flutter's minimum (15 from 3.47) and vs the highest plugin `.iOS(.vN)` | warning |
| `add_to_app` | `flutter: module:` in pubspec | warning |
| `xcode_integration` | `project.pbxproj` has `FlutterGeneratedPluginSwiftPackage` (Mac Xcode project migrated) | info |
| `design_libraries` | D11 | info |

For `minimum_ios`, share the pbxproj reader with spec 051's `project_inspection.dart` once 051 is committed. Until then,
use a local helper and leave a `// 051` note. Do not edit the uncommitted 051 files.

## 6. JSON (`plugin_readiness`, protocol v1)

```json
{"v":1,"type":"plugin_readiness","project":"C:/apps/shop","online":true,"stale":false,
 "flutter":{"installed":"3.41.2","declared":"3.41.2","declaredIn":".fvmrc","dart":"3.11.1","spm":"opt_in"},
 "summary":{"plugins":21,"ready":18,"cocoapodsOnly":3,"leftOut":1,"unknown":0,"upgradable":1},
 "checks":[{"id":"flutter_version","level":"info","message":"…","hint":"…","command":null}],
 "plugins":[{"name":"flutter_local_notifications","version":"17.2.4","implementation":null,"implementationVersion":null,
   "source":"hosted","direct":true,"spm":"no","reason":"no ios/flutter_local_notifications/Package.swift",
   "frameworkDependency":null,"iosMinimum":null,"studioBuild":"drafted","level":"warning",
   "advice":{"kind":"upgrade","package":"flutter_local_notifications","to":"19.4.2","firstSpm":"19.0.0",
     "needsFlutter":">=3.22.0","constraintChange":true,"changelog":"https://pub.dev/packages/flutter_local_notifications/changelog",
     "command":["plugin","upgrade","flutter_local_notifications","--to","19.4.2"]}}]}
```

`advice.kind`: `upgrade`, `upgrade_flutter` (the SwiftPM version needs a newer Flutter), `alternative`, `beta_only`,
`none`. `command` stays null until Phase 4 ships `plugin upgrade`. Text output is as in spec §4. The event goes in
`docs/protocol/xcross-events-v1.md` and `.schema.json` in **both** repos (Studio's AC-PROTO-2 test).

## 7. Studio (presentational, private repo)

- Model `PluginReadinessReport` in `src/cli/project_events.dart`; command builder in `src/cli/xcross_commands.dart`.
- `ProjectHealthController` (`src/state/project_health.dart:52`) adds an offline readiness job to its existing triggers.
  It runs the online job when "Check for updates" is pressed, or on the first project open of the day.
- Project → Plugins tab: a "Swift Package Manager" summary card (`18 of 21 ready`), a chip per plugin row (Ready /
  CocoaPods only / Left out / Unknown), and the advice line with "View changelog". In Phase 4, add an "Upgrade" button
  with a confirm dialog that names the backup folder.
- `AttentionItem`s for `left_out` (error) and for an upgradable warning; no item for info.
- Settings → Doctor: one line comes for free from the CLI doctor check (AC-052-9).
- Screenshots for the PR (AGENTS.md).

## 8. Reuse map

| Need | Existing code |
|---|---|
| plugin list, Package.swift / podspec test | `plugin_command.dart:83,136,140` (`ProjectPlugins`), `ios_plugins.dart:48-68` |
| Studio build state, unknown pods | `readPluginStatus` (`plugin_status.dart:117`), `PluginDraftWriter.unknownPodsOf` (`plugin_command.dart:270`) |
| pod → Swift package, `since` | `knownPackageFor` / `swiftPackageFor` / `requirementReaches` (`package_swift_draft.dart:112-149`) |
| converted pods | `PodGraphPlanner.plan(project, offline: true)` (`pod_graph_planner.dart:61`) |
| Flutter SDK + version + compiler | `FlutterProjectResolver.resolveFlutterRoot`, `FlutterSdkReleaseReader.read`, `IosCompilerCatalog` |
| HTTP + cache pattern | `IosCompilerCatalog` (`ios_compiler_catalog.dart`), `PodsCdn` (`pods_cdn.dart:22`), cache root `XCROSS_CACHE_DIR` / `host.paths.cacheRoot/xcross` |
| doctor line | `DoctorSection` in `composition/cli/doctor_sections.dart:38` |
| backups (Phase 4) | `.xcross/plugin-backups/<stamp>/` convention from `plugin shim` |

New code: `LockedPluginResolver`, `PubDevClient`, `VerdictCache`, `UpgradeAdvisor`, `ProjectReadinessChecks`,
`ReadinessReport` + command, `spm_alternatives.dart`, and a `.fvmrc` reader. Version constraints use `pub_semver`
(already in `packages/xcross/pubspec.yaml`; `studio_ext` needs it added, as the workspace lock already has it). `http`
is already in both packages.

## 9. Performance targets and how they are met

- Offline, 50 plugins: < 1 s. Each plugin costs a pubspec read, two `File.exists` calls, and an occasional Package.swift
  read; the verdict cache skips the reads for known versions. The pod planner runs offline only, as `plugin status`
  already does.
- Online cold: < 10 s, from parallel small requests (4 at once), a seeded first-SwiftPM table, and at most a few
  archives.
- Online warm: < 1 s, with 0 requests within 24 h and 304s after that.
- Measured in a test with a fake HTTP client that counts requests (AC-052-7) and in the device/host check on
  shop-sized real apps (mazadat, doctory).

## 10. Risks

| Risk | Mitigation |
|---|---|
| pub.dev changes an unofficial endpoint | Use only official endpoints (versions doc, archives, `/score`); `/metrics` and search are never used. |
| Pub cache layout differs (custom `PUB_CACHE`, old `hosted/pub.dartlang.org` folder) | Check both host folder names; fall back to `unknown` + online. |
| Advice suggests a breaking major upgrade | Always show `constraintChange` and the changelog link; never upgrade without asking (D12). |
| A curated alternative goes stale | Dated entries + the 180-day test (D9). |
| Flutter changes its rule (e.g. removes the CocoaPods fallback) | The rule sits in one function with fixtures; the `flutter_version` check text is data. |
| Large archives (19 MB) | Download only to judge a candidate, keep only the verdict, never store archives. |

## 11. Phases

1. **Engine, offline**: resolver, verdicts, project checks, command, text + JSON, protocol, doctor line. No network
   code. Ships alone and is already useful.
2. **Engine, online**: `PubDevClient`, verdict cache, advisor, seeded table, alternatives.
3. **Studio**: model, controller, card, chips, attention items, "Check for updates".
4. **Fix actions**: `xcross plugin upgrade` (dry run, backup), Studio confirm dialog; optional `design_libraries` item.

## 12. Owner answers (2026-11-26)

- **Q1: yes, ship the upgrade button.** Condition: "keep in mind if a function could change or be renamed when the
  package or version changes". Covered by §13.
- **Q2: free** for every user (D13).
- **Timing**: plan saved for later. Do not start until the owner says go. It is listed in the Claude queue
  (`xeasy-studio/docs/claude-queue.md`, Code lane, section C).

## 13. Upgrade safety: functions that change or are renamed (owner condition on Q1)

A new plugin version, above all a major one (`constraintChange: true`), can remove, rename or change functions,
classes or parameters the app calls. Then the app no longer compiles. The upgrade must find that, say it plainly, and
make it easy to undo:

1. **Before**: show the risk.
   - The version jump. A major jump is labelled "may break your code: functions can be renamed or removed".
   - The changelog link.
   - The project files that import the package (`import 'package:<name>/…'`, counted under `lib/` and `test/`), shown
     as "used in 3 files".
2. **Baseline**: before the change, record the analyzer errors (`flutter analyze --no-fatal-infos`, or `dart analyze`,
   machine output) with the project's own Flutter SDK. The comparison then counts only **new** errors, not old ones.
3. **Upgrade**: back up `pubspec.yaml` and `pubspec.lock` (as in D12), then run the `pub` command.
4. **Automatic fixes**: run `dart fix --dry-run`. Packages can ship data-driven fixes (`lib/fix_data.yaml`) that rewrite
   renamed APIs, and Flutter's own deprecations are fixed the same way. If fixes are found, list them and offer "Apply
   fixes" (`dart fix --apply`, after its own backup of the changed files). Never apply them silently.
5. **After**: run the analyzer again and diff it against the baseline.
   - **No new errors**: done. Report the new SwiftPM verdict.
   - **New errors**: list each one with file, line and message (e.g. "The method 'show' isn't defined for
     'FlutterLocalNotificationsPlugin'"), plus the changelog link. Offer **Undo** (restore both files from the backup,
     then `pub get`) or **Keep and fix by hand**. Undo is the default button.
6. **Undo is always possible**: the backup folder `.xcross/plugin-backups/<stamp>/` holds `pubspec.yaml`,
   `pubspec.lock` and every file `dart fix` changed. `xcross plugin upgrade --undo <stamp>` restores them.
7. **Limits, said plainly in the UI**: the analyzer only catches compile-time breaks. A behaviour change (same name,
   different result) needs the developer's own test run. Studio says "Run your app and tests after upgrading".

JSON: the upgrade result event (`plugin_upgrade`) carries `from`, `to`, `backup`, `filesUsingPackage`,
`newErrors[{file,line,message,code}]`, `fixesAvailable`, `fixesApplied`, and `state`
(`ok`, `needs_fixes`, `undone`).
