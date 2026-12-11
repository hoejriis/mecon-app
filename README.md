# mecon-app

Experimental native Apple client for [MeshContinuum (MECON)](https://github.com/hoejriis/MeshContinuum), based on [MeshCore One](https://github.com/Avi0n/MeshCoreOne).

The target capabilities below are goals, not shipped features; the Status table says which parts are built and how each has been checked. The project aims to retain ordinary MeshCore communication while adding optional online messaging and mobile observation through a compatible MECON Backend.

## Target capabilities

- Native direct and channel messaging through a nearby MeshCore Companion over Bluetooth.
- Authorized online messaging and synchronized history through a configured Backend, even without a carried Companion.
- Mobile packet observation: relay eligible receptions from a connected Companion to the Backend using the phone's Internet connection.
- Optional location-correlated coverage contribution and simple active coverage tests, complementing rather than replacing dedicated mapping applications.
- Capability-aware device settings and clear connectivity, identity and transmission status.

Standalone radio mode (the MeshCore One behaviour: your Companion, contacts and channels) does not require a MECON account or Backend. Account-bound mode applies only after you add a Backend and sign in; its conversations then appear beside, never merged with, the radio's. Fleet and Deployment administration remain in the web Reader.

## Status

Experimental, in initial development. There is no published app release and no supported build; nothing here is distributed.

| Area | State |
| --- | --- |
| MeshCore One baseline (v1.8.0) | Imported with its history. The app has its own identity (display name MeshContinuum, bundle prefix `io.github.hoejriis.mecon`, URL scheme `mecon://`); upstream's in-app purchases are removed and every theme is free. |
| CI | On GitHub-hosted `xcode-27` runners (Xcode 27, iOS 27 simulator, iPhone 17e). Every pull request runs lint, format and code-generation checks, the package tests and an unsigned simulator build. The full app test suite also runs on every pull request, about 35 to 50 minutes, with a few simulator-unreliable checks switched off (listed in `docs/Testing.md`). |
| `MECONReaderAPI` | A standalone Swift package for the Backend Reader API. It is tested against mock HTTP and event-stream transports. A Backend journey also runs it against mecon-backend's app test endpoint (the public Reader API facade on a synthetic world), over loopback TLS, in CI, including its contact and channel writes. All data is synthetic. See its [README](MECONReaderAPI/README.md) for what it implements and does not, and [PIN.md](MECONReaderAPI/Contract/PIN.md) for the pinned contract version. |
| App | Settings has a MECON Backend page: an https endpoint, sign-in by e-mailed link and the confirmation code its page shows, sign-out and removing the endpoint. The session is kept in the Keychain, one item per endpoint host. Once signed in, the page shows the account's Backend conversations, read-only and kept current from the event stream, with their history and the account's identities. The Backend data is held in memory only and dropped on sign-out. Chats lists the Backend conversations in their own section. A Backend conversation whose identity may send has a composer. It sends only as that identity, through the Backend, and says so before Send. With the chat send extensions it shows the bytes left of the budget and the region scope; a scope wider than the default needs a confirmation. Each send keeps its attempt id while the user moves around the app and shows its state (sending, queued, waiting for the repeater, sent, delivered, no confirmation, failed, not confirmed). An unconfirmed send is never resent by itself; "Check again" posts the identical request. When the connected Companion holds the identity, it sends instead, never the Backend: a direct message goes to the one device contact whose key starts with the contact's key prefix (at least three bytes), and a channel message to the one channel slot whose key hash equals the channel's hash and whose name matches. With no match, or several, the composer refuses and says why; nothing is guessed and no slot is typed. The send goes once through the app's own send services. A dropped link or a timeout mid-send reads "not confirmed" and is never sent again; a refusal by the Companion reads "failed". Over Bluetooth, and when the Backend serves the chat send extensions, the send is reported to the Backend as a record, so its history lists it once. A scope the Backend does not offer is refused before anything is sent, and no other scope is used. After the identity is revoked the composer sends nothing. Per identity, the MECON Backend page also lists the Backend's contacts and channels, separate from the radio's own, and changes them on the identity's Companion through the Backend when it offers contact and channel writes (read-only otherwise): adding and removing contacts, the user's own label and favourite, joining a channel from the catalogue, by invite or by name and key, leaving it, and creating invites. Each write keeps its key while the user moves around the app and shows its state; only an applied write reads as done, and nothing is sent again unless the user asks. Settings also has a Reception Capture page: an opt-in, local-only capture of the packets the Companion receives and their signal measurements, kept on the device in a bounded store, with its counts and a clear action. On a Companion whose MECON firmware offers the `observations` stream, it also records those observations, marked as such, with the device's fingerprint, radio settings and drop counts. Each record says whether the device proved its key by signing a fresh challenge (and, when it signs them, each observation event); the page shows "Device key not proven" otherwise, and capture continues either way. Nothing is uploaded, and it is not verified on hardware. |
| Coverage | Settings has a Coverage page with the modes Off (the default), Passive and Active, each needing its own consent. Reception capture (above) records what the Companion hears, on the device only; coverage contribution is the separate, opt-in step of tying a reception to the phone's position. Passive, with location while the app is in use and capture on, queues one coverage record per flooded packet heard from a repeater in an encrypted on-device outbox. Active is a button the user taps: one node discovery request (at most one a minute, never automatic), the phone's position used only during that test, and each answering repeater or room (or one record that nothing answered) is queued. Setting Off or withdrawing consent deletes the outbox and its key. Nothing is uploaded: no upload credential can be issued yet, so the queue only fills. Simulated only (tests and CI); not tested on a radio or a real device. There is no coverage map. |
| Not built | Push notifications (the pinned contract has no native push registration), a coverage map, an offline cache (offline leases can be verified in the package but are not yet stored or used), and endpoint trust and failover conformance: the endpoint-discovery client exists and is tested against fake endpoints only. |
| Contract pins | The app pins the Backend's Reader API contract at `1.0.0-draft.19` (vendored copy, [PIN.md](MECONReaderAPI/Contract/PIN.md)). The Backend's own current Reader API draft on its `main` branch is `1.0.0-draft.21`; the app has not been moved to it, so what is built and tested here is against draft.19. The coverage-ingestion and endpoint-discovery contracts are pinned separately, both at `1.0.0-draft.2` ([coverage](MECONReaderAPI/Contract/PIN-coverage-ingestion.md), [discovery](MECONReaderAPI/Contract/PIN-endpoint-discovery.md)). A pin is not evidence that any deployed Backend serves that draft. |
| Verified so far | Simulated only. The package and the app's MECON Backend page are tested against the public facade's synthetic two-fleet world in CI: sign-in, read-only history, the event stream, sign-out, isolation between fleets, and contact and channel writes from their screens (joining and leaving a catalogue channel, setting and clearing a label). Nothing has yet been verified on a real device or against a deployed Backend, and signing in to a real Backend has not been accepted. |
| Distribution | TestFlight, for internal testing only: pushing a release tag `vX.Y.Z` on `main` runs `testflight.yml`, which builds and uploads a signed Release build once it has checked that the tag's commit is on `main` and that the app's version equals the tag. It has not run yet: the developer team, the App Store Connect app record and the upload key are still to be set up. No TestFlight build exists and nothing is released or published; a public App Store release waits for the license review in [docs/UPSTREAM.md](docs/UPSTREAM.md). |
| Not yet done | Sending through the Backend, and through a connected Companion from a Backend conversation, is tested only against mocks and the synthetic world, not on a Companion. A send over Wi-Fi is not reported to the Backend, because the contract names only Bluetooth and USB. The package journeys have run against a deployed test endpoint, but there is no test on a real iPhone, no real Bluetooth interoperability test and no release. |

## Appearance

The app uses the MeshContinuum palette, and the MeshContinuum theme is the default on a fresh install (a stored theme choice is kept, and the inherited themes stay selectable in Settings → Appearance). The app icon is the Continuum mark. The palette and the usage rules come from the MeshContinuum [brand guide](https://github.com/hoejriis/MeshContinuum/blob/main/docs/BRAND.md); the artwork is [Apache-2.0](https://github.com/hoejriis/MeshContinuum/tree/main/brand).

| Colour | Hex | Role |
|---|---|---|
| Navy | `#0D1736` | The icon's tile; outgoing text on the dark accent |
| Violet | `#8B7CFF` | The accent in dark mode; a deeper `#5B4BE0` is the light-mode accent, because violet on white is 3.3:1 |
| Turquoise | `#25D6C9` | Links and hashtags in dark mode only, never text on a light background |
| Light surface | `#F5F7FB` | The light canvas |
| Dark page, dark panel | `#0A1230`, `#131D45` | The dark canvas and cards |

`ci/theme-contrast.py` prints the WCAG ratio of every foreground and background pair the theme draws, in light, dark and increased contrast; each text pair is at least 4.5:1. The screenshots in [`docs/screenshots/`](docs/screenshots/) are synthetic: taken in the iOS simulator on demo data in light and dark appearance (regenerate them with the Screenshots workflow). They show no real device, radio, Backend or user, and are not evidence of hardware or a deployed Backend.

## Documentation

- [Architecture and integration boundaries](docs/ARCHITECTURE.md)
- [Development roadmap and acceptance](docs/ROADMAP.md)
- [Contributing](CONTRIBUTING.md), [development](docs/Development.md) and [testing](docs/Testing.md)
- [Upstream baseline, merge procedure and license inventory](docs/UPSTREAM.md); upstream's original README is kept as [historical reference](docs/UPSTREAM_README.md)
- [Reader API package](MECONReaderAPI/README.md)
- [Proposed interface references](docs/interface-references.md) (not approved or implemented)
- [Documentation inventory](docs/DOCS_INVENTORY.md)
- [Public Backend contracts](https://github.com/hoejriis/mecon-backend/tree/main/contracts)
- [Public firmware and device contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract)

## Licensing

This repository contains MeshCore One v1.8.0, imported with its full history, and is licensed under the GNU General Public License v3 (`LICENSE`). Its Swift MeshCore library is under MIT. [docs/UPSTREAM.md](docs/UPSTREAM.md) records the pinned upstream revision, how upstream releases are merged, local changes, and the license inventory, including the assets still to be reviewed before any distribution. The separate MECON Backend and web Reader retain their own licenses.
