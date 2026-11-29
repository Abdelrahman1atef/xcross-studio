# Tasks: Swift Package Manager readiness check (052)

Order matters inside a phase. Each phase ships alone. Tests name their acceptance ID (`AC-052-n …`). Run
`dart format` on edited files only, `dart analyze` from the root, and `cd packages/xcross; dart test` (plus
`packages/studio_ext` tests). Never tick a task without its test evidence.

## Phase 1: engine, offline (no network code)

- [x] **T101** Fixtures under `packages/studio_ext/test/fixtures/readiness/`: a fake pub cache and projects with plugins
  that have Package.swift + podspec, podspec only, Package.swift only, `sharedDarwinSource`, `ffiPlugin`, Dart only,
  federated (app-facing + `_ios`), path and git dependencies, and a pub workspace. **Done when** the fixtures load in a
  test and are documented in a README in that folder.
- [x] **T102** `LockedPluginResolver` (plan §3): lock → folder via package_config, else the pub cache (`PUB_CACHE`,
  Windows/POSIX defaults, `pub.dev` and old `pub.dartlang.org` host folders), else `unknown`; workspace walk-up;
  cross-check with `.flutter-plugins-dependencies`. **Done when** AC-052-2 and AC-052-3 tests pass on the fixtures.
- [x] **T103** Verdict function (Flutter's rule, plan §3 step 6) + Package.swift scan (`FlutterFramework`, `.iOS(.vN)`).
  **Done when** the AC-052-4 table test passes, including both + podspec and `ffiPlugin`.
- [x] **T104** `VerdictCache` at `<cacheRoot>/xcross/pub/verdicts.json` (D4): atomic write, tolerant of a corrupt file.
  **Done when** a second run on the same fixture reads no Package.swift (counted by a fake file system).
- [x] **T105** Studio build state: run `readPluginStatus` (via the resolver seam when `.flutter-plugins-dependencies` is
  missing) and `PodGraphPlanner.plan(offline: true)`, and map the results to `studioBuild`. **Done when** a fixture
  with an unknown pod reports `left_out`, a mapped pod reports `drafted`, and a converter-on fixture reports
  `converted`.
- [x] **T106** Flutter version reader (D10): installed SDK (existing resolver) + `.fvmrc` + `.fvm/fvm_config.json`.
  **Done when** tests cover installed only, declared only, and both differing.
- [x] **T107** Project checks (plan §5): `flutter_version`, `spm_opt_out`, `app_level_pods`, `minimum_ios`, `add_to_app`,
  `xcode_integration`. **Done when** each check has a pass test and a fail test (AC-052-5). Do not touch the
  uncommitted 051 files.
- [x] **T108** `ReadinessReport` + `xcross plugin readiness [--project] [--json] [--offline]`: text (spec §4) and
  `plugin_readiness` JSON (plan §6), wired in `plugin_command.dart` / `runner.dart`. **Done when** AC-052-1 passes with an
  HTTP client that throws on any call, and a golden test locks the text output.
- [x] **T109** Protocol: `plugin_readiness` added to `docs/protocol/xcross-events-v1.md` and `.schema.json` (engine copy).
  **Done when** the engine's schema test passes; the Studio copy follows in T301.
- [x] **T110** Doctor line (AC-052-9): a "Swift Package Manager" check in `doctor_sections.dart`, from the offline report.
  **Done when** the doctor test shows ok / warning with counts.
- [x] **T111** Host check: run on mazadat and doctory (real apps) on Windows and Linux, and record the time, counts and
  any wrong verdict in `test-plan.md`. **Done when** recorded; a host that was not run is written as "not run".

## Phase 2: engine, online advice

- [x] **T201** `PubDevClient` (D5): versions doc, `/score`, archive download; ETag + 304, a 24 h cache under
  `<cacheRoot>/xcross/pub/`, 4 requests at once, backoff, generic User-Agent, proxy-aware `IOClient`, `stale` fallback.
  **Done when** fake-HTTP tests prove ≤ 1 versions request per package per day and 0 requests on a warm run (AC-052-7),
  and offline gives `stale: true` with no error exit (AC-052-8).
- [x] **T202** Archive judge: stream the tar.gz, match `^(ios|darwin)/<name>/Package.swift$` and the podspec, store the
  verdict, delete the archive. **Done when** tested on a small real archive saved as a fixture.
- [x] **T203** `UpgradeAdvisor` (plan §4): compatible-version filter (Dart + Flutter constraints with `pub_semver`),
  candidate verdict, federated mapping to the app-facing version, `constraintChange`, bisect for the first SwiftPM
  version, beta note. **Done when** AC-052-6 tests pass for a non-federated case, a federated case, an "upgrade Flutter"
  case and a "none" case, using recorded versions docs.
- [x] **T204** Seed table: first SwiftPM versions from research.md §6, used as cache entries. **Done when** the advisor
  needs 0 archives for the seeded packages in a test.
- [x] **T205** `spm_alternatives.dart` (D9) + the 180-day freshness test. **Done when** `flutter_braintree` gets
  `alternative: braintree_flutter_plus`.
- [x] **T206** `--refresh` flag and the default online mode wired into the command; Flutter releases JSON for a declared
  but not installed SDK (7-day cache). **Done when** a full fixture run prints advice in the text and JSON.

## Phase 3: Studio (private repo `xeasy-studio/apps/studio`)

- [x] **T301** Protocol copy + `PluginReadinessReport` model + decode in `xcross_events.dart` / `project_events.dart`.
  **Done when** `protocol_schema_contract_test.dart` passes (AC-052-12).
- [x] **T302** `ProjectHealthController`: offline job on the existing triggers; online job on "Check for updates" or
  the first open of the day. **Done when** the controller tests show that no online run happens on rebuild triggers.
- [ ] **T303** Plugins tab: summary card, per-row chip and advice line, "View changelog". **Done when** widget tests
  cover ready, CocoaPods only, left out and unknown, and screenshots are attached to the PR.
- [x] **T304** Attention items for `left_out` and upgradable warnings (spec 028 `AttentionList`). **Done when** a widget
  test shows the items on Overview and Project and none for info.

## Phase 4: fix actions (owner Q1 = yes, with the rename/removal guard of plan §13)

- [x] **T401** `xcross plugin upgrade <package> --to <version> [--dry-run]`: back up `pubspec.yaml` + `pubspec.lock` to
  `.xcross/plugin-backups/<stamp>/`, run the matching `flutter pub` command, and re-run readiness. **Done when** AC-052-11
  tests pass with a fake process runner, and a dry run changes no file.
- [x] **T404** Impact before the upgrade (plan §13 step 1): count the project files under `lib/` and `test/` that import
  `package:<name>/`, and label a major jump "may break your code". **Done when** a fixture test shows the count and the
  label.
- [x] **T405** Analyzer baseline and diff (plan §13 steps 2 and 5): machine-readable analyzer output before and after,
  using the project's Flutter SDK, with only **new** errors reported (`file, line, message, code`). **Done when** a
  fixture where the new version renames a method reports exactly that error, and an old error is not reported.
- [x] **T406** Automatic fixes (plan §13 step 4): `dart fix --dry-run` lists fixes; `--apply` runs only on request, after
  backing up the changed files. **Done when** a fixture package with `lib/fix_data.yaml` that renames a method is fixed
  and the analyzer diff becomes empty.
- [x] **T407** Undo (plan §13 step 6): `xcross plugin upgrade --undo <stamp>` restores `pubspec.yaml`, `pubspec.lock` and
  the fixed files, then runs `pub get`. **Done when** a test shows the files are byte-identical to the backup after undo.
- [x] **T402** Studio "Upgrade" button: a confirm dialog naming the target version, the constraint change, the files that
  use the package, the backup folder and the changelog link. When there are new errors, the result screen lists them
  with **Undo** (the default), "Apply fixes" (when available) and "Keep and fix by hand", plus the line "Run your app and
  tests after upgrading". **Done when** widget tests cover ok / needs fixes / undone, and screenshots exist
  (AC-052-13).
- [x] **T408** Free for every user (D13): no licence or trial gate on any 052 command or screen. **Done when** a Studio
  test with a trial or unlicensed state shows the card and the button enabled (AC-052-14).
- [x] **T403** Optional `design_libraries` info item (D11) with the `dart fix` command. **Done when** tested on a 3.50
  fixture.

## Execution evidence (2026-11-29)

- The final engine run passed 83 tests across readiness, upgrades, protocol, pod planning, and plugin list/shim. The Doctor suite passed 24 tests.
- Studio passed 22 protocol, project, and licence tests. They cover refresh triggers, the four plugin states, attention items, upgrade preview, the upgrade result, Undo, and the flow for a free user.
- The upgrade regression test runs the Dart analyzer and data-driven `dart fix` against a local package. It shows the new rename error, applies the fix explicitly, and checks the restored files.
- T111 is recorded in [test-plan.md](test-plan.md). The spec permits unavailable host combinations to be recorded as not run.
- T303 passed its widget checks. The [readiness screenshot](screenshots/readiness.png) is ready to attach when a PR exists. That attachment is the remaining checklist item.
- Engine and Studio analysis exited successfully. See [test-plan.md](test-plan.md) for the wider suite failures and the list/shim regression found during review.
