# Development roadmap

This roadmap describes incremental targets. An implemented feature is not necessarily hardware-verified or released.

| Phase | Deliverable | Acceptance boundary |
| --- | --- | --- |
| 1 | Pinned MeshCore One baseline, reproducible builds, CI, license inventory and Companion interoperability | Clean build; baseline tests; stock and MECON Companion hardware evidence recorded separately. |
| 2 | Backend API client, login/session, authorized read models and synchronization | Version-pinned fixtures; negative authorization tests; compatible Backend integration with read-only journeys and clear unsupported states. |
| 3 | Unified messaging, native offline authorization, endpoint failover | Real local and Backend send, truthful outcomes, no silent duplicate, isolation and revocation tests. |
| 4 | MECON device capabilities, packet observation, mobile coverage and map integration | Agreed mobile ingestion interface, consent, bounded durable uploads, real device and background checks. |
| 5 | Distribution and end-to-end acceptance | Licensing/dependency review, signing, TestFlight readiness, real-device privacy/security and release approval. |

Phases 1 and 2 can proceed using reproducible fixtures and compatible test deployments. Later phases require design and conformance work before implementation; no release is implied. Keep changes modular and preserve upstream compatibility. iOS and iPadOS are the initial targets; retain Apple Silicon Mac build compatibility where feasible.

See the [issue tracker](https://github.com/hoejriis/mecon-app/issues) for work packages.
