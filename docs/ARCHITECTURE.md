# Application architecture

This document describes the target, not shipped functionality. Today the repository holds the imported MeshCore One baseline and a Reader API package (`MECONReaderAPI`), tested against mocks and in CI against the public facade's synthetic world. The app uses it for a settings page (endpoint, sign-in) and lists the synced Backend conversations in Chats, in their own section, with a composer that sends through the Backend as the conversation's own identity; the direct Companion path for Backend conversations, observation and coverage below are planned. The [architecture decision register](https://github.com/hoejriis/mecon-backend/blob/main/docs/ARCHITECTURE_DECISIONS.md) and versioned public contracts govern shared behavior.

## Boundaries

| Component | Responsibility |
| --- | --- |
| Native MeshCore client | Existing Companion protocol, local messaging, contacts, channels, maps and device interaction. |
| Backend API client | (Package `MECONReaderAPI` implements sign-in, the read surface, the event stream and the send operations; the app uses the Backend-path send, not yet the local-send report; see its README.) Authenticated session, authorized identities and history, event reconciliation and online send attempts. |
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

Multi-endpoint operation follows the signed catalogue and preference local trusted endpoint, Cloud peer, then Local via Proxy. Use one endpoint per command, preserve attempt identity and reconcile rather than retransmit. Native credential storage and offline leases require native-specific conformance; do not bypass account revocation or assume browser implementations transfer directly.

## Mobile observation

When connected to a Companion and authorized for observation upload, the application acts as a mobile packet observer. Capture is independent of chat and coverage settings. Preserve original eligible packet/reception evidence, observer/source identity, capture time and RF measurements when reported; distinguish separate receptions from retry duplicates. Buffer within explicit size and age limits, count losses, and handle reconnect and background suspension. Do not expose plaintext, secrets or private positions through public projections. Location association requires explicit authorization. A mobile ingestion route, source authority, acknowledgement and retry semantics must be agreed with the Backend before enabling upload; never expose internal capture ports directly.

Implemented, first slice: `ReceptionCaptureService` (MC1Services) records each packet the connected Companion reports hearing, taken from its own event subscription so the chat queue and the existing RX log service are untouched. It keeps the raw bytes unchanged, SNR and RSSI, a reception id, a per-session sequence number and epoch, a UTC receive time and the device public key as the device claims it (not authenticated), and whether the parser understood the frame. Records go into a bounded in-memory buffer that drops the oldest and counts the drop, and are delivered to a sink in batches off the event loop. Capture is off by default, local only, and has no upload, no decryption, no location, no extra radio transmission and no UI yet. Tested only with synthetic frames through a mock transport; not verified on real hardware, in the full app target, or across reconnect and background suspension. Persistence, upload and the authorization setting are not built.

Coverage is a separate opt-in function: passive location-correlated observations and a simple controlled active test are planned. Use the coverage contract, stable identifiers and durable acknowledgements; no message content or raw packet bytes on that route. Dedicated mapping applications remain complementary and independent. Active tests obey firmware airtime controls.

## Security and verification

Keep per-Deployment/account isolation, TLS validation, scoped credentials, secure storage and explicit consent. Use only synthetic fixtures in public tests. Verify real BLE, lifecycle/background behavior, reconnect, offline lease expiry, revoked sessions, duplicate prevention and privacy before release. Fleet and Instance Admin workflows remain web-only.
