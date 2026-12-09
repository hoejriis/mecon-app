# Development roadmap

This roadmap describes incremental targets, not shipped functionality. An implemented feature is not necessarily hardware-verified or released. There is no published app release.

| Phase | Deliverable | Acceptance boundary | State |
| --- | --- | --- | --- |
| 1 | Pinned MeshCore One baseline, reproducible builds, CI, license inventory and Companion interoperability | Clean build; baseline tests; stock and MECON Companion hardware evidence recorded separately. | Baseline imported and CI running. Own app identity set and in-app purchases removed. Full app test suite not yet green. No Companion hardware evidence recorded here. |
| 2 | Backend API client, login/session, authorized read models and synchronization | Version-pinned fixtures; negative authorization tests; compatible Backend integration with read-only journeys and clear unsupported states. | Partly done. `MECONReaderAPI` implements health, session, sign-in by link, logout, an account per endpoint, read models, mark-read and an event-stream adapter, tested against mocks only. It also builds a read-only snapshot of one account (devices, identities by role, conversations, contacts, channels and recent history), scoped to one user on one host, and keeps it current from the event stream (dedupe, gap reads, reload on an expired cursor, discard on revocation or a change of user). The app has a settings page for the endpoint and sign-in; the snapshot and events are not shown in the app yet. Contact and channel writes, send and leases are not implemented. No real Backend test. |
| 3 | Unified messaging, native offline authorization, endpoint failover | Real local and Backend send, truthful outcomes, no silent duplicate, isolation and revocation tests. | Not started. |
| 4 | MECON device capabilities, packet observation, mobile coverage and map integration | Agreed mobile ingestion interface, consent, bounded durable uploads, real device and background checks. | Not started. |
| 5 | Distribution and end-to-end acceptance | Licensing/dependency review, signing, TestFlight readiness, real-device privacy/security and release approval. | Not started; distribution is gated on the license and asset review in [UPSTREAM.md](UPSTREAM.md). |

## Decided, not built

- **Sign-in.** The native app signs in to the Backend the same way the web Reader does, with a browser-model session: an e-mailed link, login polling, and the session cookie kept in the Keychain per endpoint host. Built and tested against mocks; not yet tried against a real Backend (see the compatibility findings in the [package README](../MECONReaderAPI/README.md)).
- **Push notifications.** Notifications to the app will carry minimal content: a conversation reference and an unread count. The app reads the message from the Backend after the notification arrives. Planned, not built; the pinned contract has no native push registration.

## Principles

- Native standalone communication stays independent of any Backend; Backend online messaging is an additional, authorized path.
- Local sending is scoped to the identities and paths the user is authorized for; an uncertain send is never retried silently.
- Credentials and keys use secure platform storage.
- Mobile packet observation is independent of the opt-in location-correlated coverage contribution. The app has no access to internal raw-capture interfaces.
- Fleet and Instance administration are web-only; the app does not offer them.

Later phases require design and conformance work before implementation; no release is implied. Keep changes modular and preserve upstream compatibility. The deployment target is iOS and iPadOS 18 or later (`project.yml`). The app builds and runs on the iOS Simulator in CI; macOS support of the app itself is not verified (the MeshCore library package declares macOS 15 and its tests run on the macOS host).

See the [issue tracker](https://github.com/hoejriis/mecon-app/issues) for work packages. Public contracts: [Backend](https://github.com/hoejriis/mecon-backend/tree/main/contracts), [firmware](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract).
