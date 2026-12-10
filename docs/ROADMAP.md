# Development roadmap

This roadmap describes incremental targets, not shipped functionality. An implemented feature is not necessarily hardware-verified or released. There is no published app release.

| Phase | Deliverable | Acceptance boundary | State |
| --- | --- | --- | --- |
| 1 | Pinned MeshCore One baseline, reproducible builds, CI, license inventory and Companion interoperability | Clean build; baseline tests; stock and MECON Companion hardware evidence recorded separately. | Baseline imported and CI running. Own app identity set and in-app purchases removed. Full app test suite not yet green. No Companion hardware evidence recorded here. |
| 2 | Backend API client, login/session, authorized read models and synchronization | Version-pinned fixtures; negative authorization tests; compatible Backend integration with read-only journeys and clear unsupported states. | Partly done. `MECONReaderAPI` implements health, session, sign-in by link, logout, an account per endpoint, read models, mark-read and an event-stream adapter. They are tested against mocks, and in CI against the public Reader API facade's synthetic two-fleet world. It also builds a read-only snapshot of one account (devices, identities by role, conversations, contacts, channels and recent history), scoped to one user on one host, and keeps it current from the event stream (dedupe, gap reads, reload on an expired cursor, discard on revocation or a change of user). The app has a settings page for the endpoint and sign-in. Chats lists the synced conversations read-only in their own "MECON Backend" section, beside the radio's conversations and never merged with them (no canonical id proves two are the same), with the identity each belongs to; opening one shows its history newest last and marks it read on the Backend. This works with no Companion connected and disappears on sign-out or revocation. The package's send operations (options, attempt, status, local-send report) are implemented and tested against mocks; the app does not use them yet. Contact and channel writes and leases are not implemented. The package journeys have passed against a deployed test endpoint serving the same synthetic world; a test on a real device is the remaining acceptance, tracked in its own Issue. |
| 3 | Unified messaging, native offline authorization, endpoint failover | Real local and Backend send, truthful outcomes, no silent duplicate, isolation and revocation tests. | Started. Backend conversations are listed read-only in Chats (simulated in CI against the synthetic world; not verified on a device). The package's send operations exist; the app does not send through the Backend yet. |
| 4 | MECON device capabilities, packet observation, mobile coverage and map integration | Agreed mobile ingestion interface, consent, bounded durable uploads, real device and background checks. | Not started. |
| 5 | Distribution and end-to-end acceptance | Licensing/dependency review, signing, TestFlight readiness, real-device privacy/security and release approval. | Started. A hand-run TestFlight workflow builds and uploads a signed Release build for internal testing on the owner's devices. It has not run yet, because the developer team and upload key are still to be set up. Public distribution remains gated on the license and asset review in [UPSTREAM.md](UPSTREAM.md). |

## Decided, not built

- **Sign-in.** The native app signs in to the Backend the same way the web Reader does, with a browser-model session: an e-mailed link, login polling, and the session cookie kept in the Keychain per endpoint host. Built and tested against mocks and the public facade's synthetic world. It has not yet been tried against a deployed Backend or on a real device (see the compatibility findings in the [package README](../MECONReaderAPI/README.md)).
- **Push notifications.** Notifications to the app will carry minimal content: a conversation reference and an unread count. The app reads the message from the Backend after the notification arrives. Planned, not built; the pinned contract has no native push registration.

## Principles

- Native standalone communication stays independent of any Backend; Backend online messaging is an additional, authorized path.
- Local sending is scoped to the identities and paths the user is authorized for; an uncertain send is never retried silently.
- Credentials and keys use secure platform storage.
- Mobile packet observation is independent of the opt-in location-correlated coverage contribution. The app has no access to internal raw-capture interfaces.
- Fleet and Instance administration are web-only; the app does not offer them.

Later phases require design and conformance work before implementation; no release is implied. Keep changes modular and preserve upstream compatibility. The deployment target is iOS and iPadOS 18 or later (`project.yml`). The app builds and runs on the iOS Simulator in CI; macOS support of the app itself is not verified (the MeshCore library package declares macOS 15 and its tests run on the macOS host).

See the [issue tracker](https://github.com/hoejriis/mecon-app/issues) for work packages. Public contracts: [Backend](https://github.com/hoejriis/mecon-backend/tree/main/contracts), [firmware](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract).
