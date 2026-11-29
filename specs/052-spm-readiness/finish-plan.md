# 052 completion plan

Work through these steps in order, preserving the existing uncommitted 051 files. Each step is complete only after its stated checks pass and its task checkbox is updated.

## Step 1 — Complete offline engine evidence

- T101: add checked-in plugin/project fixtures and load them from tests.
- T103–T108: complete verdict and cache cases, all Studio build-state mappings, installed/declared Flutter combinations, pass/fail project checks, and command text/JSON contracts.
- T110: add the doctor integration test for ready and warning counts.
- Run focused Studio extension and xcross tests; format and analyze the changed packages.

**Pass when:** offline AC-052-1 through AC-052-5 and AC-052-9 are covered by passing automated tests.

## Step 2 — Complete online advice

- T201–T204 and T206: finish cache/retry/concurrency/outage coverage, keep a real archive fixture, cover all advisor cases including federated plugins, verify the seed table, and implement the declared-but-not-installed Flutter release lookup.
- Keep T205's existing alternative/freshness coverage.
- Run the focused Pub.dev and advisor tests without requiring live network access.

**Pass when:** AC-052-6 through AC-052-8 pass with fake HTTP and recorded package data.

## Step 3 — Verify Studio integration

- T301–T304: run the protocol contract, add controller trigger tests, test the Plugins card states, and test attention items.
- First diagnose why the Flutter test command exited without output; use the repository's supported Flutter test invocation and capture its exit status/output.
- Capture screenshots if the required PR evidence can be generated locally.

**Pass when:** AC-052-10 and AC-052-12 pass in Studio automated tests.

## Step 4 — Complete safe upgrade behavior

- T401, T404–T406: rerun readiness after upgrade, verify the major-change warning and importer count, test that only new analyzer errors are shown, and exercise backup/apply/undo for automatic fixes.
- T402 and T408: test confirmation/results/undo in Studio and verify the feature is available without a trial/license gate.

**Pass when:** AC-052-11, AC-052-13, and AC-052-14 pass in engine and Studio tests.

## Step 5 — Host checks and closeout

- T111: retain Doctory on Windows evidence; run the remaining project/OS combinations when their checkout and host are available, recording unavailable combinations as not run.
- Run final relevant tests and analyzers, inspect the diffs, and update checkboxes only for evidence-backed tasks.
- Mark the local implementation complete when the acceptance tests pass. Record unavailable hosts under T111 and track the PR screenshot attachment under T303.

**Current external dependencies:** a Linux host is needed for Linux runs; the Mazadat checkout must be located or provided for its checks. These do not block continued local implementation and test work.

## Closeout

The implementation and focused suites passed. The test plan lists the Windows Doctory run, unavailable hosts, and the wider suite results. T303's screenshots are linked in [Studio PR #1](https://github.com/Abdelrahman1atef/XEasyStudio/pull/1).
