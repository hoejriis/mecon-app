# Application architecture

This document describes the target, not shipped functionality. Today the repository holds the imported MeshCore One baseline and a Reader API package (`MECONReaderAPI`), tested against mocks and in CI against the public facade's synthetic world. The app uses it for a settings page (endpoint, sign-in) and lists the synced Backend conversations in Chats, in their own section, with a composer that sends as the conversation's own identity, through the connected Companion when it holds that identity and otherwise through the Backend; observation and coverage below are planned. The [architecture decision register](https://github.com/hoejriis/mecon-backend/blob/main/docs/ARCHITECTURE_DECISIONS.md) and versioned public contracts govern shared behavior.

## Boundaries

| Component | Responsibility |
| --- | --- |
| Native MeshCore client | Existing Companion protocol, local messaging, contacts, channels, maps and device interaction. |
| Backend API client | (Package `MECONReaderAPI` implements sign-in, the read surface, the event stream and the send operations; the app uses the Backend-path send, the local-send report and the local destination mapping; see its README.) Authenticated session, authorized identities and history, event reconciliation and online send attempts. |
| Client state | Separate standalone and Deployment/account data; secure credential storage, bounded cache, drafts and attempt reconciliation. |
| Packet observer | Collect eligible Companion reception events without transmitting or consuming the native message queue; deliver through an authorized ingestion interface. |
| Coverage collector | Optional observer position and RF measurements, independent consent and durable upload queue. |

The app talks to documented public interfaces. MQTT, internal service ports, database access and gateway selection are Backend responsibilities. Companion identity keys remain under the applicable device/custody rules; the app must not acquire or persist delegated private keys for Backend messaging.

## Interfaces

| Interface | Source |
| --- | --- |
| Reader REST and SSE | [Reader API OpenAPI](https://github.com/hoejriis/mecon-backend/blob/main/contracts/reader-api/v1/openapi.yaml) |
| Endpoint trust and failover | [endpoint-discovery/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/endpoint-discovery/v1) |
| Device capabilities and operations | [Firmware contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract) |
| Packet capture | [raw-capture/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/raw-capture/v1), [observation-subscription/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/observation-subscription/v1) — internal ingestion references, not an authorized mobile HTTP interface |
| Coverage upload | [coverage-ingestion/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/coverage-ingestion/v1) |

Pin contract revisions in client tests. Draft contracts and synthetic conformance do not establish deployed availability. Discover advertised capabilities and handle unsupported operations explicitly.

## Messaging and trust

Native standalone functionality remains independent of Backend availability. For MECON-mediated activity, use Backend-authorized identities and explicit send paths. Online messaging is a Backend service; a compatible authorized directly connected Companion provides a local radio path. Never silently switch or retry an uncertain send. Distinguish actual RF transmission, native acknowledgement, timeout, failure and unknown; do not infer receipt from submission. Reconcile history without duplicate sends or cross-user disclosure.

Initial integration uses a user-configured trusted HTTPS endpoint and published session flow.

**Planned, not built.** The native app will sign in to the Backend the same way the web Reader does, with a browser-model session. Push notifications to the app will carry minimal content, a conversation reference and an unread count; the app reads the message from the Backend after the notification arrives. Neither is implemented, and the pinned Reader API contract does not yet define native push registration.

Multi-endpoint operation follows the signed catalogue and preference local trusted endpoint, Cloud peer, then Local via Proxy. Use one endpoint per command, preserve attempt identity and reconcile rather than retransmit. Native credential storage and offline leases require native-specific conformance; do not bypass account revocation or assume browser implementations transfer directly. Today the account model has two modes: the manual endpoint above, and a discovery mode that follows the endpoint the discovery client chose for an enrolled Deployment (simulated against fake endpoints only). How a user enrols a Deployment in the app is not decided yet.

## Mobile observation

When connected to a Companion and authorized for observation upload, the application acts as a mobile packet observer. Capture is independent of chat and coverage settings. Preserve original eligible packet/reception evidence, observer/source identity, capture time and RF measurements when reported; distinguish separate receptions from retry duplicates. Buffer within explicit size and age limits, count losses, and handle reconnect and background suspension. Do not expose plaintext, secrets or private positions through public projections. Location association requires explicit authorization. A mobile ingestion route, source authority, acknowledgement and retry semantics must be agreed with the Backend before enabling upload; never expose internal capture ports directly.

Implemented and simulated, local capture: `ReceptionCaptureService` (MC1Services) records each packet the connected Companion reports hearing, taken from its own event subscription so the chat queue and the existing RX log service are untouched. It keeps the raw bytes unchanged, SNR and RSSI, a reception id, a per-session sequence number and epoch, a UTC receive time and the device public key the Companion reports with whether that key is proven (below), and whether the parser understood the frame. Records go into a bounded in-memory buffer that drops the oldest and counts the drop, and are delivered in batches off the event loop to `FileReceptionStore`.

With capture on, the service also uses the MECON firmware's `observations` stream when the device offers it. It sends one `hello` on the device interface (Companion code `0x7F`, the firmware's DEVICE_INTERFACE section 7) under the session's request serializer, so a stock Companion's error reply to the unknown code is taken as that request's answer and reaches no other command. Only when `hello` lists `stream.observations` does it send `sub.start` for the stream (no period, a 300 s lifetime), renewed every 240 s and stopped with `sub.stop` when capture is turned off. Without the capability, or when the device refuses, capture records the raw-log pushes only, as before. These are frames on the link to the Companion, not radio transmissions. Each observation becomes its own record, beside the raw-log record of the same packet, marked `source` `observations`, with the device's fingerprint, radio settings, handling outcome, path length, epoch, sequence, clock and `dropped` count. The device's own drops and the gaps in its sequence within one epoch are counted apart from the app's. Records stored before this source existed have no `source` and load as raw-log records.

That `hello` also proves the device key (the firmware's AUTHORITY section 3.5). Its first page carries a fresh random nonce, and the device answers with `device_id_sig_nonce`: an Ed25519 signature by its node key over `MECON-DEVID-v1`, a zero byte, the 16-byte device id, the 32-byte node key and the nonce. The node key is the Companion's native public key, so the app checks that it equals the key in the Companion's self-info and that the signature verifies with it. Each record carries `device_key`: `proven` when that check passed for the key the record names, `refused` when what the device offered failed (another key, another nonce, a bad signature, or a bad fixed `device_id_sig`), and `claimed` otherwise: a stock Companion, a build that sends no nonce signature, or a record captured before the answer. When the device signs its events (it does only while enrolled in a Deployment, section 3.4), each observation's `usig` is checked too: Ed25519 over `MECON-UPLINK-v1`, a zero byte, the stream name, a zero byte and the message with its trailing `usig` member removed. A valid signature whose `usig_boot` and `usig_seq` are newer than the last valid one proves that record; a failed, misplaced or replayed one marks it `refused`. A refused hello and each failed event signature are counted. A failed proof never stops capture. The proof shows the key is held by the connected device now; it does not say who owns the device. Records stored before the proof existed have no `device_key` and load as `claimed`; the older `device_key_authenticated` flag is still written, true only for `proven`, and is not read back.

`FileReceptionStore` keeps the records on the device as JSON Lines in `Application Support/ReceptionCapture`, with file protection "complete until first user authentication" and excluded from backup. It is bounded by record count and bytes (by default 20,000 records and 16 MiB). When a bound is exceeded it drops the oldest records, down to 90% of each bound, and counts them. The records and the counts survive a restart. A file that cannot be read (for example before the first unlock) is left alone and delivery is retried. A file that reads but does not decode is discarded, the loss is counted and the store starts empty; a torn last line loses only that line.

A user setting, off by default and kept in the app's defaults, turns capture on and off through `ConnectionManager`. A connection reads the setting when it starts its event monitoring. Turning capture off stops it and keeps the stored records; clearing is a separate action that deletes them. Settings has a Reception Capture page, next to MECON Backend. It has the setting, a one-sentence explanation, the counts (captured on this connection, dropped and stored), the source in use and, while observations run, the count the radio did not send; whether the device key is proven ("Device key not proven" otherwise) and, when any failed, the count of failed signatures; and "Clear captured data" with a confirmation.

Capture is local only: there is no upload, no decryption, no location and no extra radio transmission. Upload waits on an agreed mobile ingestion interface. The store and the setting are tested with synthetic records and frames through a mock transport. The settings page is checked only by the app's settings navigation test. Capture is not verified on hardware, nor across reconnect and background suspension.

Coverage is a separate opt-in function: passive location-correlated observations and a simple controlled active test are planned. Use the coverage contract, stable identifiers and durable acknowledgements; no message content or raw packet bytes on that route. Dedicated mapping applications remain complementary and independent. Active tests obey firmware airtime controls.

## Security and verification

Keep per-Deployment/account isolation, TLS validation, scoped credentials, secure storage and explicit consent. Use only synthetic fixtures in public tests. Verify real BLE, lifecycle/background behavior, reconnect, offline lease expiry, revoked sessions, duplicate prevention and privacy before release. Fleet and Instance Admin workflows remain web-only.
