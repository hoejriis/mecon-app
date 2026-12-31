# Upstream baseline

mecon-app is based on [MeshCore One](https://github.com/MeshCore-One/MeshCoreOne). This page records the pinned upstream revision, how upstream changes are merged, where this repository differs from upstream, and the licenses of what the baseline ships.

## Pinned revision

| | |
|---|---|
| Upstream repository | https://github.com/MeshCore-One/MeshCoreOne |
| Tag | `v1.9.0` |
| Commit | `afbd9d9a08e1484a87087f64da26ab54115239b9` |
| Import method | `git merge --allow-unrelated-histories --no-ff`, so upstream's full history and authorship are kept |

## Merging a newer upstream release

1. Add upstream as a read-only remote:
   `git remote add upstream https://github.com/MeshCore-One/MeshCoreOne.git` and `git remote set-url --push upstream DISABLED`.
2. Fetch the release tag: `git fetch upstream tag vX.Y.Z --no-tags`.
3. On a branch from `main`, run `git merge --no-ff vX.Y.Z`. Resolve conflicts, keeping the local changes listed below.
4. Update the pinned revision above and the license inventory if dependencies changed.
5. Update [upstream-delta.tsv](upstream-delta.tsv) (one line per modified, deleted or renamed upstream path, with a key from the table below, sorted by path) and run `python3 ci/upstream_delta.py` until it passes. Renames are found by git's rename detection (`-M`, 50 % similarity): an upstream file that is renamed and then heavily edited shows as deleted (`D`) plus an added file. Moving the pin is the one change the check cannot judge; review it against the upstream tag.
6. Open a pull request. Merge it with a merge commit, never squash or rebase, so upstream history stays intact.

Only tagged upstream releases are merged, never an upstream branch head.

## Local changes to upstream files

Each row has a key. [upstream-delta.tsv](upstream-delta.tsv) lists every upstream file that is modified, deleted or renamed against the pinned commit, with the keys of the rows that explain it (the main one first). CI checks that the register matches the tree (`python3 ci/upstream_delta.py`).

| Key | Change | Reason |
|---|---|---|
| `readme` | `README.md` is this project's own. Upstream's README is kept as [docs/UPSTREAM_README.md](UPSTREAM_README.md). | The repository describes mecon-app. |
| `upstream-release-workflows` | Upstream's `.github/workflows/testflight.yml`, `build-ipa.yml` and `cla.yml` (and `CLA.md`) removed | They publish upstream's builds and need upstream's signing secrets. This project's own TestFlight workflow is listed below. |
| `pr-checklist` | `.github/workflows/pr-checklist.yml` removed | It runs on `pull_request_target` and checks upstream's contribution checklist. |
| `ci-workflows` | Upstream's `test.yml`, `lint.yml`, `meshcore-portability.yml` and the added `reader-api-adapter.yml` folded into one `.github/workflows/ci.yml` with a final `gate` job; the Xcode Build job is gone; docs-only changes skip the app checks; pushes to `main` run it | The forge's single Mac runner is shared by every app check, and one `ci / gate` status is the single result to require. App Tests builds the app on every approved pull request head, so a separate build was a second copy. |
| `app-tests-workflow` | `.github/workflows/app-tests.yml` added | Added for this project: the full app suite on demand and weekly, as an advisory workflow. The pull-request run is a job of `ci.yml`. |
| `dependabot` | `.github/dependabot.yml` removed | This forge does not run it. |
| `repo-templates` | `.github/FUNDING.yml` and `.github/PULL_REQUEST_TEMPLATE.md` removed | They name upstream's maintainer and process. |
| `identity-rename` | App identity renamed to MeshContinuum (short form mecon): display name, bundle identifiers (`io.github.hoejriis.mecon.app` Release, `io.github.hoejriis.mecon.dev` Debug, `.widgets` for the extension; XcodeGen `bundleIdPrefix`), URL scheme `mecon://` (`meshcore://` is unchanged), exported backup type identifier, widget control kind, fastlane and CI-script identifiers, and the app-name values in the localized strings and generated `L10n.swift`. Strings keys, `com.pocketmesh.*` persistence and keychain keys, and upstream credits and links are kept. | The app is a separate product with its own identifiers. |
| `iap-removal` | In-app purchases removed: `StoreCatalog`, `StoreService`, `StoreState`, `StoreServiceError`, the Support Development screens, the purchase tests and `MC1.storekit`, the `test-store` make target, and the Support rows in Settings and What's New. `Theme` loses its `productID`; `ThemeService` no longer takes a store (upstream's locked-theme preview sheet and Support settings row are removed). The tip jar's remaining strings went too: every `Support.*` key in `Settings.strings`, in every locale, with the regenerated `L10n.swift`. | Every theme is free, and the app has no tip jar or store. |
| `theme-removal` | Theme selection removed: the app uses only the MeshContinuum palette (`Theme.meshContinuum`); the other themes, their colour assets, the theme picker and `ThemeRegistry` are deleted, `ThemeService` always reports MeshContinuum and drops a stored theme id (`selectedThemeID`), and Settings → Appearance keeps only the light/dark setting, which follows the system by default. The leftovers went with it: the localized strings of the theme picker, preview card, theme names, purchase-era theme texts (`Appearance.Themes.*`, `Appearance.MoreThemes.*`, `Appearance.Preview.*`, `Appearance.Accessibility.*`, `Support.Theme.*`, `Support.Themes.*`, `Support.Bundle.*`, `Support.Error.ThemeNotOwned`, `Support.Accessibility.ThemeCard.*` and `BundleCard.*`) in `Settings.strings` and the What's New text `whatsNew.spruce.*` in `WhatsNew.strings` for every locale, with the regenerated `L10n.swift`; the Catppuccin, Nord and Solarized acknowledgement panes (`MC1/Settings.bundle/Packages/*.plist` and their `Acknowledgements.plist` entries); `CategoryAvatarColors` and the `categoryAvatarOverride` pin on `Theme`; and the unreferenced `AppAccentColor` and `HashtagDefault` colorsets (with their rows in `ci/theme-contrast.py`). | Owner decision: one product look. |
| `backend-settings` | `project.yml`: the app depends on the local `MECONReaderAPI` package; Settings gains a MECON Backend page (`SettingsDetail.meconBackend`, `MeconBackendView`, `MeconBackendModel`, `MeconConversationView`, English strings in `Settings.strings`) | The optional Backend sign-in, and read-only Backend conversations. |
| `actions-pinning` | `.github/workflows/*.yml` (app-tests, ci): actions pinned by commit SHA; read-only token permissions | Supply-chain hardening. |
| `test-determinism` | Two app tests made deterministic on the hosted iOS 27 simulator: `RegionalAreasTests` pins its display-name expectations to the `en_US` locale; `PixelPaintPresentationTests` taps the discard action through the `UIAlertController` (its buttons are not in the accessibility tree there), and the flood-fallback test in `NodeAuthenticationViewModelTests` signs in without remembering the password (a Keychain write blocks on the unsigned simulator) and reports the login's error when it fails. Switches (`HostedCI`, listed in `docs/Testing.md`) can skip the Settings navigation tests' search-query checks and the keyboard-transition and animated-inset suites on a shared simulator; CI skips only the animation-frame suites. `SensorSettingsViewModelTests` waits up to 10 s, not 2 s, for its CLI poll to release the session (the condition is unchanged). The MeshCore 350-contact gate scenario sends its contact frames in batches of 50 with a 20 ms pause, so the dispatcher's 100-event buffer cannot overflow on a slow host; both assertions are unchanged. `ChatLinkRouterTests` polls (up to 10 s) for the staged link instead of sleeping a fixed 50 ms. Two BLE state machine suites hold a parked continuation behind a lock (`ParkedContinuation`). | Test-only; all failed on CI. |
| `contact-sync` | MeshCore contact sync keeps every contact frame: `EventDispatcher.subscribeTracked` takes a `bufferingPolicy` (default unchanged, newest 100), and `getContacts`/`getContactsReportingTotal` subscribe with `.unbounded` and a filter for the contact-reply events (start, contact, end, error). The subscription is finished when the reply ends or times out. | A Companion streams its whole list after one command. With the 100-event buffer, a consumer held back while more than 100 frames arrived lost the oldest, and the sync returned a short list with no total. |
| `reset-seam` | Factory reset reboot grace has a test seam: `ConnectionManager.testFactoryResetRebootGrace` (DEBUG only) replaces the one-second sleep after the reset command when set; release builds and tests that leave it unset still sleep one second. `DangerZoneRemovalOverlapTests` holds the reset on it until the overlapping forget is admitted. | The test assumed the reset was still inside its one-second grace when it checked `isResetting`; on a loaded hosted runner that second could pass first, and the test failed. |
| `package-resolved` | `.gitignore` and `MeshCore/.gitignore`: the `Package.resolved` rule removed | Swift package lock files are committed (supply-chain hardening). |
| `backend-chats` | Chats lists the MECON Backend account's conversations: `ChatRoute` gains `.backend` (and `Kind.backend`; `toConversation()` returns nil for it, and `refreshedPayload` keeps it); `NavigationCoordinator.refreshBackendSelection`; `ChatsContentColumn`, `ChatsSplitSidebarContent` and `ConversationListContent` take the Backend conversations as a separate section (the list leaves its loading state when there are any, so they show with no Companion); `ChatsSplitDetailContent` opens `BackendChatView`; new `BackendChat`, `BackendChatRow`, strings `chats.backend.*` in `Chats.strings`; the route-switch helpers in `AdaptiveNavigationTests` and `ChatNativeSplitLayoutTests` cover the new case | Backend conversations in the ordinary Chats navigation, kept apart from radio conversations; radio conversations and standalone operation are unchanged. |
| `feedback-links` | Feedback and privacy links: Settings › Feedback links to this repository's Issues, with no email (the upstream address and its `Feedback.Email.Link` string removed, and `Feedback.Header.Body` reworded in every language); Settings › About › Privacy Policy opens [docs/PRIVACY.md](PRIVACY.md). Upstream's About links and credits are kept. | Feedback and privacy questions go to this project, not upstream. |
| `version-line` | `MARKETING_VERSION` on this project's own 0.1.x line (was upstream's 1.9.0) in every target | This project's own version line. |
| `fastlane` | `fastlane/` removed (`Fastfile`, `Appfile`, `Matchfile`) | It carried upstream's release setup: `match` with a git certificate repository, and its own API-key variable names. Nothing in this project used it, and this project keeps no certificate repository. |
| `testflight-workflow` | `.github/workflows/testflight.yml` (this project's own) runs only on a pushed `vX.Y.Z` tag, in the GitHub environment `testflight`, after `ci/testflight_gate.py` checks that the tagged commit is on `main`, that every `MARKETING_VERSION` in `project.yml` equals the tag, and that the commit has a successful `ci / gate` status. Signing is Xcode's cloud-managed signing with an App Store Connect API key held in that environment. After the upload the job waits for App Store Connect to process the build (`scripts/testflight_status.py`). | Signed builds go to TestFlight for internal testing only, from merged code, with no pull-request or hand-run path to the signing key. |
| `share-menu` | `ChatShareMenu` takes an `actions` set (default: every entry, including quick messages, so native chats are unchanged) and a static `inserting(_:into:)` | The MECON Backend conversation composer reuses the menu for the phone's location only. The connected radio may hold another identity than the conversation, so its own info, contacts, coordinate and pixel painting are not offered there. |
| `coverage` | Coverage page and Passive wiring: `ConnectionManager` takes an optional `receptionSinkWrapper` and delivers captured receptions to what it returns (the store itself when none is given); `LocationService` gains continuous updates (`startContinuousUpdates`, `stopContinuousUpdates`, `onLocationUpdates`, `onAuthorizationChange`) and `LocationManagerControlling` gains `startUpdatingLocation` and `stopUpdatingLocation`; `AppState` owns a `CoverageService`; Settings gains a Coverage page (`SettingsDetail.coverage`, `CoverageView`, English strings in `Settings.strings`, regenerated `L10n.swift`); the mock in `LocationServiceTests` and `SettingsRoot` follow. | Passive coverage: captured receptions are offered to a coverage outbox beside the store, and the phone's position is followed while Passive is on. Without a wrapper and with Passive off, behaviour is unchanged. |
| `active-coverage` | Active coverage test: `NodeDiscoveryViewModel.scanSeconds` is no longer `private`, so the coverage test listens for the same time as the Node Discovery tool. | Active coverage reuses the tool's listening window. Behaviour is unchanged. |
| `offline` | MECON Backend offline mode: `MC1App` asks `MeconBackendModel.shared.reconnectIfOffline()` on return to the foreground (it does nothing unless offline); `ConversationListContent` and `ChatsSplitSidebarContent` take an optional `backendOffline` model, shown in the Backend section as Offline with an unlock shell (the list leaves its loading state for it), passed by `ChatsContentColumn`; strings `chats.backend.offline.*` in `Chats.strings` and `mecon_backend.sync.offline` in `Settings.strings` | Offline mode for Backend conversations. With no MECON account the parameter is nil and the foreground call returns at once, so radio conversations and standalone operation are unchanged. |
| `first-launch` | First launch needs no radio: `WelcomeView` offers "Sign in to a MECON Backend" (`AppState.completeOnboardingToBackendSignIn()` finishes onboarding and opens the Backend page), "Pair a radio" (the unchanged permissions, pair, region and preset steps) and "Continue without" (`AppState.completeOnboardingWithoutRadio()`, lands on Chats); the "Get Started" button is replaced and its string is unused. | The radio is optional; a Backend account alone gives conversations and sending. |
| `brand` | The MeshContinuum brand: the app icon (`AppIcon.icon`) is the Continuum mark, and the one palette (`Theme.meshContinuum`, its colour assets under `Theme/MeshContinuum`) replaces upstream's themes; `project.yml` gains the demo screenshot test target. | The app is a separate product with its own look. |
| `privacy-manifest` | `PrivacyInfo.xcprivacy` declares the data the MECON Backend features send, and the unused Bluetooth peripheral usage key is removed from `project.yml` and the two `Info.plist` files. | The app's privacy declarations describe what this app does, ahead of a public release. |
| `report` | Report on a received message or a contact: a reason sheet that can block the sender (`ReportSheet`), offered in the message actions and in the contact screens; blocked contacts get no Report, and a channel report offers to block same-name contacts. | Users can report and block the sender of objectionable content. |
| `reception-capture` | Reception capture: `ConnectionManager` owns an on-device store of heard packets and `ServiceContainer` a `ReceptionCaptureService`, off unless the user turns it on, with a settings page; the radio test harness can inject the store. | The app can keep and contribute what its radio hears. |
| `packet-hash-join` | Received messages and RX log entries carry the Reader API contract's packet hash (`Message.readerPacketHash`, `RxLogEntry.readerPacketHash`, `RxLogTypes`, the schema and sync handlers). | It joins the radio copy of a message to the Backend copy of the same message. |
| `traffic-log` | `MessageService` and `MessagePollingService` each write a fixed debug-log line when the radio delivers an acknowledgement or an incoming message (no text, key or name). | The debug log recorded neither, so a run against [the fake companion](Testing.md#fake-companion) could not show that they arrived. |
| `meshcore-hardening` | MeshCore input handling: the contact-stream reservation is clamped, the Wi-Fi frame decoder resyncs in one step, the ack is read unaligned and the parser asserts its index, each with tests. | A radio's reply must not be able to crash or over-allocate the app. |
| `chats-loading` | Chats says what is missing instead of showing a spinner when nothing is connected, and a paired radio that is off no longer leaves the list loading. | The list must reach a usable state without a radio. |
| `nodes-all` | Nodes opens on an All segment (with its empty state), not on Favorites. | A repeater that has been heard is listed without changing the segment. |
| `unread-badges` | Unread badges use the theme accent, show 999+ above 999, and show a capped Backend count as "N+". | Badges follow the one palette and do not claim an exact count the source does not give. |
| `join-links` | A MECON Deployment invitation (a `/join` link, QR or paste) opens a join flow: the Associated Domains entitlement, the external URL handling in `PendingExternalURL` and `MC1App`. | Endpoint discovery: a user joins a Deployment from an invitation. |
| `push` | Native push: the app registers its APNs device token (an app delegate adaptor in `MC1App`, with the matching entitlements, `production` for Release and `development` for Debug, and plist entries) and refreshes on a push. | Backend conversations update when a message arrives. |
| `test-timing` | Further test-only fixes for timing and environment: the test clock no longer fires a timeout parked after its observation, the composer is focused through SwiftUI, Settings search is activated after the push settles, and the image redirect test picks a host the filter blocks now. | Test-only; the tests were flaky or wrong on CI. |
| `ci-tooling` | `.swiftformat` and `.swiftlint.yml` (leave out the generated Reader client), `Makefile` (the `check` and script-test targets), `scripts/test-app-ci.py` (simulator and timeout from the environment; runs in the host's simulator slot), `scripts/tests/test_app_ci.py` (keeps its subprocess off that slot) and `.gitignore` (tracked scripts and tests). | This project's own CI and local checks. |
| `project-docs` | `CONTRIBUTING.md`, `TRANSLATIONS.md`, `docs/Development.md`, `docs/Testing.md` and the issue templates rewritten for this project. | Upstream's process and links do not apply here. |
| `build-identity` | The Settings footer adds a build identity line (version, build, commit, Reader API contract, Backend host; `MeconBuildIdentityLine`); the diagnostics export (`LogExportService`) adds a Backend section (`MeconDiagnostics`); `Info.plist` and `Info-Debug.plist` take `MECONCommit` from the `MECON_COMMIT` build setting, which the TestFlight workflow sets to the tagged commit. | Acceptance steps and reports need to state what is being run. |
| `mecon-logging` | MECON log lines are stored whether or not Collect Debug Logs is on: `AppState` gives `MeconLogSink` the store; Settings › Feedback always offers Export Debug Logs and Clear Debug Logs, with the same footer in both states plus a note that MECON lines are always kept; Clear and Disable Collection save pending MECON lines before deleting, and empty the in-memory record of Backend requests (`MeconWorkLog`) that the diagnostics export's Backend section lists; two error sentences and the note are added to `Settings.strings`, and the footer text for the state without collection (`diagnostics.footer.disabled`) is removed from every language | A fault on a phone must be diagnosable without asking the user to switch logging on first. MECON lines hold no content; upstream lines still follow the switch. |
| `header-backend` | The header shows the MECON Backend beside the radio: `bleStatusToolbarItem` adds `meconBackendToolbarItem` (`MeconHeaderStatus`), `SyncingPillView` takes a `source` and names it ("Radio: …", "Backend: …"), and `SyncingPillOverlay` and `BLEStatusIndicatorView` read `headerPillState` and `headerConnectionState` (`BackendHeaderState`), which show a radio being looked for as not connected while a Backend is connected. The demo takes `-screenshotNoRadio` (`MC1App`). | With a Backend and no radio the app looked offline. |
| `accessibility-ids` | Accessibility identifiers for the MECON screens: the Backend section header and its Offline label in `ConversationListContent` carry one, and `project.yml` compiles `MeconIdentifiers.swift` into the screenshot UI test target. | UI tests and acceptance checks find and read the MECON screens. |

Upstream's GPLv3 `LICENSE` is this repository's license.

## License inventory

The application is licensed under the GNU General Public License v3 (`LICENSE`). Components shipped with or linked into the baseline:

| Component | Where | License |
|---|---|---|
| MeshCore One application | repository root | GPL-3.0 |
| MeshCore Swift library | `MeshCore/` | MIT (`MeshCore/LICENSE`) |
| swift-crypto | MeshCore and (Linux only) MECONReaderAPI dependency | Apache-2.0 |
| swift-openapi-runtime, swift-http-types | MECONReaderClient dependency (not in the app yet) | Apache-2.0 |
| swift-openapi-generator and its dependencies (Yams and OpenAPIKit are MIT, the others Apache-2.0) | build tool for MECONReaderClient, not shipped | Apache-2.0 |
| swift-docc-plugin, SymbolKit | MeshCore build-time dependency | Apache-2.0 |
| Emojibase bindings | app dependency | Apache-2.0 |
| MapLibre Native distribution | app dependency | BSD-2-Clause |
| MessagingUI (fork of swiftui-messaging-ui) | app dependency | Apache-2.0 |
| MECP language packs | `MC1Services/…/MECP/` | CC BY 4.0 |
| urlhaus-filter host list | `MC1/Resources/` | CC0 1.0 |
| Continuum mark (app icon, `AppIcon.icon`) and the MeshContinuum palette | [MeshContinuum `brand/`](https://github.com/hoejriis/MeshContinuum/tree/main/brand), [`docs/BRAND.md`](https://github.com/hoejriis/MeshContinuum/blob/main/docs/BRAND.md) | Apache-2.0 (the artwork grants no right to the project's names or marks) |

The app shows these notices in Settings (`MC1/Settings.bundle/Packages`).

**Not yet established:**
- the origin and license of the Live Map sounds (`MC1/Resources/Sounds/LiveMap`);
- the remaining upstream artwork, if any (the app icon is now the Continuum mark above).

These must be reviewed, and replaced or attributed, before any distribution.

## Building

The project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml` and needs Xcode 27 and [SwiftGen](https://github.com/SwiftGen/SwiftGen):

```sh
brew install xcodegen swiftgen make
make generate          # writes MC1.xcodeproj and an empty dev.yml for local signing
make test-packages     # MeshCore and MC1Services package tests on the macOS host
```

CI runs on the forge's `xcode-27` Mac runner and Linux runners with no signing secrets. The single workflow `ci.yml` runs on every pull request to `main` and every push to `main`: lint, format and code-generation checks, the script tests, the MeshCore and MC1Services package tests, the full app test suite (on a pull request, only for an approved head or with the `full-ci` label), the MeshCore Linux build, and the `MECONReaderAPI` package tests and journeys on Linux and macOS, ending in a `gate` job. A separate advisory `App Tests` workflow runs the app suite by hand and weekly on `main`; see [Testing](Testing.md).

The app has its own identity: display name MeshContinuum, bundle prefix `io.github.hoejriis.mecon`, URL scheme `mecon://`, and no in-app purchases (see the local-changes table).
