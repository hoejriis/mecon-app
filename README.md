# mecon-app

Experimental native Apple client for [MeshContinuum (MECON)](https://github.com/hoejriis/MeshContinuum) (mirror), based on [MeshCore One](https://github.com/MeshCore-One/MeshCoreOne).

The source, Issues, pull requests, CI and TestFlight builds are on the forge ([git.deimos.dk/hoejriis/mecon-app](https://git.deimos.dk/hoejriis/mecon-app)). GitHub holds a mirror of the source and documentation ([github.com/hoejriis/mecon-app](https://github.com/hoejriis/mecon-app), mirror).

The project aims to retain ordinary MeshCore communication while adding optional online messaging and mobile observation through a compatible MECON Backend.

## Capabilities

- Native direct and channel messaging through a nearby MeshCore Companion over Bluetooth.
- Authorized online messaging and synchronized history through a configured Backend, even without a carried Companion.
- Reception capture: a local record of what the connected Companion hears.
- Optional location-correlated coverage contribution to a Backend and simple active coverage tests, complementing rather than replacing dedicated mapping applications.
- Clear connectivity, identity and transmission status.
- Widgets: a Live Activity with the radio's status, and a Control Center or Action button control that opens the app.

Standalone radio mode (the MeshCore One behaviour: your Companion, contacts and channels) does not require a MECON account or Backend. Account-bound mode applies only after you add a Backend and sign in; its conversations then appear beside, never merged with, the radio's. Fleet and Deployment administration remain in the web Reader.

## Status

Experimental, in initial development. The latest release version is `MARKETING_VERSION` in `project.yml`, and each release is a `vX.Y.Z` tag, listed on the [tags page](https://git.deimos.dk/hoejriis/mecon-app/tags). A release is built and uploaded to TestFlight by the `testflight.yml` workflow, for internal testing only. Owner testing has been recorded on an earlier TestFlight build, on one real Companion (see [docs/COMPANION_MATRIX.md](docs/COMPANION_MATRIX.md)). There is no App Store release and no supported public build.

Implemented against a MECON Backend, and checked so far only in the simulator, in unit and UI tests and in CI against a synthetic Backend:

- Sign-in by e-mailed link, sign-out, and removing the endpoint.
- Conversation synchronisation: the account's Backend conversations and history, kept current from the event stream.
- Sending and receiving messages as a conversation's own identity, through the Backend or through the connected Companion that holds the identity.
- Contact and channel management for each identity.
- Registration for push notifications; no push has been received on a device.
- Reception capture on the device, and coverage contribution with a durable upload outbox, credentials and consent.
- Offline mode: an encrypted cache, trusted unlock, lease enforcement and offline sending through the Companion radio.
- Endpoint discovery and failover for a joined Deployment.
- A Report action for radio senders, which blocks the sender on the device.

Acceptance of each of these against a deployed Backend and on a real device is still outstanding. [Architecture](docs/ARCHITECTURE.md) describes how each one behaves.

| Area | State |
| --- | --- |
| MeshCore One baseline (v1.9.0) | Imported with its history. The app has its own identity (display name MeshContinuum, bundle prefix `io.github.hoejriis.mecon`, URL scheme `mecon://`); upstream's in-app purchases are removed and there is no theme to buy. |
| CI | On the forge's `xcode-27` Mac runner (Xcode 27, iOS 27 simulator, iPhone 17e). Every pull request runs lint, format and code-generation checks, and the package tests. The full app test suite runs on an approved pull request head (or one labelled `full-ci`), about 35 to 50 minutes, with a few simulator-unreliable checks switched off (listed in `docs/Testing.md`). Other workflows: `app-tests.yml` (the full app suite by hand and weekly), `screenshots.yml` (synthetic screenshots), `backend-latest.yml` (nightly, the Backend journey against mecon-backend's newest release), `contract-drift.yml` (nightly, compares the vendored contracts with that release), `release-candidate.yml` (by hand, tags a release from a green `main`), `sitting-sheet.yml` (by hand, rewrites the list of the owner's acceptance steps), `review-demo.yml` (by hand: a UI test that walks the App Review demo path on a fresh simulator with the Release build, attaching a screenshot at each step; see [docs/AppReviewNotes.md](docs/AppReviewNotes.md)) and `testflight.yml`. |
| `MECONReaderAPI` | A standalone Swift package for the Backend Reader API, tested with synthetic data against mock transports and, in CI, against mecon-backend's app test endpoint. See its [README](MECONReaderAPI/README.md). |
| Not built | A coverage map, reporting offline sends to the Backend once it answers again, and Backend abuse reporting. |
| Contract pins | The app pins the Backend's Reader API, coverage-ingestion and endpoint-discovery contracts to one Backend release (vendored copies, [PIN.md](MECONReaderAPI/Contract/PIN.md)). A pin is not evidence that any deployed Backend serves that revision, and the Backend's `main` may be ahead of it. The Backend journey runs against a mecon-backend release that [`ci.yml`](.github/workflows/ci.yml) pins and that can lag the contract pin. |
| Verified so far | Simulated only: in CI the package and the app's Backend screens run against the public facade's synthetic two-fleet world, and endpoint discovery against a synthetic Deployment. The package journeys have also passed against a deployed test endpoint serving that world. The first run on a real Companion (an earlier TestFlight build) covered only pairing, reconnect and channel read. Nothing else has been verified on a real device, with a real Companion or against a deployed Backend. |
| Distribution | TestFlight, for internal testing only: pushing a release tag `vX.Y.Z` on `main` runs `testflight.yml`, which builds and uploads a signed Release build once it has checked that the tag's commit is on `main` and that the app's version equals the tag. A green `main` is tagged automatically (see [CONTRIBUTING.md](CONTRIBUTING.md)). Nothing is on the App Store. |

## Requirements and build

iOS and iPadOS 18.0 or later (`project.yml`). Building needs Xcode 27 and Homebrew:

```bash
git clone https://git.deimos.dk/hoejriis/mecon-app.git
cd mecon-app
brew install make xcodegen swiftgen
gmake generate
gmake test-packages
```

Then open `MC1.xcodeproj`. [CONTRIBUTING.md](CONTRIBUTING.md#getting-started) lists the further tools that linting and the app tests need.

## Place in MECON

The MECON Backend is eight components: core, the reader-backend facade, reader, connector, capture, processing, coverage and deploy. This app is an external component. It consumes the Backend's reader-api, endpoint-discovery and coverage-ingestion contracts, and the firmware's device interface. See [Place in MECON](docs/ARCHITECTURE.md#place-in-mecon) for the detail.

## Appearance

The app always uses the MeshContinuum palette; there is no theme selection (Settings → Appearance only sets light, dark or system, and a theme choice stored by an earlier build is ignored). The app icon is the Continuum mark. The palette and the usage rules come from the MeshContinuum [brand guide](https://github.com/hoejriis/MeshContinuum/blob/main/docs/BRAND.md) (mirror); the artwork is [Apache-2.0](https://github.com/hoejriis/MeshContinuum/tree/main/brand) (mirror).

| Colour | Hex | Role |
|---|---|---|
| Navy | `#0D1736` | The icon's tile; outgoing text on the dark accent |
| Violet | `#8B7CFF` | The accent in dark mode; a deeper `#5B4BE0` is the light-mode accent, because violet on white is 3.3:1 |
| Turquoise | `#25D6C9` | Links and hashtags in dark mode only, never text on a light background |
| Light surface | `#F5F7FB` | The light canvas |
| Dark page, dark panel | `#0A1230`, `#131D45` | The dark canvas and cards |

`ci/theme-contrast.py` prints the WCAG ratio of every foreground and background pair the theme draws, in light, dark and increased contrast; each text pair is at least 4.5:1. The screenshots in [`docs/screenshots/`](docs/screenshots/) are synthetic: taken in the iOS simulator on demo data in light and dark appearance (regenerate them with the Screenshots workflow, which also captures the App Store sizes on an iPhone 17 Pro Max and an iPad Pro 13-inch). The Chats list lists invented MECON Backend conversations beside the simulated radio ones, and the MECON Backend page is signed in as an invented user: both are served in-process by a debug-only stand-in for an `example.org` endpoint, so no network request is made. They show no real device, radio, Backend or user, and are not evidence of hardware or a deployed Backend. Unread badges use the theme accent with the theme's outgoing-text colour; their contrast is one of the pairs `ci/theme-contrast.py` checks.

## Documentation

- [Architecture and integration boundaries](docs/ARCHITECTURE.md)
- [Roadmap: what is shipped, and the principles](docs/ROADMAP.md)
- [Contributing](CONTRIBUTING.md), [development](docs/Development.md) and [testing](docs/Testing.md)
- [Upstream baseline, merge procedure and license inventory](docs/UPSTREAM.md); upstream's original README is kept as [historical reference](docs/UPSTREAM_README.md)
- [Reader API package](MECONReaderAPI/README.md) and the [reference](MECONReaderAPI/REFERENCE.md) of its contract
- [Security policy](SECURITY.md) and [privacy](docs/PRIVACY.md)
- [Translations](TRANSLATIONS.md)
- [Companion test matrix](docs/COMPANION_MATRIX.md)
- [App Review notes](docs/AppReviewNotes.md) (draft)
- [Reactions wire format](docs/Reactions.md)
- [CI scripts, the tag and TestFlight flow](docs/Testing.md#ci-scripts-and-the-release-flow)
- [Documentation index](docs/DOCS_INVENTORY.md)
- [Public Backend contracts](https://github.com/hoejriis/mecon-backend/tree/main/contracts) (mirror)
- [Public firmware and device contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract) (mirror)

## Licensing

This repository contains MeshCore One v1.9.0, imported with its full history, and is licensed under the GNU General Public License v3 (`LICENSE`). Its Swift MeshCore library is under MIT. [docs/UPSTREAM.md](docs/UPSTREAM.md) is the one place that records the pinned upstream revision; it also describes how upstream releases are merged, the local changes, and the license inventory, including the assets still to be reviewed before any distribution. The separate MECON Backend and web Reader retain their own licenses.
