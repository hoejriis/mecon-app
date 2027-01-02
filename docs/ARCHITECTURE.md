# Application architecture

This document describes what the app does, as shipped. How far each part has been checked, and on what, is in the [README](../README.md#status); planned work is in the [issue tracker](https://git.deimos.dk/hoejriis/mecon-app/issues). The [architecture decision register](https://github.com/hoejriis/mecon-backend/blob/main/docs/ARCHITECTURE_DECISIONS.md) (mirror) and the versioned public contracts govern behaviour shared with the Backend.

## Place in MECON

mecon-backend is made of eight components: core, the reader-backend facade, reader, connector, capture, processing, coverage and deploy. Each public contract lives under `contracts/<name>/v1` in the [mecon-backend repository](https://github.com/hoejriis/mecon-backend/tree/main/contracts) (mirror). This app is an external component: it is not part of the Backend, and it talks to it only through those contracts and to a Companion through the firmware's device interface ([firmware contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract) (mirror)).

The app consumes:

- **reader-api**, served by the facade in production: sign-in, conversations, history, the event stream, contact and channel writes, and coverage sources.
- **endpoint-discovery**: the signed catalogue of a Deployment's endpoints, and failover between them.
- **coverage-ingestion**: the native upload route for coverage records.
- **the firmware's device interface**, over Bluetooth to the Companion.

The app pins each contract it consumes; the pin files name the revision and the mecon-backend commit. The Backend's own `main` may be ahead of a pin. The CI journeys (see [Testing](Testing.md#backend-journey)) run the package against a mecon-backend release that CI pins by commit, in [ci.yml](../.github/workflows/ci.yml). That release can serve an older Reader API revision than the one the app pins, so a green journey does not exercise the newest pinned operations. CI pins the commit for the discovery journey separately, also in `ci.yml`.

## Boundaries

| Component | Responsibility |
| --- | --- |
| Native MeshCore client | Existing Companion protocol, local messaging, contacts, channels, maps and device interaction. |
| Backend API client | Authenticated session, authorized identities and history, event reconciliation, online send attempts and coverage upload (package [`MECONReaderAPI`](../MECONReaderAPI/README.md)). |
| Client state | Separate standalone and Deployment/account data; secure credential storage, bounded cache, drafts and attempt reconciliation. |
| Packet observer | Records what the Companion hears, on the device, without transmitting or consuming the native message queue. |
| Coverage collector | Optional observer position and RF measurements, independent consent and durable upload queue. |

The app talks to documented public interfaces. MQTT, internal service ports, database access and gateway selection are Backend responsibilities. Companion identity keys remain under the applicable device/custody rules; the app must not acquire or persist delegated private keys for Backend messaging.

## Interfaces

| Interface | Source |
| --- | --- |
| Reader REST and SSE | [Reader API OpenAPI](https://github.com/hoejriis/mecon-backend/blob/main/contracts/reader-api/v1/openapi.yaml) (mirror) |
| Endpoint trust and failover | [endpoint-discovery/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/endpoint-discovery/v1) (mirror) |
| Device capabilities and operations | [Firmware contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract) (mirror) |
| Packet capture | Local only; the Backend's [raw-capture/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/raw-capture/v1) (mirror) and [observation-subscription/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/observation-subscription/v1) (mirror) are internal ingestion interfaces, not for a mobile client |
| Coverage upload | [coverage-ingestion/v1](https://github.com/hoejriis/mecon-backend/tree/main/contracts/coverage-ingestion/v1) (mirror) |

The Reader API, coverage-ingestion and endpoint-discovery contracts have one pin, a Backend release tag ([PIN.md](../MECONReaderAPI/Contract/PIN.md)). A pin or a synthetic test does not establish that a deployed Backend serves the revision: the app reads the advertised capabilities and shows an operation that is not offered as unavailable.

## Widgets

The `MC1Widgets` extension has two widgets. The Live Activity shows the connected radio on the Lock Screen and in the Dynamic Island: connection state, unread count, packet rate and battery. The radio control, for Control Center or the Action button, only opens the app: a control has no radio access.

## Messaging and trust

Native standalone functionality remains independent of Backend availability. For MECON-mediated activity, use Backend-authorized identities and explicit send paths. Online messaging is a Backend service; a compatible authorized directly connected Companion provides a local radio path. Never silently switch or retry an uncertain send. Distinguish actual RF transmission, native acknowledgement, timeout, failure and unknown; do not infer receipt from submission. Reconcile history without duplicate sends or cross-user disclosure.

**Sign-in.** The app signs in the way the web Reader does, with a browser-model session: an e-mailed link and the confirmation code its page shows. The session cookie is kept in the Keychain, one item per endpoint host.

**Backend address.** Settings → MECON Backend has two modes:

- *Single endpoint (self-hosted)*: an https address the user enters.
- *Join a Deployment*: an invitation, scanned as a QR code or pasted. It is an https link whose fragment holds the Deployment id, the bootstrap origin and an optional invite token (endpoint-discovery v1). The signed catalogue is verified before any of its addresses is used. The app then follows the endpoint the discovery client chooses, in the order local, cloud, proxy, and follows a joined Deployment again at launch. Leaving one signs out of every endpoint that answers; the sign-outs of the others are kept in `LeftRevocationQueue` (one Keychain item, nothing else of the Deployment) and sent again at launch, when the network returns and on the return to the foreground, until the endpoint says the session is gone. The invite token is sent only on the bootstrap catalogue fetch and is not stored or logged.

One command goes to one endpoint. A switch keeps drafts and every attempt id; a send still waiting for its answer becomes "not confirmed", and "Check again" posts it only to an endpoint of the instance it was sent to. Another user's session on the new endpoint starts a new account.

**Conversations.** Chats lists the Backend conversations in a section of their own, beside the radio's and never merged with them. A conversation whose identity may send has a composer that names the identity and the path before Send:

- When the connected Companion holds the identity, it sends, never the Backend. A direct message goes to the one device contact whose key starts with the contact's key prefix (at least three bytes), a channel message to the one slot whose key hash and name match. With no match, or several, the composer refuses and says why.
- Otherwise the Backend sends. With the chat send extensions the composer shows the bytes left and the region scope; a wider scope than the default needs a confirmation, and a scope the Backend does not offer is refused before anything is sent.
- An unconfirmed send is never resent by itself. "Check again" posts the identical request to the Backend; a send through the Companion that got no answer stays "not confirmed".
- A Bluetooth send is reported to the Backend as a record when it serves the send extensions, so its history lists the message once. A Wi-Fi send is not, because the contract names only Bluetooth and USB.

**Share menu.** The composer of a Backend conversation can insert the phone's location into the message. In the radio's chats it also uses the radio's position when the phone has none, and offers a drawing, a contact, the user's own details and quick messages.

**Contacts and channels.** The MECON Backend page lists each identity's contacts and channels, apart from the radio's own, and changes them on the identity's Companion through the Backend when it offers `contact_channel_writes`; otherwise they are read-only. On a first load the page and the event stream wait for the first page of contacts only; the rest is read in the background, one page after another. Until it is complete the contacts page says so, a send through the Companion to a contact not read yet waits, and the offline cache keeps the contacts it had. When the rest cannot be read, the contacts page and that conversation's composer offer Retry. Contacts whose read began before the user changed one are read again, never stored. A write keeps its idempotency key and shows its state. Only an applied write reads as done, and nothing is sent again unless the user asks.

**Devices and offers.** The MECON Backend page lists the account's devices. When the session offers `assignment_offers` it also lists the open offers to assign a device to the account, read each time the page opens, each with Accept and Decline. An accepted offer is followed by a read of the devices, identities and conversations. An answer is posted once and keeps its idempotency key; one that is not confirmed is posted again only when the user asks. When the offerer may no longer assign the device, only Decline stays.

**Push.** When the session offers `push_native`, the app registers its APNs token with the Backend and removes it at sign-out, when the Backend is removed and before switching to another address. A push carries only a conversation reference; the app then reads from the Backend.

**Reports.** A radio sender can be reported from a message or a contact: the sender is blocked on the device and nothing is sent.

**Offline cache and lease.** (The threat model, states, conformance checks and known gaps are in [OfflineAndEndpoints.md](OfflineAndEndpoints.md).) A signed-in account's conversations, messages, lease, lease keys and clock high-water mark are kept in one encrypted store per user and Deployment or host.

- It is sealed with AES-256-GCM under a random key of its own. The key is a Keychain item readable only while this device is unlocked (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), never synchronised. The file is excluded from backups and written with complete file protection.
- History is kept at most 30 days and within 50 MB, oldest out first; drafts and attempts are bounded apart from it.
- The lease is renewed online when it is missing or past half its lifetime. A refusal is recorded and not repeated for 6 hours.
- The store and its key are deleted on sign-out, endpoint removal, leaving the Deployment, an account change on the same Deployment or host, and a confirmed revocation: the `session_revoked` event, a 401 with the code `session_revoked` or `credential_revoked`, or a lease whose key the Backend no longer serves. A 401 found by an endpoint probe counts too. The purge a revocation calls for is marked in the Keychain until it succeeds, so it also runs after a restart. A plain 401 is not a revocation.

**Offline mode** begins when the last session read got no usable answer, the event stream failed to reconnect twice in a row or stopped on a transport, timeout or 5xx error, or a joined Deployment's discovery chooses no endpoint. It ends when an endpoint answers. There is no polling for it, and standalone use is never offline.

- Until Face ID, Touch ID or the device passcode unlocks the store, Chats shows only Offline and an unlock action.
- A send or receive is allowed only when the lease authorizes it now, at trusted time, and the connected Companion's public key starts with the identity's key prefix (at least 6 hex digits). Otherwise the text stays a draft and the reason is shown.
- A message is sent once through that Companion, never through the Backend. An attempt id already recorded is never transmitted again, and a send the app did not live to finish shows as not confirmed. Offline sends are not reported to the Backend afterwards.
- When the lease permits receiving, the conversation also lists what the Companion received in the mapped contact or channel after the newest kept message.
- Drafts come back after a restart and are never sent by themselves.

**Reconciliation.** A Backend conversation shows one timeline: the Backend's history and what the connected Companion received in the contact or channel the conversation maps to (`ConversationReconciler`). A local message is read only when that Companion is assigned to the conversation's identity, the target maps to exactly one of its contacts or channels, and it was received after the account was first signed in on this device. That time is forgotten on sign-out or revocation. The app's own sends keep their send state and the Backend's record of them.

What each path gives a client to recognise the same message:

| | Local Companion (MeshCore frames) | Backend (pinned Reader API) |
| --- | --- | --- |
| Direct message received | Sender key prefix (6 bytes), sender timestamp (the sender's clock, seconds), text type, text, path length, SNR, optional signature. No packet hash and no message id in the frame. | `message_id`, `conversation_id`, `identity_id`, `direction`, `source_path`, `observed_at` (the Backend's clock), text. `packet_hash` (also on inbound messages; absent when the Backend holds no packet). No sender timestamp, no sender key prefix on the message (the contact is the conversation's target). |
| Channel message received | Local slot index, sender timestamp, `"sender: body"` text, path length, SNR. No sender key, no hash. | As above, with `identity_id: null` and `sender_label`; `packet_hash` as above. |
| Own send | `expected_ack` and a timeout from the send response; no packet hash. The app's later echo of a channel send is matched on slot, sender timestamp and text. | A Backend-path send is listed with `attempt_id` (the attempt's id), `packet_hash` and `heard`. A local-send report gets a record whose `message_id` names the one history message, and an unmatched report is listed with `attempt_id` set to the record's id. |
| Raw packet (optional RX log push) | The whole packet, joined to a decoded message by slot, sender timestamp and text, or for a direct message by timestamp and sender prefix byte. | Not exposed. |

**Reliable correlations**, the only ones the core merges on:

1. a local-send record's `message_id` naming a Backend message;
2. a Backend message's `attempt_id` equal to the local-send record's id;
3. the same native packet hash on both copies (16 hex digits; case is normalised).

A key that names more than one candidate proves nothing and joins nothing.

A received message stores the contract's packet hash (`readerPacketHash`), computed from the radio packet it was correlated to: the first 8 bytes of SHA-256 over the payload type byte, then (TRACE only) the path length byte, then the payload, as 16 uppercase hex digits. A direct message keeps the hash only when the packet matched both its sender timestamp and its sender's first key byte. A copy with no hash shows as its own entry with a small antenna mark. The older RX-log hash (`packetHash`, used by the Live Map) covers only the payload and is not used for this.

The core never merges on text, sender or time; distinct messages with identical text stay distinct. It never merges across accounts or identities, never takes a message from an unassigned Companion, and does not import local messages from before the account was linked.

## Mobile observation

Capture records what the Companion hears, on the device, and is independent of chat, location and coverage. Coverage contribution is a separate opt-in that ties a reception to the phone's position.

**Capture.** `ReceptionCaptureService` (MC1Services) records each packet the connected Companion reports hearing, taken from its own event subscription so the chat queue and the existing RX log service are untouched. It keeps the raw bytes unchanged, SNR and RSSI, a reception id, a per-session sequence number and epoch, a UTC receive time and the device public key the Companion reports with whether that key is proven (below), and whether the parser understood the frame. Records go into a bounded in-memory buffer that drops the oldest and counts the drop, and are delivered in batches off the event loop to `FileReceptionStore`.

With capture on, the service also uses the MECON firmware's `observations` stream when the device offers it. It sends one `hello` on the device interface (Companion code `0x7F`, the firmware's DEVICE_INTERFACE section 7) under the session's request serializer, so a stock Companion's error reply to the unknown code is taken as that request's answer and reaches no other command. Only when `hello` lists `stream.observations` does it send `sub.start` for the stream (no period, a 300 s lifetime), renewed every 240 s and stopped with `sub.stop` when capture is turned off. Without the capability, or when the device refuses, capture records the raw-log pushes only, as before. These are frames on the link to the Companion, not radio transmissions. Each observation becomes its own record, beside the raw-log record of the same packet, marked `source` `observations`, with the device's fingerprint, radio settings, handling outcome, path length, epoch, sequence, clock and `dropped` count. The device's own drops and the gaps in its sequence within one epoch are counted apart from the app's. Records stored before this source existed have no `source` and load as raw-log records.

That `hello` also proves the device key (the firmware's AUTHORITY section 3.5). Its first page carries a fresh random nonce, and the device answers with `device_id_sig_nonce`: an Ed25519 signature by its node key over `MECON-DEVID-v1`, a zero byte, the 16-byte device id, the 32-byte node key and the nonce. The node key is the Companion's native public key, so the app checks that it equals the key in the Companion's self-info and that the signature verifies with it. Each record carries `device_key`: `proven` when that check passed for the key the record names, `refused` when what the device offered failed (another key, another nonce, a bad signature, or a bad fixed `device_id_sig`), and `claimed` otherwise: a stock Companion, a build that sends no nonce signature, or a record captured before the answer. When the device signs its events (it does only while enrolled in a Deployment, section 3.4), each observation's `usig` is checked too: Ed25519 over `MECON-UPLINK-v1`, a zero byte, the stream name, a zero byte and the message with its trailing `usig` member removed. A valid signature whose `usig_boot` and `usig_seq` are newer than the last valid one proves that record; a failed, misplaced or replayed one marks it `refused`. A refused hello and each failed event signature are counted. A failed proof never stops capture. The proof shows the key is held by the connected device now; it does not say who owns the device. Records stored before the proof existed have no `device_key` and load as `claimed`; the older `device_key_authenticated` flag is still written, true only for `proven`, and is not read back.

`FileReceptionStore` keeps the records on the device as JSON Lines in `Application Support/ReceptionCapture`, with file protection "complete until first user authentication" and excluded from backup. It is bounded by record count and bytes (by default 20,000 records and 16 MiB). When a bound is exceeded it drops the oldest records, down to 90% of each bound, and counts them. The records and the counts survive a restart. A file that cannot be read (for example before the first unlock) is left alone and delivery is retried. A file that reads but does not decode is discarded, the loss is counted and the store starts empty; a torn last line loses only that line.

A user setting, off by default and kept in the app's defaults, turns capture on and off through `ConnectionManager`. A connection reads the setting when it starts its event monitoring. Turning capture off stops it and keeps the stored records; clearing is a separate action that deletes them. Settings has a Reception Capture page, next to MECON Backend. It has the setting, a one-sentence explanation, the counts (captured on this connection, dropped and stored), the source in use and, while observations run, the count the radio did not send; whether the device key is proven ("Device key not proven" otherwise) and, when any failed, the count of failed signatures; and "Clear captured data" with a confirmation.

Capture is local only: there is no upload, no decryption, no location and no extra radio transmission. Only the coverage records described below are uploaded, never the captured packets.

**Coverage.** The Coverage page has the modes Off (the default), Passive and Active, each with its own consent.

- *Passive* needs location while the app is in use and reception capture on. Each flooded packet heard from a repeater becomes a `coverage-ingestion/v1` `rx` item in a durable, encrypted outbox on the device.
- *Active* is a button. It runs one node discovery request (at most one a minute, never automatic), uses location only during the test, and queues `disc` items. The firmware's airtime controls apply.
- Turning a mode on while signed in to a Backend that offers `coverage_sources` issues a source and its credential, keeps the credential in the Keychain (per account, this device only) before anything else, and then records consent on the Backend. A failure stops turning coverage on, and the page says which step failed.
- Turning coverage off withdraws consent on the Backend, revokes the credential, purges the outbox and deletes its key. Sign-out revokes the credential before the session ends, because the Backend does not. When a revoke cannot be made, the value is deleted on the device and only the ids are kept, to be revoked after the next sign-in of the same account.
- Signed out, or without the capability, there is no credential and nothing is uploaded. An upload carries no message content or raw packet bytes.

## Security and verification

Data is isolated per Deployment and account. TLS is always validated, credentials are scoped and kept in secure platform storage, and consent is explicit. Public tests use only synthetic fixtures. Fleet and Instance Admin workflows are web-only.
