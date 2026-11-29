# 052 test plan and host evidence

## Host run: Doctory on Windows

- **Run time:** 2026-11-29 13:05:09 UTC. The source CLI process took 40.2 seconds end to end, including startup, while the test suites were running. This does not establish the warm report latency.
- **Project:** `D:\Programing\Projects\doctory\doctory`.
- **Command:** `xcross plugin readiness --project <project> --json --offline` using the local engine Dart entry point.
- **Result:** completed successfully on Windows 11 Home 26H2 with Flutter 3.47.0 / Dart 3.13.0. The report found 39 iOS plugins: 29 SwiftPM-ready, 10 CocoaPods-only, 0 left out, 0 unknown, and 0 upgradable. It reported the installed Flutter version and the expected SwiftPM default band.
- **Verdict review:** the counts matched the earlier Windows run. No incorrect verdict was identified. A macOS/Xcode build was outside this host check.

## Hosts not run

- Doctory on Linux: **not run** (no native Linux host available in this environment).
- Mazadat on Windows: **not run** (no checkout found in the available project locations).
- Mazadat on Linux: **not run** (no native Linux host or checkout available).

## Automated validation

- **Engine:** The final run passed 83 tests across readiness, protocol, pod planning, and plugin list/shim regressions. Doctor passed 24 tests.
- **Studio:** 22 tests passed across protocol, Project, and licence gating. The workflow test runs with a free licence and exercises both upgrade outcomes and Undo.
- **Static analysis:** Engine and Studio analysis both exited successfully.
- **Wider suites:** The Studio extension run exposed a list/shim regression, corrected by limiting the lockfile fallback to readiness. The pod cache test also failed after a native hook rejected the SDK hash. The latest full `xcross` run reported 1,541 passed, 37 skipped, and one timeout in the live VM service output test.

## Screenshots

- [Swift Package Manager card](screenshots/readiness.png)
- [Upgrade confirmation](screenshots/upgrade-confirmation.png)
- [Upgrade with new analyzer errors](screenshots/upgrade-needs-fixes.png)

The screenshots are linked in [Studio PR #1](https://github.com/Abdelrahman1atef/XEasyStudio/pull/1).
