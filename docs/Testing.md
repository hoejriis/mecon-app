# Testing

Inherited from MeshCore One and adjusted to this repository. Simulator versions below are the ones in the `Makefile`, `scripts/test-app-ci.py` and the workflows; project and scheme names (`MC1`) are still upstream's.

## Running Tests

### Xcode

Use the Test navigator (Cmd+6) or Cmd+U to run all tests.

### Command Line

Prefer the `make` targets. Simulator passes take a per-simulator lock so concurrent sessions serialize instead of hanging:

```bash
make test-meshcore  # protocol/session package suite on the macOS host
make test-services  # transport/service package suite on the macOS host
make test-app       # full app suite on iPhone 17e / iOS 27 simulator (Makefile default OS=27.2)
make test           # the package suites and the app suite
make lint           # SwiftLint, SwiftFormat and the generated-code check (the CI linting job)
make test-scripts   # the Python script tests (the CI scripts job)
make check          # lint, test-scripts, test-packages and test-app, in the order CI runs them
```

The full app suite can take several minutes. `xcsift` prints its summary when the run ends. The periodic elapsed-time messages do not show whether tests are still making progress. Save the raw log when investigating a slow or stuck run:

```bash
mkdir -p tmp
make test-app TEST_LOG=tmp/test-app-raw.log
```

Check the command's exit status and Xcode's test summary in the raw log. `xcsift` can report zero failures even when a Swift Testing assertion failed. Look in the `.xcresult` bundle for failure details.

Pass filters, repetition settings, or a result-bundle path through `XCODEBUILD_TEST_ARGS`:

```bash
make test-app XCODEBUILD_TEST_ARGS='-only-testing:MC1Tests/LifecycleTransitionTests -test-iterations 5'
```

Use suite-level filters for Swift Testing; a method-level selector can run zero tests. `TEST_ARGS` remains available for app-only selectors, and `XCODEBUILD_TEST_FLAGS` supplies build settings to both simulator targets. These arguments are combined with `XCODEBUILD_TEST_ARGS`; `TEST_LOG` captures raw output without replacing the heartbeat.

App tests run one at a time. Parallel testing is disabled in both the generated scheme and the make targets because several suites share the key window and keyboard. `@MainActor` and `.serialized` on a suite still allow other suites to run while a test is suspended. Keep parallel testing disabled for the full app suite.

Run the SPM packages from the repository root. The make targets disable parallel testing and set Swift Testing width to one:

```bash
set -o pipefail

# Services package tests
make test-services 2>&1 | xcsift -f toon

# MeshCore package tests
make test-meshcore 2>&1 | xcsift -f toon
```

A failed package run repeats its failures (test, location and message) under `Failed tests` at the end of its output, both in `make` and in the `spm-tests` job (`ci/test-summary.sh`).

In `ci.yml`, the package-test steps of `spm-tests` and `reader-linux` run the failed tests once more, serially, when `swift test` fails (`scripts/retry_failed_tests.py`, which reads the names from Swift Testing's event stream). The step passes only if every one of them runs and passes; one that is skipped or cancels itself has not. Each is listed in the job summary and as a `Passed on a second run` warning, and needs a flake Issue. Because the job log keeps only its last lines, these jobs also end with a step that prints every such test again (from a file in `RUNNER_TEMP` named after the run, job and attempt, or the file named by `MC1_RETRIED_TESTS_FILE`) and adds the list to the job summary. There is no second run when the build failed, the run crashed or hung (the step then names the signal and the tests that were running), a failure belongs to no one test (a suite-level issue, for example), or more than five tests failed. `make` does not retry.

Use `xcsift` to get structured output. Add `-c` for code coverage or `-w` for a detailed warnings list. Run `xcsift --help` for the full flag reference.

The service-only `SettingsServiceRadioWiFi` suites run in `MC1ServicesTests`; app presentation tests share their configuration-session and firmware helpers through `project.yml`.

One workflow, `ci.yml` (name `ci`), runs on every pull request to `main` and on every push to `main`. Its jobs: `linting` (SwiftLint, SwiftFormat, and the generated-code check), `scripts` (the Python script tests), `spm-tests` (the MeshCore and MC1Services package tests, and the `MECONReaderAPI` and `MECONReaderClient` ones when those packages changed), `app-tests` (the full app suite on an iOS 27 simulator), `reader-linux` (the `MECONReaderAPI` package tests on Linux), `reader-client` (the generated [`MECONReaderClient`](../MECONReaderClient/README.md) on Linux, and that it and the contract's [reference](../MECONReaderAPI/REFERENCE.md) are what the pin gives), `reader-journey` and `reader-discovery-journey` (the two backend journeys, on Linux), and `meshcore-linux-build` (the MeshCore Linux build). A final `gate` job needs all of them and fails unless each succeeded or was skipped; its status, `ci / gate`, is the single result a merge and a TestFlight build rely on. On a push to `main` whose gate passed, a `release-candidate` job (`ci/release_candidate.py`) tags `v<MARKETING_VERSION>` on that commit unless the tag exists, a newer commit is already on `main`, or a release tag is less than two hours old (then the next green push to `main` tags it). It waits up to five minutes for the commit's `ci / gate` status to read success before tagging, then pushes the annotated tag over SSH with the repository's release deploy key (secret `RELEASE_TAG_KEY`, with the repository variables `RELEASE_TAG_SSH_URL` and `RELEASE_TAG_KNOWN_HOSTS`), because the forge starts no workflow from a push made with the job's own token. It is not part of the gate. A candidate the window skipped can also be cut without a new push: run the `release-candidate` workflow (`release-candidate.yml`) by hand on `main`. It runs the same script with `--dispatched` on main's tip, with the same checks, and fails with its reason when it tags nothing: on another ref, inside the window, when the tag exists, or when the gate is not already green (it reads the gate once, since it holds the one-job short lane that main's gate needs). A new push to a pull request cancels that pull request's earlier run; a push to `main` is never cancelled. Every job has a `timeout-minutes` limit. The Xcode jobs run on the Mac runner (label `xcode-27`). `scripts`, `gate` and `release-candidate` run on a short Linux lane (label `short`, one job at a time, for jobs of 15 minutes or less), so the gate is not queued behind long jobs. `reader-linux`, `reader-client`, `reader-journey`, `reader-discovery-journey` and `meshcore-linux-build` run in a Swift container on the shared Linux pool for public repositories (label `mecon-public`); they use no secret. `.github/actionlint.yaml` lists the self-hosted labels for `actionlint`. A first `changes` job on the short lane runs the same change filters as the jobs' own changed-files steps. When a pull request touches nothing the Mac jobs check (only `docs/` or Markdown files, say), it skips them as whole jobs, so the gate can pass without the Mac runner. On a pull request the `app-tests` job runs only on a head that carries an official approving review (one that counts towards the merge rule) from someone other than the author (not stale or dismissed), or when the pull request has the label `full-ci`; `ci/app_tests_due.py` decides this in the `changes` job, and when it cannot read the reviews the suite does not run. While a change the suite checks waits for it, `gate` fails. Reviews start no run: after the approval the author adds the `app-tests` label (or removes and adds it); on a pull request from a fork a maintainer does. Adding a label starts a new run of the same head. With `app-tests` or `full-ci` it cancels the earlier run; with any other label it waits for that run to end. A push to `main` runs every job, except a squash merge whose tree is exactly the tree its pull request's last run tested with a green `ci / gate (pull_request)`: `ci/push_tested_tree.py` checks that the commit is the merge commit of the pull request named by `(#N)` in its subject, that the trees match and that the gate passed, and then the Mac jobs, the reader jobs, `reader-linux` and `meshcore-linux-build` skip on `main` too. Anything it cannot establish runs every job. `main` then inherits the pull request run's own changed-file skips for that tree (a docs-only pull request skipped the Mac jobs on its run, for example). That is sound because the pull request's filters were computed against its base, the commit on `main` just before the merge, which carries its own gate.

The Mac jobs keep their build state between runs. `ci/cache-dir.sh` creates a directory under the runner user's home, `~/.cache/mecon-app-ci/<workflow>-<job>-<pr|main>-xcode<build>/<purpose>`, outside the job workspace: `derived-data` and `source-packages` for the app suite (`-derivedDataPath` and `-clonedSourcePackagesDirPath`, passed to `scripts/test-app-ci.py` as `APP_TEST_DERIVED_DATA` and `APP_TEST_SOURCE_PACKAGES`), `meshcore` and `services` for the package tests, `reader` for `MECONReaderAPI`, and `client` for `MECONReaderClient` (`--scratch-path`). Pull-request runs and other runs use separate directories, so a pull request's build state never feeds a run on `main`. A pull request from a fork (`CI_FORK_PR`) builds in a directory under the job's `RUNNER_TEMP` instead, removed with the job, so its build never reads or writes a kept directory. This is an extra layer, not isolation: the runner executes jobs on the host as one user, so code in any pull request the runner accepts can reach that user's home. The boundary is that a fork's pull request from someone without write access runs only after a maintainer approves it (see [CONTRIBUTING.md](../CONTRIBUTING.md#pull-requests-from-forks)). The workflow, job and Xcode build are part of the name, so two different jobs never share a writable build directory and a new Xcode starts clean. `CACHE_JOB` can name one directory for two jobs that build the same thing; no job sets it now. The runner is assumed to run one job at a time. Each call also deletes cache directories in that parent that were not used for 7 days. A cold build is only the first run after an Xcode update or a clean-up. The Makefile package targets take extra `swift test` options through `MESHCORE_TEST_FLAGS` and `SERVICES_TEST_FLAGS`. Each package-test step has an 8-minute watchdog that samples and stops a hung `swift test` and retries once; it ends with the tests, so a passing step does not wait for it. In `ci.yml`, the app suite's logs and result bundle are uploaded only when the job fails (the upload took about six minutes of the Mac runner); the advisory App Tests workflow uploads them on every run.

On a pull request, each job begins with a changed-files step (`ci/changed-files.sh`) and skips its other steps when the change touches nothing it checks, so it still reports success. A push to `main` runs every job in full (apart from the tested-tree case above), so `main`'s gate never rests on an earlier commit's result other than the same tree's. The step lists both sides of a moved file and reads file names unquoted, so a move or a non-ASCII name cannot hide a change. `linting`, `scripts`, `spm-tests` and `app-tests` are skipped for a change that touches only `docs/` or Markdown files. The `reader-*` jobs run only for changes under `MECONReaderAPI/`, `MECONReaderClient/` or `ci/backend-journey/`, and `meshcore-linux-build` only for changes under `MeshCore/`; a change to `ci.yml` runs both groups. When the base commit cannot be established the job runs.

The `scripts` job also compares the vendored Backend contracts with their pinned release tag (`MECONReaderAPI/scripts/contracts.py check`, run when `MECONReaderAPI/Contract/`, `MECONReaderAPI/scripts/` or `ci.yml` changes; it fetches the tag from the forge). An advisory workflow, "Contract drift" (`contract-drift.yml`), runs `contracts.py drift` every night and by hand: when the newest Backend release has other contracts than the vendored ones, it opens or updates one Issue that names the changed operations and schemas. It never closes that Issue and never fails for a difference. Another, "Backend latest" (`backend-latest.yml`), runs the backend journey every night and by hand against mecon-backend's newest release tag (chosen as the drift check chooses it), and beside it against the commit `reader-journey` pins (`MECON_BACKEND_REF`); `ci/backend_latest.py` resolves the two refs, and each job names what it tested in a notice and the run summary. A red newest-release job with a green pinned one means the pin needs a move or the Backend changed something the app relies on. Nothing gates on it.

The full app suite also has its own advisory workflow, "App Tests" (`app-tests.yml`), for runs outside a pull request: by hand and weekly on `main`. Start a manual run from the Actions tab's "Run workflow" button (optionally with `only` for chosen tests, `iterations`, or `animation_frames`), or with `POST /api/v1/repos/{owner}/{repo}/actions/workflows/app-tests.yml/dispatches` and a body such as `{"ref": "main", "inputs": {"only": "MC1Tests/SomeTests"}}`. The workflow has a concurrency group per ref that never cancels a running run, so manual and weekly runs on one ref queue; a run still waiting is replaced by a newer one on that ref. It uses its own cache directories. A failed advisory run ends with an `::error::` line that carries the run's URL; nothing files an Issue for it, so a failure there is followed up by hand. A full run takes about 35 to 50 minutes; the job limit is 180 minutes, which also covers waits for the simulator slot. Outside an `iterations` dispatch, a failing test runs once more (`-retry-tests-on-failure -test-iterations 2`), so a real failure still fails the job. Several imported upstream tests are timing-sensitive. Every test that failed before passing is named in the job summary and as a warning, and each one needs its own flake Issue. Switches for timing-sensitive checks are listed under "Switches for timing-sensitive checks" below. The StoreKit suites are not run in CI. Run them locally with the make targets above.

The "Review Demo" workflow (`review-demo.yml`) runs by hand only. Its UI test, `ReviewDemoTests` in the `MC1ScreenshotUITests` target, launches the Release build on an erased simulator and walks the App Review demo path as a reviewer would: onboarding, unlocking demo mode with three taps on the scan title, connecting the simulated radio and opening a conversation in Chats, with a screenshot attached at each step. The steps are described in [AppReviewNotes.md](AppReviewNotes.md). The Report action's decision logic has unit tests (`ReportActionTests`). Both run against the simulator only.

For a local app test run that saves logs and an `.xcresult` bundle, use `scripts/test-app-ci.py`. It runs `make test-app` on iPhone 17e / iOS 27.0 (the CI workflow passes a longer `--timeout`) and reuses `.derivedData` in the checkout, or the directories named by `APP_TEST_DERIVED_DATA` and `APP_TEST_SOURCE_PACKAGES` when set. It builds with four compile jobs (`-jobs 4`): one job per core swapped the shared runner host and timed out CPU-bound tests in jobs beside it.

By default the script allows 12 minutes for building and testing; the weekly CI run raises that limit. If the run exceeds that limit, it saves a process list and short stack samples to help diagnose the stall. It samples the test host only when it can identify it unambiguously on the pinned simulator. It then interrupts Xcode, gives it time to save results, and stops the process group it started. Failed runs are not retried.

The output directory contains `xcodebuild.log`, `runner.log`, `status.json`, the `.xcresult` bundle, and any stall diagnostics that were saved. If the process stops abruptly, these files may be incomplete. Choose a new output directory for each run:

```bash
python3 scripts/test-app-ci.py --artifacts tmp/app-ci-local
python3 -m unittest discover -s scripts/tests -v
```

### Backend journey

`ci/backend-journey/run.sh <mecon-backend checkout>` runs the Reader API package against mecon-backend's app test endpoint (the public facade on the synthetic world a hosted test endpoint serves), over loopback TLS. CI runs it in the `reader-journey` job of `ci.yml`, in a Linux container. Linux Foundation takes trust from the CA bundle `/etc/ssl/certs/ca-certificates.crt` alone, so the job names that file of its container in `JOURNEY_TRUST_STORE`: the script adds its certificate for the run and puts the bundle back. On macOS leave it unset; the tests trust the certificate themselves. `require-tests.sh` fails a journey that did not run its full number of tests.

Sign-in ends in a typed confirmation code. The endpoint approves each login itself; `run.sh` starts a relay (`relay_codes.py`, one long-lived process) that, every 0.3 s, asks the endpoint's control socket for the newest unconfirmed code of each of the world's addresses and writes it to `$MECON_READER_JOURNEY_CODES/<address>` (a temporary file, then a rename; removed when none is left). The tests read that file and type the code in, as a user would from the link's page. A code is never printed. Without `MECON_READER_JOURNEY_CODES` (a hosted endpoint), journeys that have to sign in are skipped, unless the Backend still signs in on the poll. The app suite runs on a busy runner, so its journey retries a sign-in that timed out (up to three tries, each error printed) and waits up to 30 s for a screen.

The package journey also covers the coverage-sources routes (issue, replay, consent, list, rotate, revoke, a foreign source, and sign-out revoke) through the typed client and the stored-credential provider on its in-memory store; CI pins the Backend release for it in `ci.yml`; that release can serve an older Reader API revision than the pin.

The endpoint-discovery journey (`EndpointDiscoveryJourneyTests`, CI job `reader-discovery-journey`) runs the same script with `JOURNEY_HOST=localhost`, because endpoint discovery's public catalogue lists no address literal, and the endpoint served over https with its throwaway certificate; that certificate is trusted for the run only. CI pins that job to its own mecon-backend commit in `ci.yml`, separately from the pin above.

`MeconBackendJourneyTests` in the app suite does the same for the app's screens. Two synthetic users of different fleets sign in through `MeconBackendModel`. The MECON Backend page and the conversation view are rendered in a window. Each user's own conversations and messages must show, and the other user's must not. The suite is skipped unless the endpoint is running. The `app-tests` job starts the endpoint with `run.sh <checkout> <python> -- <command>`, which runs the command with `MECON_READER_JOURNEY_URL`, `_CA`, `_DOMAIN`, `_ALICE_TEXT` and `_CODES` set, together with their `TEST_RUNNER_` copies for the simulator test host. The session cookie is kept in memory there, because Keychain writes block on the unsigned CI simulator.

### Observing a flow

`scripts/observe.sh backend-signin` runs one UI flow (`ObserveFlowTests` in the `MC1Screenshots` scheme) on a simulator against the journey Backend and prints a folder holding the app's debug log (`persistent-log.txt`), the row counts of its SwiftData store (`store-summary.txt`), its "Export Debug Logs" file (`diagnostics.txt`), a screenshot per step (`screenshots/`) and the Backend's log (`backend.log`). Set `MECON_BACKEND_DIR` to a mecon-backend checkout and `MECON_BACKEND_PYTHON` to a Python with its dependencies; the script's header lists the other settings. It passes the app `--mecon-backend <url> --mecon-backend-ca <pem>`, which a Debug simulator build accepts for a loopback URL only and trusts that one certificate for. The script also works when the flow fails; it then exits non-zero and keeps what there is.

On its own, `run.sh` keeps the endpoint's log as `<folder>/backend.log` when `JOURNEY_OUT=<folder>` is set.

### Push flow

`scripts/push_flow.sh` checks what a push does to the running app, with no Backend. It launches a Debug build in a simulator with `-screenshotMode --push-flow <folder>` (the in-app synthetic Backend, here with `push_native`), runs `PushFlowTests` (in the `MC1Screenshots` scheme), and while the app is in the background adds a message to the Backend, sends `MC1Tests/Fixtures/push/visible.apns` with `simctl push` and hands `refresh.apns` to the app, which gives it to its own app delegate. The test passes only when the visible notification showed, the handler logged `push fetch result=refreshed`, the app read the new message and the conversation shows it. The `app-tests` job of `ci.yml` runs it after the app suite, on the same simulator and build.

The refresh is not sent with `simctl push` because on the iOS 27.2 simulator that never calls the app's background fetch handler, with or without an alert in the payload, and it refuses a content-only payload.

`scripts/push_sim.sh <bundle id> <payload.apns>` sends one payload with something to show, such as `visible.apns`, to a booted simulator by hand (`PUSH_SIM=<udid>` picks one; a Debug build is `io.github.hoejriis.mecon.dev`). The app must be allowed to notify.

### Fake companion

`scripts/fake_companion.py` stands in for a radio with a WiFi companion interface: it speaks enough of the frame protocol over TCP to pair, sync two contacts and a channel, accept a send, acknowledge a direct message and deliver incoming direct and channel messages that you inject. Nothing is transmitted.

```bash
scripts/fake_companion.py --port 5000 --control-port 5001
# then start a Debug build with: --wifi-connect 127.0.0.1:5000 -collectDebugLogs YES
echo '{"cmd": "direct", "from": "Bob", "text": "hello"}' | nc 127.0.0.1 5001
echo '{"cmd": "channel", "channel": 0, "from": "Alice", "text": "hello all"}' | nc 127.0.0.1 5001
```

`{"cmd": "status"}` lists what the app sent; `--command-file <file>` takes the same lines appended to a file. `FakeCompanionEndToEndTests` (MC1Services, macOS) runs the app's connection stack against it: a direct message is acknowledged and answered, and the debug log records the acknowledgement and both incoming messages. The log buffer and its setting are process-wide, so CI runs this suite in a `swift test` of its own.

### Simulator slot

Only one simulator workload runs per host at a time. The CI Mac runner shares its host with local simulator work, and CI runs have failed on timing while a second simulator was running. `scripts/sim_slot.py` (Python standard library, macOS and Linux) is a host-wide `flock` around a command:

```bash
python3 scripts/sim_slot.py [--wait SECONDS | --try] [--label TEXT] -- <command...>
python3 scripts/sim_slot.py --label "targeted tests" -- make test-app TEST_ARGS=-only-testing:MC1Tests/LifecycleTransitionTests
```

It exits with the command's status and passes signals on to it. While it waits it prints, once a minute, who holds the slot and since when. `--wait` caps the wait and `--try` does not wait at all; both exit 75 when the slot is not free. The lock ends with the `sim_slot.py` process, however that ends. A command that outlives a killed `sim_slot.py` no longer holds it. A call made inside the slot does not wait for it again.

`scripts/test-app-ci.py` (the whole test run; the time limit starts once it holds the slot) and `scripts/push_flow.sh` take the slot themselves. The CI and App Tests workflows boot their simulator inside the slot. The Screenshots workflow runs its simulator setup step and its test step whole inside the slot, in both the capture and the acceptance job. `make test-app`, `scripts/observe.sh`, a direct `xcodebuild` or `swift`-driven simulator run, and the Review Demo workflow's boot and UI run do not take the slot: wrap them in `sim_slot.py`.

The slot covers simulator work only. CPU-bound CI jobs, such as the Reader package tests and journeys, take no slot, and a local build beside them has made their timing-bound tests fail. Run local heavy work at background priority with `scripts/low_priority.sh`:

```sh
scripts/low_priority.sh swift test --package-path MECONReaderAPI
python3 scripts/sim_slot.py --label "targeted tests" -- scripts/low_priority.sh make test-app TEST_ARGS=-only-testing:MC1Tests/LifecycleTransitionTests
```

It uses `nice -n 19`, not macOS's `taskpolicy -b`, because background QoS also throttles disk and made local runs overrun their own time limits on a busy host. With `CI` or `GITHUB_ACTIONS` set, the command runs as is. Set `MC1_LOCAL_PRIORITY=normal` to run a local command at normal priority, for example when the host is otherwise idle. `scripts/test-app-ci.py` runs its build and tests through it. When `scripts/retry_failed_tests.py` refuses to retry, it prints the host's load average, so many failures at once on a busy host read as load.

| Variable | Effect |
|----------|--------|
| `MC1_SIM_SLOT=off` | Runs without the lock, on a machine that does not need it |
| `MC1_SIM_SLOT_DIR` | Lock, holder and log folder (default `~/Library/Caches/mc1-sim-slot`). The lock covers callers that run as the same user with the same folder; it does not reach another user's |
| `MC1_SIM_SLOT_LABEL` | What those waiting see. Defaults: `test-app-ci <first -only-testing, or full>`, `push_flow`, else the command's name |
| `MC1_SIM_SLOT_WAIT` | The wait in seconds when neither `--wait` nor `--try` is given; unset waits without limit. The app suite jobs and both Screenshots jobs set 1800 |

`slot.log` in the same folder gets a line per acquire and release (time, pid, seconds waited, exit status, label), and one when a wait times out. A holder killed with `SIGKILL` leaves no release line.

## Acceptance steps

Every acceptance step on a device starts by confirming the build identity line, in the footer of Settings (and in the `=== Backend ===` section of the diagnostics export, Settings > Feedback > Diagnostics):

```
0.1.9 (42, 0123abcd) · contract 1.0.0-draft.28 · mecon.cloud (signed in)
```

It is version (build, commit) · the Reader API contract the app was built against · the configured Backend's host with its state (`signed in`, `offline`, `signing in` or `signed out`), or `no Backend`. A build other than a TestFlight build shows `dev` for the commit unless `MECON_COMMIT` was passed to `xcodebuild`. If the line differs from the one the step names, stop and report the line.

The `=== Backend ===` section ends with the last 500 Reader API requests and synchronization steps of the running app, oldest first (`MeconWorkLog`): time, method, path template, status, duration, error kind and request id, or the step's name, outcome, duration and item count. It holds no URL, query, server text, name or message, it is kept in memory only (a restart empties it), and Clear Debug Logs empties it too. The app sends each request with a fresh `X-Request-Id`, so a line here names one request.

### Simulator acceptance tests

`MC1ScreenshotUITests/AcceptanceTests.swift` checks the acceptance steps a simulator can, one test per step, and saves a screenshot named `acceptance-…` for the step. The `acceptance` job of `screenshots.yml` runs them by hand and on every `v*` tag and uploads the screenshots, logs and result bundles. They do not replace a step that needs a device or a radio.

| Behaviour | Checked in the simulator | Not checked |
|---|---|---|
| Build identity | The Settings build identity line: version (build, commit), contract, Backend host and state | The commit a TestFlight build records (a local build shows `dev`) |
| Demo mode | Onboarding, three-tap demo unlock, demo chats listed, Demo Mode on in Settings | The "Continue in Demo Mode" label, which only a device build has (the test is skipped) |
| Active coverage | Active coverage asks for consent and location, then the test can be run | Running the test against real repeaters |
| Invitation link | An invitation link opens Settings > MECON Backend and starts a join | iOS handing a tapped `mecon.cloud/join` link to the app |
| Going offline | Offline banner, unlock, a typed draft kept with its reason and no Send button, and offline mode starting while the app stays open | A real loss of network |
| Backend in the header | The header with the Backend connected and no radio, both connected, and neither: the Backend button's state, the pill's text, the button on every tab and where it leads | A radio lost while the Backend stays connected: the simulator never searches for one (`BackendHeaderRadioSearchTests` covers it) |
| Returning online | The banner clears, Send returns and the draft is still there, after returning to the app | Noticing a returned network path |
| Radio and Backend "Public" channels | The radio's "Public" and "Public (Backend)" are listed and titled apart | The radio of a device and the Backend of a real account |
| Leaving a channel | Leave shows on the private channel's row only, and asks first | Leaving: the demo Backend does not carry the change out |
| One message by both paths | A message with the same packet hash in the radio's store and the Backend's history is one row with both path marks | That a radio and a real Backend compute the same hash for a reception |
| One timeline and sending | One timeline with a Backend message and the radio's own, and a Backend send that ends up in the history once, with nothing left pending | A send through a connected radio, and anything over the air |

The tests run in two classes, each on a fresh install (`AcceptanceDemoTests` starts at onboarding). The build must be signed ad hoc (`CODE_SIGN_IDENTITY=-` without `CODE_SIGNING_ALLOWED=NO`), since coverage needs the Keychain. To run one class:

```bash
make generate
xcrun simctl uninstall <udid> io.github.hoejriis.mecon.dev
xcodebuild test -project MC1.xcodeproj -scheme MC1Screenshots -destination 'platform=iOS Simulator,id=<udid>' \
  -only-testing:MC1ScreenshotUITests/AcceptanceTests -derivedDataPath .derivedData -parallel-testing-enabled NO CODE_SIGN_IDENTITY=-
```

The tests that need a radio and a Backend side by side (channel titles, leaving a channel, the merged timeline and sending, and the device-assignment offers) add `-screenshotAcceptanceData` (with `-screenshotMode`, Debug simulator builds only): the synthetic Backend's identity is then the simulated radio's, and it serves a "Public" channel, contact and channel lists, a conversation the radio also holds, two offers to assign a device, and Backend sends. Without it the demo data, and so the README screenshots, are unchanged.

Offline and back is switched by a Debug-simulator-only launch argument, `-screenshotOfflineFile <path>` (with `-screenshotMode`): the synthetic Backend is unreachable while that file exists. `-screenshotNoRadio` starts the same demo with no radio connected.

### Push

What the simulator checks (the push flow and the unit tests): a Debug build (entitlement `aps-environment: development`) asks for a device token and logs `push token received prefix=…` or `remote notification registration failed …`; a `refresh.apns` payload handed to the app delegate of the backgrounded app makes it read the conversation again and logs `push fetch result=…`; the registrar's requests to the Backend are covered by `NativePushRegistrarTests`, and both payloads by `PushAppDelegateTests`.

What only a device with a TestFlight build adds: that a push reaches the handler and a content-only one wakes the app, that the Backend's sender reaches the device through APNs (the production environment, the sender's key and topic, and the payload it really sends), and how iOS throttles and schedules background pushes.

## CI scripts and the release flow

The scripts under `ci/` are called by the workflows in `.github/workflows/`. Python tests for them are in `scripts/tests/`; run them all with `python3 -m unittest discover -s scripts/tests` (see Command Line above).

| Path | Purpose |
|---|---|
| `ci/changed-files.sh` | Decides from the changed files whether a job has anything to do. It answers "run" when it cannot tell. |
| `ci/push_tested_tree.py` | On a push to `main`, detects a tree that the pull request's own run already tested, so the Mac jobs are not repeated. |
| `ci/cache-dir.sh` | Prints the per-job build-cache directory on the runner and removes stale ones. |
| `ci/backend-journey/run.sh`, `relay_codes.py` | Start mecon-backend's app test endpoint and run the Backend journey against it (see above). |
| `ci/app_tests_due.py` | Decides whether a pull request's run includes the app suite: an approved head, or the `full-ci` label. |
| `ci/backend_latest.py` | Resolves the two mecon-backend refs of the "Backend latest" workflow: the newest release tag and the pinned commit. |
| `ci/test-summary.sh` | Runs a `swift test` command and, when it fails, repeats the failures at the end of the output. |
| `ci/upstream_delta.py` | Checks that [upstream-delta.tsv](upstream-delta.tsv) matches the difference from the pinned upstream commit. |
| `ci/release_candidate.py` | Tags a release candidate from a green `main`, at most once per two hours, when the version in `project.yml` has no tag yet. |
| `ci/testflight_gate.py` | Refuses a TestFlight build unless the tag is `vX.Y.Z`, the commit is on `main`, every `MARKETING_VERSION` equals the tag and the commit has a green `ci / gate` status. |
| `scripts/testflight_status.py` | After the upload, polls App Store Connect with the job's API key until the build's `processingState` is `VALID`; fails on `INVALID` or `FAILED`, and only warns after 25 minutes. |
| `scripts/sitting_sheet.py` | Collects the owner steps of the open `Awaiting UAT` Issues into one comment (see [CONTRIBUTING.md](../CONTRIBUTING.md)); run by the `sitting-sheet` job of `testflight.yml` after each upload, with the build number, and by `sitting-sheet.yml` by hand. |
| `ci/theme-contrast.py` | Prints the WCAG contrast of every colour pair the theme draws; each text pair must reach 4.5:1. |
| `ci/render-app-icon.sh` | Renders the app icon artwork to a 1024 px PNG. |
| `ci/sideload.xcconfig` | Defines the `SIDELOAD` compilation condition for an unsigned sideload build. No workflow in this repository uses it now. |
| `scripts/test-app-ci.py` | Runs the hosted app suite with a time limit, heartbeats and retained Xcode output; the simulator and the cache directories come from environment variables the workflow sets. |

The release flow:

1. Raise `MARKETING_VERSION` in `project.yml` (every target) in a pull request.
2. When that is merged and `main` is green, `release_candidate.py` pushes the tag `vX.Y.Z`.
3. The tag runs `testflight.yml`, which runs `testflight_gate.py` before it reads any signing secret, then builds a signed Release build and uploads it to TestFlight for internal testing. The job then waits for App Store Connect to process the build and records `TestFlight build <n> (<version>, <commit>) processingState=<state> at <UTC time>` in its log and on the sitting sheet (a sheet rewritten by hand with `sitting-sheet.yml` does not carry that line). On `INVALID` or `FAILED` the upload job fails and the `sitting-sheet` job is skipped: there is no sheet for an unusable build, and the state line is then only in the job log.
4. Each release is its tag, listed on the [tags page](https://git.deimos.dk/hoejriis/mecon-app/tags). Nothing goes to the App Store.

## Test Targets

| Target | Package | Framework | Scope |
|--------|---------|-----------|-------|
| `MC1Tests` | Xcode project | Swift Testing | ViewModels, AppState, views, models, utilities |
| `MC1ServicesTests` | MC1Services (SPM) | Swift Testing | Services, transport, persistence, connection management |
| `MeshCoreTests` | MeshCore (SPM) | Swift Testing | Protocol parsing, crypto, transport codecs |
| `MECONReaderAPITests` | MECONReaderAPI (SPM) | Swift Testing | The Reader API client, its models and the Backend journeys |
| `MECONReaderClientTests` | MECONReaderClient (SPM) | Swift Testing | The generated Reader and coverage clients |
| `MC1ScreenshotUITests` | Xcode project | XCTest | Screenshots, acceptance steps and flows; in the `MC1Screenshots` scheme, not in `make test-app` |
| `MC1AccessibilityUITests` | not in `project.yml` | XCTest | VoiceOver checks on the `MC1AccessibilityFixture` app. Not wired in: no target builds them, so they never run |

The unit test targets use Swift Testing (`@Suite`, `@Test`, `#expect`), including the byte-level protocol compatibility tests in `MeshCoreTests/Validation/` and `MeshCoreTests/Protocol/`. The keyboard and scroll suites cover these 25 cases:

| Suite | Cases | What it tests |
|-------|-------|-------------------|
| `NativeViewportScrollPreservationTests` | 13 | Keeping the bottom or reading position visible as the viewport, insets, composer, rows, or layout change; dragging, deceleration, and scroll offset limits |
| `ChatKeyboardTransitionTests` | 5 | Keyboard alignment, tall rows staying visible, initial and saved reading positions, and focusing the composer near the bottom |
| `ChatKeyboardTransitionClassificationTests` | 3 | Distinguishing modal, interactive navigation, and noninteractive navigation transitions |
| `ChatKeyboardSheetDismissalTests` | 3 | Focus and keyboard behavior when a sheet closes |
| `ChatChannelKeyboardTypingTests` | 1 | Typing in the channel composer used by the app |

The three transition-classification cases run as separate inputs to one parameterized test.

Transition tests attach `samples.json`, `notifications.json`, and all captured PNGs to the test results. Viewport tests attach text and images when they fail. Each test cleans up the state it creates: restoring windows and controllers, dismissing the keyboard, stopping recorders, and shutting down test instances of `AppState`.

When a test waits for SwiftUI to lay out a change, use `await` and check the rendered size or position until a deadline. A synchronous nested `RunLoop` can prevent pending `MainActor` work from running. The row-growth test checks the reading position while it waits for the new row height, then makes its final assertions.

## Mock Patterns

Mocks are **protocol-based Swift actors** with a consistent structure:

```swift
public actor MockChannelService: ChannelServiceProtocol {
    // MARK: - Stubs
    public var stubbedChannels: [Channel] = []

    // MARK: - Recorded Invocations
    public private(set) var fetchChannelsInvocations: [Void] = []

    // MARK: - Protocol Methods
    public func fetchChannels() async throws -> [Channel] {
        fetchChannelsInvocations.append(())
        return stubbedChannels
    }

    // MARK: - Test Helpers
    public func reset() { ... }
}
```

- **Stubs** (`stubbedXxx`) provide configurable return values
- **Invocation arrays** (`xxxInvocations`) record every call for assertion
- **`reset()`** clears recorded state between tests
- Actor isolation provides thread safety under strict concurrency

Protocol-based mock actors live in `MC1ServicesTests/Mocks/`; app-layer test doubles are defined inline alongside the tests that use them in `MC1Tests/`.

## ServiceContainer.forTesting()

Creates the full service graph backed by in-memory SwiftData storage:

```swift
let transport = SimulatorMockTransport()
let session = MeshCoreSession(transport: transport)
let container = try await ServiceContainer.forTesting(session: session)
```

- Uses `PersistenceStore.createContainer(inMemory: true)` for zero disk I/O
- Takes an optional `radioID` (default: synthesized `UUID()`) to scope the per-radio stores
- Cross-service callbacks are established by `ServiceContainer.init`; `ServiceContainerWiringTests` verifies those connections via `forTesting()`
- `SimulatorMockTransport` is a production actor (`Simulator/SimulatorMockTransport.swift`) that satisfies `MeshTransport` with no-op operations

## Test Utilities

| Utility | Location | Purpose |
|---------|----------|---------|
| `MutableBox<T>` | `MC1Tests/Helpers/TestHelpers.swift` | Captures mutable values in async closures under strict concurrency |
| `TestClock` | `MeshCore/Tests/MeshCoreTestSupport/TestClock.swift` | Advances virtual time for MeshCore and MC1Services tests using an injected `Clock` |
| `DeviceDTO.testDevice()` | `MC1ServicesTests/Helpers/DeviceDTO+Testing.swift` | Factory with sensible defaults for building test fixtures |
| `SimulatorMockTransport` | `MC1Services/.../Simulator/SimulatorMockTransport.swift` | No-op `MeshTransport` for creating sessions without hardware |
| `PythonReferenceBytes` | `MeshCoreTests/Fixtures/PythonReferenceBytes.swift` | Static byte arrays from the Python reference implementation |

For delays and timeouts, inject a `Clock`. Before advancing a `TestClock`, check `sleeperCount` to confirm the code has started waiting. For event ordering, subscribe before sending events. For task ordering, wait for a signal that the relevant work has started or finished. A sleep or `Task.yield()` does not prove another task is ready. Use real-time deadlines when waiting for external systems or detecting stuck test setup.

The Companion interoperability matrix, with the simulated-fixture test for each operation, is in [COMPANION_MATRIX.md](COMPANION_MATRIX.md).

## Conventions

- **`@MainActor` on test suites**: Any test interacting with `AppState` or `ConnectionManager` annotates the `@Suite` or `@Test` with `@MainActor`.
- **App-layer tests** instantiate `AppState` directly. Tests that change preferences pass an isolated `UserDefaults` suite and call `shutdown()` before cleaning it up.
- **Service-layer tests** use `ServiceContainer.forTesting()` or inject individual mock actors.
- **MeshCore tests** are self-contained with no external dependencies.

## Switches for timing-sensitive checks

The app suite runs on the forge's own Mac runner (`macos`, `xcode-27`; iPhone 17e, iOS 27 simulator). These checks failed intermittently on GitHub's shared hosted runners, so two switches turn them off (pass `TEST_RUNNER_<switch>=1` to xcodebuild). The pull-request run sets `MC1_SKIP_ANIMATION_FRAME_CHECKS` and runs the search-preservation checks. Local runs set neither. The weekly App Tests run on `main`, and a manual one with `animation_frames` set to `on`, run the animation-frame suites and keep their captured frames under `frames/` in the run's artifact.

Each animated-inset test also prints one `TiledInsetFrames` line to the test log. It gives the most unpainted height in the sampled strip, split into reservation grey (`grey`, the reservation reached into the strip) and anything else (`other`, background showing through a gap), with the longest sample render (`maxRenderMs`) and how far the reservation moved while a sample was rendered (`drift`, `maxDrift`). A sample with an unpainted row keeps its frame as `worst-unpainted.png`.

| Check | Switch | Why it exists |
| --- | --- | --- |
| Settings navigation tests (`SettingsTabNavigationTests`): typing a search query on the Translate Into page and expecting it to survive a tab switch, a resize or a disconnect | `MC1_SKIP_SEARCH_PRESERVATION` | On the shared hosted simulator the page's search controller sometimes dropped the query after a resize to compact height, or never settled after activation. The navigation itself is checked either way. On the forge's Mac runner the check is on; it passed in 4 full runs and 10 repeated runs, then once failed to settle after activation and passed on retry, so a rare retry is expected there. |
| Chat keyboard transitions (`ChatKeyboardTransitionTests`) and the animated bottom inset (`TiledViewAnimatedInsetTests`), whole suites | `MC1_SKIP_ANIMATION_FRAME_CHECKS` | They sample intermediate animation frames and measure positions to within 2 points. On a shared hosted runner frames were dropped or late, and rows were left 7 to 13 points unpainted in some runs. On the forge's Mac runner they passed in 11 runs and failed in the 12th the same way (a row left 12 points unpainted while the inset collapsed). The four full runs with them on since then have all passed. The pull-request run keeps them off; the weekly App Tests run on `main` runs them. |

## File Organization

```
MC1Tests/
├── AppState/          # AppState sub-object tests
├── Extensions/        # Data extensions, battery info, error dispatch
├── Formatters/        # Message path formatting
├── Helpers/           # MutableBox and other test utilities
├── Localization/      # Localized label tests
├── Models/            # Data model tests
├── Protocol/          # CLI response, LPP display
├── Services/          # Elevation, preview cache, image detection
├── State/             # Message event stream, send queue
├── Theme/             # Theme structure and contrast
├── Utilities/         # Demo mode, mention utilities, scroll policies
├── ViewModels/        # ViewModel unit tests
└── Views/             # View-level logic tests

MC1ServicesTests/
├── Connection/        # Connection model/store tests
├── Helpers/           # Test fixture builders
├── Mocks/             # Protocol-based mock actors
├── Models/            # DTO and connection model tests
├── Services/          # Per-service unit tests
├── Transport/         # BLE phase and state machine tests
├── Utilities/         # Device identity, hashtag utilities
└── (root)             # ServiceContainer wiring, sync coordinator tests

MeshCoreTests/
├── Events/            # EventDispatcher and filter tests
├── Fixtures/          # Reference byte arrays
├── Helpers/           # Polling and other test utilities
├── Protocol/          # PacketBuilder command tests
├── Session/           # Session timeout and lifecycle tests
├── Transport/         # WiFi codec and transport tests
└── Validation/        # Byte-level protocol tests

MECONReaderAPI/Tests/MECONReaderAPITests/        # Reader API package
MECONReaderClient/Tests/MECONReaderClientTests/  # Generated clients
MC1ScreenshotUITests/                            # UI tests in the MC1Screenshots scheme
MC1AccessibilityUITests/                         # Not in project.yml; never run
MC1AccessibilityFixture/                         # Their fixture app; not in project.yml
```
