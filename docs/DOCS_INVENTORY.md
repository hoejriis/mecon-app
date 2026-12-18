# Documentation inventory

Every Markdown file, DocC article and extension, and issue template in the repository. Workflow files are not listed. Third-party checkouts are excluded. Actions: changed (edited or added by this reconciliation), no change, upstream history kept (upstream-authored content left as written).

| Path | Audience | Action | Reason |
|---|---|---|---|
| `README.md` | users, contributors | changed | Status table (built, simulated, hardware-tested, deployed, released kept apart), coverage modes, contract pins, not-built list, synthetic screenshots, doc links. |
| `CONTRIBUTING.md` | contributors | changed | Project-specific; upstream guidance kept only as labelled reference. |
| `TRANSLATIONS.md` | contributors | changed | Links and target branch point to this repository; upstream-specific support wording removed. |
| `.github/ISSUE_TEMPLATE/bug_report.md` | users, contributors | changed | No-release note, current OS example, no-secrets warning. |
| `.github/ISSUE_TEMPLATE/feature_request.md` | users, contributors | changed | Points to the roadmap; administration stays in the web Reader. |
| `docs/ARCHITECTURE.md` | contributors | changed | Current-state paragraph, contract pins, sign-in built and simulated, push planned, reception capture versus coverage. |
| `docs/ROADMAP.md` | contributors | changed | Status vocabulary, per-phase state, contract pins, decided-but-unbuilt items, principles, verified platform support. |
| `docs/Development.md` | contributors | changed | Xcode 27, iOS 27 simulator, make targets, CI status; upstream names kept in commands. |
| `docs/Testing.md` | contributors | changed | CI matrix and app-suite status, simulator versions, removed missing-file reference. |
| `docs/UPSTREAM.md` | contributors | changed | CI description corrected; added workflows listed; app identity described. |
| `docs/UPSTREAM_README.md` | upstream history | upstream history kept | Original README kept, with a banner stating it is not this project's availability. |
| `docs/interface-references.md` | website maintainers, contributors | changed | New: proposed text-only interface sketches, marked not approved or implemented. |
| `docs/DOCS_INVENTORY.md` | contributors | changed | New: this inventory. |
| `docs/AppReviewNotes.md` | maintainers | changed | New: draft App Review notes (demo mode steps and what the demo provides); not yet submitted. |
| `docs/Reactions.md` | library users, contributors | no change | Describes the emoji reaction wire format; compatible with MeshCore One, still accurate. |
| `MC1Tests/Services/OfflineMapEstimateCalibration.md` | contributors | upstream history kept | Upstream calibration record for offline map estimates; no fork-specific claims. |
| `scripts/mcoimg/README.md` | contributors | upstream history kept | Upstream image-format verification notes; no fork-specific claims. |
| `MECONReaderAPI/README.md` | library users, contributors | changed | The app's Backend screens and Coverage page use the package; Reader API pin (draft.22); coverage credential issuance, storage and revocation built in the package and not wired into the app; findings are observations, no spoofing or bypass. |
| `docs/PRIVACY.md` | users | changed | Adds the Coverage modes, their consent and purge, and that nothing is uploaded. |
| `SECURITY.md` | users, contributors | no change | Reporting policy; states there is no published release. |
| `docs/COMPANION_MATRIX.md` | contributors | no change | Test-evidence matrix for Companion operations; makes no release or hardware claim. |
| `MECONReaderAPI/Contract/PIN-coverage-ingestion.md` | contract | no change | Pin and checksums; vendored, edited only by the sync script. |
| `MECONReaderAPI/Contract/PIN-endpoint-discovery.md` | contract | no change | Pin and checksums; vendored, edited only by the sync script. |
| `MECONReaderAPI/Contract/coverage-ingestion-v1/README.md` | contract | no change | Vendored contract file, byte-identical to the pin. |
| `MECONReaderAPI/Contract/endpoint-discovery-v1/README.md` | contract | no change | Vendored contract file, byte-identical to the pin. |
| `MECONReaderAPI/Contract/PIN.md` | contract | no change | Pin and checksums; vendored, edited only by the sync script. |
| `MECONReaderAPI/Contract/reader-api-v1/fixtures/README.md` | contract | no change | Vendored contract file, byte-identical to the pin. |
| `MeshCore/README.md` | library users | no change | Library README (MIT); requirements are minimums and accurate for the package. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/BinaryProtocol.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/CustomTransports.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/DeviceConfiguration.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/EventHandling.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/GettingStarted.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/ManagingContacts.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/ProtocolInternals.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/ReceivingMessages.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/SendingMessages.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/SessionLifecycle.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Articles/Telemetry.md` | library users | no change | DocC article for the MeshCore library; describes the protocol API, not fork behavior. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Extensions/MeshCoreSession.md` | library users | no change | DocC symbol extension for the MeshCore library. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/Extensions/MeshEvent.md` | library users | no change | DocC symbol extension for the MeshCore library. |
| `MeshCore/Sources/MeshCore/MeshCore.docc/MeshCore.md` | library users | no change | DocC landing page for the MeshCore library. |

Total: 41 files; changed 14, no change 24, upstream history kept 3.
