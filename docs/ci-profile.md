# D82: CI and full-gate profile (2026-11-11)

Measurements are diagnostic, never test pass conditions. Every existing command and assertion remains enabled.

## Ten slowest steps

Ranked by median observed wall time. CI samples are six successful jobs; full-gate samples are two successful runs
on the rented M4/32 GB Mac, with one phone shard plus iPad and the iOS 18 smoke leg. These are different workloads,
so the ranking identifies places to investigate, not an additive prediction. Package tests overlap the default
build in `all`; phone and iPad tests overlap each other. Simulator admission includes waiting for other jobs.

| Rank | Step | Median seconds | Range | Samples |
| --- | --- | ---: | ---: | ---: |
| 1 | Full gate: default-runtime phone + iPad UI | 781 | 753–809 | 2 |
| 2 | Full gate: Swift package lane (beside build) | 158 | 133–183 | 2 |
| 3 | Full gate: iOS 18 smoke UI | 123 | 102–144 | 2 |
| 4 | Full gate: default simulator admission/setup | 122.5 | 34–211 | 2 |
| 5 | CI: string catalogs + Swift packages | 103.5 | 98–118 | 6 |
| 6 | Full gate: build for testing | 96.5 | 52–141 | 2 |
| 7 | CI: harness regressions | 95 | 88–231 | 6 |
| 8 | Full gate: iOS 18 hosted tests including launch | 75.5 | 64–87 | 2 |
| 9 | Full gate: iOS 18 simulator admission/setup | 69 | 7–131 | 2 |
| 10 | Full gate: default hosted tests including launch | 68.5 | 42–95 | 2 |

Full gates: `2957f77e490208bfed991778dec480b172f47754` (#107, 1317 s total) and
`19e7340ccbaf3b49dd0c5d543ae7d30c97fb9f9b` (#110, 1464 s total).
The iOS 18 leg totals (179/368 s) contain hosted, admission and UI steps already represented above and are not
ranked again. Default package-lane elapsed time includes compilation and all package test products.

CI job-step timestamps (one-second precision):
[42976867764](https://github.com/codemyriad/cassini-ios/actions/runs/42976867764),
[42972286291](https://github.com/codemyriad/cassini-ios/actions/runs/42972286291),
[42972232244](https://github.com/codemyriad/cassini-ios/actions/runs/42972232244),
[42972224163](https://github.com/codemyriad/cassini-ios/actions/runs/42972224163),
[42970102285](https://github.com/codemyriad/cassini-ios/actions/runs/42970102285),
[42963881354](https://github.com/codemyriad/cassini-ios/actions/runs/42963881354).
CI build-for-testing is next at 38 s median (37–44 s). Whistle regressions are below timestamp resolution in these
samples; GUI regressions take 1–2 s.
Raw job metadata and full-gate summaries are retained under `~/coordination/evidence/scw-ios-d82/` on the
coordination Mac; the original full-gate evidence is under the model-events/playback-events directories.

## Test-level hotspots

The retained #107 iOS 18 smoke log reports 28.374 s for
`AccessibilityAuditTests.testNoTextIsClippedAtTheLargestTextSize`, 12.388 s for the acceptance walk and 7.244 s for
the unavailable-recognizer flow. The #106 default-runtime logs (a separate 16 GB host, not included in the table)
report 69.029 s for the iPad screen audit and 40.834/36.852/33.174 s for largest-text/Portuguese/French clipping
audits. These exercise different screen, locale and accessibility coverage; their cost alone does not justify
removing them. Launch/navigation costs are included in test durations. Future UI work should measure shared setup
and shard balance while retaining every audit; the current change targets the measured CI serial dependency.

## Change

Run harness regressions in a separate CI job alongside package tests and the build. The harnesses use temporary
fixtures and fake tool invocations; they do not consume the package build or simulator outputs. Both jobs retain
normal failure propagation and the workflow's PR cancellation rule. The package job keeps Xcode 27.0 selection,
required conformance vectors, string validation, package tests, simulator build, embedded-minimum-OS checks and
failure artifacts. All seven Python regression scripts move together to the harness job, with the same arguments
and conformance environment. No retries, assertions, timeouts or test lists change.

This removes a serial dependency, not CPU work. It costs one extra checkout and requires an available runner for
the second job; with one runner the jobs queue and there is no latency benefit. The simulator full gate and its
`drmeyers/test-all` requirement remain unchanged. UI scheduling is already owned by #54 and is outside this PR.

## Controlled recipe comparison

On the rented Mac (Xcode 27.0, 10 CPU cores, 32 GB), warm the package/build caches, then alternate the same seven
scripts serialized before `fast`/`build`, and those scripts beside the package/build lane. Source stays at
`a34b052` for every comparison. The former CI placed Whistle/GUI after `fast`; this comparator groups all seven
harness scripts together. One `heavy-run` slot encloses the experiment; every command exit and elapsed time is
recorded. All 42 command/total records are successful, including 45 runtime regressions in each of four runs.

| Pair | Serial seconds | Overlapping seconds | Package + build lane in overlapping run |
| --- | ---: | ---: | ---: |
| 1 | 212.059 | 232.803 | 45.564 s |
| 2 | 697.374 | 239.026 | 73.668 s |

These samples do **not** establish a stable end-to-end speedup. Other compiler/emulator work drove sampled host
load above 430; runtime harness duration alone varied from 153.670 to 606.382 s. The first pair was slower after
overlapping, the second much faster. The measured scheduling effect is that the package/build lane completes
while the independent harness is still running. No CPU savings or fixed latency gain is claimed.

The first actual [two-job CI run](https://github.com/codemyriad/cassini-ios/actions/runs/42981112548) passed on
`5721186`: harness job 280 s, package/build job 406 s, starts one second apart. The entire harness job overlaps the
package/build job; their command intervals overlap for 254 s. This confirms the removed dependency in GitHub
Actions. Runner queue time and contention can still dominate. Both jobs retain their failure behavior; a passing
package job alone is insufficient to call the workflow green.

Raw `measurements.json`, per-command logs, environment metadata, driver script and CI job metadata are retained
with the profiling evidence. Final qualification uses current main (including #107) plus this workflow/docs change;
the comparison above deliberately uses identical source on both sides.

## Opt-in package builds on SP

The `CI / Package tests and build` job can run on a separate rented Mac (SP) while scw32 handles the simulator gate.
The checkout, pinned format vectors, package tests, unsigned simulator build, embedded-minimum-OS checks and failure
logs stay the same. The build targets a generic simulator and boots no devices. A dedicated runner can reduce queue
time when scw32 is busy. Compare queue, lock wait and total times on both hosts before drawing conclusions.

1. Keep the [server-side fork approval boundary](simulator-gate.md) in force. A PR can edit the workflow itself.
   Never authorize fork code on either self-hosted pool. Use a separate `codemyriad/cassini-ios` runner registration
   and work directory on SP with labels `self-hosted, macOS, ARM64, cm-ios-build`. Keep `cm-mac-m4` and release
   labels off that registration. Leave the separate Mac repository registration unchanged. SP needs no signing
   identity or private `cassini-ux` access.
2. Run the service under the same macOS account as Mac CI so both use `~/.zirmeto-heavy.lock`. Verify XcodeGen,
   CMake, Python 3, the iOS Simulator SDK and `xcrun simctl list devices` in the runner environment. Use
   `DEVELOPER_DIR=/Applications/Xcode_27.0.app/Contents/Developer` for these checks and confirm `xcodebuild -version`
   reports Xcode 27.0. The job sets this path locally, leaving the machine's default Xcode untouched.
3. With the runner online and `CM_MAC_RUNNER=cm-mac-m4` already enabled, set the Actions repository variable
   `CM_IOS_BUILD_RUNNER=cm-ios-build`. Check the assigned runner on a same-repository PR (opened, synchronized or
   reopened without `full-ci`) and a main push. On SP, `ZIRMETO_LOCK_FAST=1` makes `fast` acquire the shared lock
   and release it before `build` acquires it normally. Both waits count towards the existing 150-minute job limit.
   Ordinary local `fast` runs stay unlocked.

Schedules, manual dispatches and `full-ci` PRs include performance tests and stay on `cm-mac-m4` with the harness,
private brand comparison and GUI work. The simulator gate, screenshots, release jobs, cancellation rules and
`drmeyers/test-all` remain unchanged. Fork PRs and jobs without the original trusted opt-in use hosted `xcode-27`.

To roll back, remove **only** `CM_IOS_BUILD_RUNNER`. Newly queued trusted builds return to `cm-mac-m4`. GitHub
queues a job for its selected labels even if SP goes offline. Keep SP available until already targeted jobs drain,
including main-push evidence for TestFlight.

## Next two cuts: serial simulator residency

For a run explicitly forced to one phone then iPad (`ZIRMETO_UI_WORKERS=0`), delay the first simulator boot until
app build work has finished. A simulator has no tests to execute during that build interval. Existing
owned UI clones are shut down first; no other worktree or benchmark/screenshot clone is part of this handoff.
Normal concurrent scheduling retains its early boot.

When the existing memory policy runs iPad tests after the phone, shut down the idle phone before booting the iPad.
This also applies when the automatic memory budget selects serial execution. A permitted crash retry boots its
phone again, releasing the idle iPad first. Shutdown uses the existing bounded process runner and fails closed if
memory cannot be handed back; no test, assertion, retry eligibility, timeout or status requirement is removed.
`ZIRMETO_KEEP_SIMS=1` cannot keep an idle phone resident beside a serial iPad run.

Fixture regressions record actual device states at build/test invocations, verify every selected phone/iPad case,
keep a longer worktree prefix and benchmark clone untouched, exercise automatic serial selection, reject failed
shutdown and check that crash retry boots its phone again. The two initial ordering/ownership tests fail against
the previous script. Before/after simulator measurements use identical source and test selections, one heavy-run
slot on the rented Mac. Times are diagnostic, not pass conditions.

CI also exposed an existing file-worker cancellation handoff race: a detached worker could run before its caller
installed the forwarding handler. The real-file regression caught an extra read after Cancel. Keep the same GCD
executor, but create a structured child so cancellation is registered before enqueue. A test executor cancels at
enqueue and runs the job before enqueue returns: the old implementation starts the operation, the structured
version does not. The original first-chunk read assertion remains unchanged. Both cancellation tests and the full
Core product pass. Final qualification uses the complete gate and posted status on the final pushed head.

### Local controlled comparison

The coordinator moved the native comparisons from the overloaded rented Mac to this 16 GB, 10-core Mac
(macOS27.2.1, Xcode27.0). All compared app/test source is `f7d3abe`; only `scripts/test.sh` changes between
baseline `84af997` and candidate `f7d3abe`. One `~/.scw-heavy.lock` covers the experiment. A49s warm build is
excluded. The wrapper records device states at build/test events and forwards the original tool arguments.

Each run selects `ZirmetoUITests/testEmptyLibraryAndSettings` and
`WideScreenTests/testIPadNoteContentIsCappedAndCentred`: two planned phone cases (one device skip) and one iPad
case, with unchanged assertions and bounds. All six runs passed with identical planned coverage.

| Runtime and order | Before seconds | After seconds | Before setup/admission | After setup/admission |
| --- | ---: | ---: | ---: | ---: |
| iOS27, before → after | 544.040 | 220.248 | 289s | 126s |
| iOS27, after → before | 222.317 | 438.644 | 79s | 233s |
| iOS18.2, before → after | 225.867 | 115.853 | 99s | 53s |

Times include build, setup/admission, selected tests and shutdown. One baseline iPad runner launch required its
existing permitted retry before any test started; that attempt is retained. The first default pair was faster
after the change, the reverse-order pair slower: these samples do **not** establish a wall-time gain. The directly
observed reduction is consistent in every pair:

| Positive event | Baseline owned UI clones | Candidate owned UI clones |
| --- | ---: | ---: |
| App build starts | 1 booted phone | 0 |
| iPad tests start (including any retry) | 2: idle phone and iPad | 1: iPad |

The original #54 draft is closed; this follow-up changes no shard or test assignment. Resource residency now
matches the existing serial execution budget. Normal concurrent scheduling retains its early boot and overlap.
Raw logs/result bundles, event snapshots, driver and validated `summary.json` are retained under
`~/coordination/evidence/scw-ios-d82-serial/local-comparison/`. Earlier rented-Mac attempts are retained separately:
the full harness had one120s timeout under severe contention (the same case passed on rerun), and native UI
admission failed closed after10min at0% idle CPU. No bound was changed.
