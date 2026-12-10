# MECONReaderAPI

A standalone Swift package: the transport and service boundary for the MECON Reader API v1, independent of any UI and of the native radio stack. It has no third-party dependencies (Foundation only) and builds on iOS 18, macOS 15 and Linux.

Everything here is tested against mock HTTP and server-sent-event transports with synthetic data. One further suite, the Backend journey (below), runs the package against mecon-backend's app test endpoint on its synthetic world, on loopback in CI. No test touches a real Backend, a token or a real account. The package is not used by the app interface yet, and there is no real Backend login, real Bluetooth test or app release. The compatibility findings below are observations about the pinned contract, not contract rules; they never imply spoofing an origin or bypassing authentication.

## Pinned contract

The contract is vendored under `Contract/reader-api-v1/` (the OpenAPI document and its synthetic fixtures) and pinned to a mecon-backend commit in `Contract/PIN.md`, together with sha256 checksums. A test fails when a vendored file no longer matches its checksum, so an accidental edit is caught. To move the pin run `scripts/sync-contract.sh <commit>`. The coverage-ingestion contract has its own pin (`Contract/PIN-coverage-ingestion.md`, `scripts/sync-coverage-ingestion-contract.sh`). The endpoint discovery contract has its own pin file and script (`Contract/PIN-endpoint-discovery.md`, `scripts/sync-endpoint-discovery-contract.sh`).

## What is implemented

| Area | Operations |
| --- | --- |
| Session | `getHealth`, `getSession`, `logout` |
| Sign-in by magic link and typed code | `startLogin` (pre-session `POST /login` with `Origin`, no CSRF token), `pollLogin`, and `waitForLogin`, which polls at the interval the Backend asks (never below 500 ms) and reports `delivered` as a lost approval and `expired` as expired. On `approved` it reads the session: a Backend that signs in on the poll (draft 17) gives `.signedIn`; draft 19 gives none, so the outcome is `.codeRequired`. `confirmLogin(requestID:code:)` then sends the confirmation code the link's page showed (`POST /login/{request_id}/confirm`, pre-session). The code is normalised (whitespace and `-` removed, upper-cased) and must be 8 characters of `23456789ABCDEFGHJKMNPQRSTUVWXYZ`; anything else is refused locally with no request, so it costs no attempt. 204 signs in and the transport stores the cookie from it (no poll sets one); 409 `not_approved` is `.conflict` (no attempt counted); 422 `code_rejected` is `.invalidRequest` with `attemptsLeft` in the error body (the fifth wrong code ends the request); 404 is `.notFound` (unknown, expired, ended, or signed in already); 429 is `.rateLimited` with `Retry-After`. `ReaderAccount` carries this as state `awaitingCode(expiresAt:attemptsLeft:)` after `signIn(email:)`, and `confirm(code:)` signs in, updates the attempts left, or ends the sign-in as `codeAttemptsExhausted` (fifth wrong code) or `linkExpired` (404). Sign-out, removing the endpoint and a new sign-in forget a pending request |
| Account | `ReaderAccount`: the configured endpoint (`https` only) and its session; one cookie store per endpoint host, so switching endpoints never sends one Backend's session to another; restore on launch (a rejected stored session ends as expired and is forgotten; an unreachable Backend keeps it), sign-in by link with the reason when it does not complete, sign-out, and removing the endpoint to return to standalone |
| Read surface | `listDevices`, `listIdentities`, `listConversations`, `getConversation`, `listMessages`, `listContacts`, `listChannels` |
| Read model | `ReadModelLoader` reads one account into a `ReadSnapshot`: devices, identities, conversations, contacts, channels and the newest page of each conversation's history, using GET requests only. It follows cursors (at most 50 pages per list), drops repeated ids, and drops a message filed under another conversation. Contacts or channels answering 404 read as empty and are listed in `unservedLists`. Identities are sorted as primary, alternate, receive-only or device-absent; on a Backend without the `primary` marker, the lowest-id sendable identity is primary. The snapshot is scoped to one user on one host (`AccountScope`). If the session's user changes during the reads, nothing is kept. `ReadModelCache` returns a snapshot only for its own scope and discards one account, or every account on a host |
| Synchronization | `AccountSync` keeps one account's snapshot current from the event stream. Envelopes carry no content, so each event refetches what changed: a conversation and its newest messages, or the device list. A replayed `event_id` is dropped (the last 1,024 are remembered), and events out of order are harmless because every refetch reads the current state. After an event, history is read back until a held message is found, at most 10 pages; a gap that cannot be closed keeps only what was just read, so the history never has a hole. History is capped at 500 messages per conversation. A conversation answering 404 or 403 is dropped with its history. An expired cursor (410), `resync_required` or `authorization_changed` reloads the whole snapshot. `session_revoked`, a 401, or a different user after a reload ends the sync and discards the account. Status (`connecting`, `live`, `reconnecting`, `reloading`, `ended`) and each new snapshot arrive on `updates`. Read-only: nothing is sent, and an observation is never taken as proof of delivery |
| One write (CSRF demonstration) | `markConversationRead`: sends `X-CSRF-Token` and `Origin`; on 403 `csrf_failed` it re-reads the session once and retries, as the contract says |
| Send | `sendOptions` (budget, scopes and paths before a send), `createSendAttempt` (`Idempotency-Key` is the attempt id; nothing is retried automatically), `sendAttempt` (status) and `reportLocalSend` (record of a Bluetooth or USB send). `isDefiniteSendRefusal` separates a definite "not accepted" (a 4xx, or a refusal before sending) from an ambiguous failure (5xx, timeout, lost or unreadable answer), which may only be followed by posting the same `SendRequest` again; bodies are encoded with sorted keys, so a repeat is byte for byte the same. A `scopeID` without `send_extensions` is refused locally, never dropped. `SendStatus.shown(for:)` shows `acked` on a channel as transmitted; a status value this package does not know decodes as `unknown`, which is never shown as failed. `SendBudget` counts UTF-8 bytes. A local-send record that claims a Backend transmission is rejected |
| Contact and channel writes | Served only with the capability `contact_channel_writes`; without it each call throws `.unsupportedOperation` and makes no request. `addContact` (by visible contact, full public key and name, or contact link), `updateContact` (the caller's own label and favourite; `.clear` sends `label: null`; optional `expectedRevision`), `removeContact`, `addChannel` (from the catalogue, by name and key, or by invite), `listChannelCatalogue`, `leaveChannel`, `createChannelInvite` and `getDeviceWrite`. The four device writes need an `Idempotency-Key` chosen by the caller, validated like any opaque id; nothing is retried, and after an ambiguous failure (5xx, timeout, unreadable answer) the only safe follow-up is the same call with the same key. An accepted write is not a done write: `DeviceWrite.status` is `queued`, `applied` or `failed`, only `applied` reads as done, and a status this package does not know decodes as `unknown`, which is neither applied nor failed (read the write again). An answer whose device write is of another kind, identity or target than the request is refused as unreadable. A channel key is write-only: it is validated (32 lowercase hex digits), sent once and never printed or put in an error message. `createChannelInvite` has no idempotency key in the contract, so a repeat mints another invite. Requests use `PATCH` and `DELETE` with `X-CSRF-Token` and `Origin`, and the same single retry on 403 `csrf_failed` |
| Events | `streamEvents`: SSE parser, frame decoding, resume with `Last-Event-ID`, bounded backoff, idle-stream detection (50 s without bytes), stop on 401 / 410 / `session_revoked` |

Also: typed `ReaderAPIError` for every status the contract declares, bounded per-request timeouts, cooperative cancellation, an injectable `Sleeper` for timeouts and backoff, and `ReaderCapabilities` taken from the session. An operation whose capability the Backend reports as `unavailable` or `forbidden` throws `.unsupportedOperation` without a request.

Models decode strictly: a missing required member, a wrong type, a value outside a closed enum or outside a stated pattern or bound fails with `.decoding`. Unknown extra members are ignored, and an unknown event `kind` becomes `.unknown(type:)`.

## Endpoint discovery and failover (simulated)

`Sources/MECONReaderAPI/EndpointDiscovery/` ports the client of mecon-backend's endpoint-discovery v1 contract (draft 1, pinned at commit `22c2c3f3ad17dfe84ed7f6a3004b28ec75e0717f` in `Contract/PIN-endpoint-discovery.md`, vendored under `Contract/endpoint-discovery-v1/`). The contract is a draft and no Backend serves it yet.

Implemented, and checked only against fake endpoints:

- `EndpointDiscoveryClient`, a state machine driven by explicit inputs: `tick(now:)`, `clockJumped(to:)`, `networkChanged()`, `enrol`, `refreshCatalogue`, `recordSession`, `presentGrant`, `signOut`, `saveDraft`, `send`, `recheck`, `newAttempt`. All time is whole seconds supplied by the caller; `snapshot()` reads the state; `store` holds what must survive a restart (`DiscoveryStore` is `Codable`).
- Catalogue checks (`CatalogueChecker`): Deployment id from the genesis key, root chain and rotation, rollback and same-version conflict by digest, limits, public and full forms, stale and dead by expiry.
- Identity proof by challenge with its refusal reasons and pinned keys, per-endpoint sessions and exchange by one-use grants, sign-out with a retry queue.
- Probing (up, down, degraded, refused, unsupported), the order local, cloud, proxy, failover at once and return with hold-down and growth, per-instance event cursors with snapshot and resync.
- Sends bound to one instance (an ambiguous attempt is never posted to another, the user's recheck, a new attempt that names the old), definite refusals, 429 and 401 waits.
- The web client's restrictions (no Local Backend, no pinned key, a handoff between origins) and the route guard (`RouteGuard`) that refuses any path outside the four published prefixes.
- Document types with schema-level validation (`DiscoveryDocumentValidator`) for the catalogue, identity answer, grant and handoff.

The network is behind `EndpointTransport` and the cryptography behind `DiscoveryVerifier` (SHA-256 and signature verification); this package ships neither. The tests replay all 87 conformance cases of the contract against a fake world with the contract's label-based stand-in signatures (`Tests/MECONReaderAPITests/EndpointDiscovery/`), and the contract's golden and refused example documents against the validators.

Not implemented: real Ed25519 and RFC 8785 verification, a URLSession transport (TLS key pinning included), wiring into the app (login flow, persistence of the store, the interface), the handoff between web origins in a browser, and any test on a real device or Backend. Where the contract's README and its reference differ (for instance "only a 4xx ends an attempt as rejected" against the reference's list of five statuses) the client follows the reference and the cases.

## Coverage upload (simulated)

`Sources/MECONReaderAPI/Coverage/` is the native client side of mecon-backend's coverage-ingestion v1 contract (draft 2, pinned at commit `c17227f7a757723b0d42021a2e758f05f8fbb3df`, vendored whole under `Contract/coverage-ingestion-v1/`). Only the native upload route is used; the compatibility route and the federation catch-up are vendored but not implemented. The contract is a draft and no Backend serves it yet.

Implemented, and checked only against the contract's fixtures and scripted fakes:

- `CoverageObservation` and the request and answer types, matching the OpenAPI document. The type has no member for message content, packet bytes, a route or a source, so such a record cannot be built or encoded; `decodeStrict` refuses JSON that names one. `CoverageValidator` applies the contract's native item rules before anything is queued.
- A stable identifier (`CoverageObservationID.make`, 128 random bits from an injectable source), kept with the record through retries, restarts and failover.
- `CoverageUploader`: batches of at most 200 observations and 262144 bytes through an injectable `CoverageTransport`; partial acknowledgement by item index (accepted and duplicate removed, rejected dropped with its reason kept, the rest stay); 429 and 503 with `Retry-After`, 502 and 504 and a lost answer retried with the identical batch, exponential backoff with jitter on an injected clock and random source; 413 splits the batch; a refused credential, a consent refusal and a malformed-request answer stop the upload until something changes; failover to the next endpoint with the same identifiers and that endpoint's own credential, never two at once. No request is made without consent or without a credential; consent withdrawal purges the outbox and drops the answer of a request in flight. The credential comes from an injected `CoverageCredentialProvider`; the contact key is removed unless the source opted in.
- `CoverageOutbox`: bounded by count and bytes (the oldest are dropped and counted), durable through a `CoverageOutboxStorage` (a Foundation file implementation is included), sealed through a `CoverageSealer` (`AESGCMCoverageSealer` where CryptoKit exists; the package still builds on Linux).
- Tests replay the contract's native fixtures and exercise every contract rule that concerns a native client; the rules a Backend alone keeps are listed in `CoverageRuleTests.swift`.

Not implemented: a URLSession transport (and TLS pinning), minting of the scoped credential, Keychain storage of the outbox key and the credential, wiring into the app (consent interface, scheduling of `flush`, background tasks), acceptance by a real Backend, and any test on a device. Nothing here has been run against a Backend.

## Not implemented

Web Push (M6), assignment offers (M8), leases (`createLease`, `listLeaseKeys`) and the write operations other than those above. Their fixtures are listed as not modelled in the tests; a test fails if a new fixture is neither modelled nor listed.

`URLSessionTransport` streams with `URLSession.bytes(for:)`, which Apple platforms provide; on Linux its `openStream` throws a transport error. The stream logic itself is tested through the protocol on every platform.

## Security options

**Base URL.** The client refuses any base URL that is not `https`. Plain `http` is accepted only for `127.0.0.1`, `::1` and `localhost`, and only with `allowInsecureLoopback: true` (default `false`). A refused URL does not throw from `init`: every request and `events()` fails at once with `ReaderAPIError.insecureBaseURL` and the transport is never called. `ReaderAPIClient.validate(baseURL:allowInsecureLoopback:)` checks a URL up front.

**Session cookie.** `URLSessionTransport` uses an ephemeral `URLSessionConfiguration` with its own cookie storage, so the session cookie never enters `HTTPCookieStorage.shared`. To keep the sign-in across launches pass a `SessionCookieStore`:

- `SessionCookieStore` is a three-method protocol (`load`, `save`, `clear`) over a `SessionCookie` (name `__Host-mecon_session`, a value and an optional expiry).
- `KeychainSessionCookieStore(service:account:)` stores a generic password item with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. It exists only where `Security` is available (`#if canImport(Security)`) and has no automated test.
- `InMemorySessionCookieStore` is for tests and Linux.

The transport loads the stored cookie before its first request, saves it when the Backend sets or changes it, and clears the store when the cookie is removed or the Backend answers 401. `clearSession()` signs out on the device. A `SessionCookie` prints as `<redacted>`; the value is never logged or put in an error.

**Redirects.** `URLSessionTransport` refuses every redirect: the 3xx comes back as the response and the client throws `ReaderAPIError.unexpectedStatus`. On Linux this covers only the session the transport builds itself, and it is not tested there (the platform's URLSession cannot report a redirect from a test stub); a session passed in by the caller is not covered there. On Apple platforms a per-task delegate would otherwise hide server-trust challenges from the session's own delegate, so the refusal passes those to it: a caller-supplied session keeps its trust policy.

**Size caps.** `ResponseLimits` (passed as `limits:` to the client, and in `EventStreamConfiguration.limits` for a custom stream configuration) bounds untrusted input:

| Limit | Default | Applies to |
| --- | --- | --- |
| `maxLineBytes` | 64 KiB | one line of an event stream |
| `maxEventDataBytes` | 1 MiB | the `data` of one event (lines joined by newline) |
| `maxBodyBytes` | 8 MiB | a JSON response body, error bodies included |

A value equal to the cap passes; one byte more throws `ReaderAPIError.limitExceeded(.line | .eventData | .body)`. A stream that breaches a cap ends with that error and does not reconnect. `URLSessionTransport` stops reading a body at the cap (`HTTPRequest.maxResponseBytes`) rather than buffering it. `ServerSentEventParser(limits:)` offers `feedChecked(_:)`, which throws; `feed(_:)` stops and reports `limitError`.

## Running the tests

```
swift test --package-path MECONReaderAPI
```

The tests use Swift Testing, shipped with the Swift 6 toolchains. On a machine with only the Command Line Tools (no Xcode) use `scripts/swift-test-local.sh`, which adds the framework search paths. CI runs both on Linux (`swift:6.2-noble`) and macOS: `.github/workflows/reader-api-adapter.yml`.

### Backend journey

`BackendJourneyTests` runs against mecon-backend's app test endpoint (`mecon_reader_backend.app_test`): the public Reader API facade on a synthetic two-fleet world, with sign-ins approved by the endpoint itself. A hosted test endpoint serves the same world. It checks:
- each user reads only their own fleet's devices, identities, conversations and messages;
- a send through the Backend is accepted, a repeat of the same request is the same attempt, and the same attempt key with another body is refused 409;
- the event stream announces a change (a conversation marked read);
- sign-out ends the stream with `session_revoked`;
- the account's cached data is then discarded.

```
ci/backend-journey/run.sh <mecon-backend checkout> [python]
```

Signing in needs the confirmation code, which a user would read from the page of the confirmed link. The endpoint approves the link itself, and the script starts a relay beside it: every 0.3 s it asks the endpoint's control socket (`ctl code <address>`) for the unconfirmed codes of the world's three addresses and writes the newest to `$MECON_READER_JOURNEY_CODES/<address>` (through a temporary file and a rename, removed again when none is left). The journey helper deletes a leftover file, signs in, waits up to 10 s for the file and calls `ReaderAccount.confirm(code:)`. A code is never printed. Without `MECON_READER_JOURNEY_CODES` (a hosted endpoint) a journey that has to sign in is skipped with that reason, unless the Backend still signs in on the poll (draft 17).

The script makes a throwaway certificate for `127.0.0.1` and starts the endpoint with it (`--tls-cert`, `--tls-key`), then runs the suite and deletes the certificate. TLS is needed because the session cookie is `Secure`, and Foundation keeps no `Secure` cookie from plain http, even on loopback. The tests trust only that certificate, passing it in through a caller-supplied `URLSession`. The transport, cookie jar and client are otherwise the package's own.

The Python must have the facade's dependencies (`reader-backend/requirements.lock`). The suite is skipped unless `MECON_READER_JOURNEY_URL` is set; the script fails if it did not run. Each run needs a fresh endpoint, because the journeys change the world (a send, a conversation marked read). Against a hosted endpoint, set `MECON_READER_JOURNEY_URL`, `MECON_READER_JOURNEY_DOMAIN` and `MECON_READER_JOURNEY_ALICE_TEXT` and leave `MECON_READER_JOURNEY_CA` unset, so the system trust store is used.

CI runs it on macOS in the `journey` job, against the mecon-backend commit named there. It is macOS only, because the Linux transport has no streaming.

## Compatibility findings

Places where the contract (pinned version `1.0.0-draft.19`) is awkward or insufficient for a native, non-browser client.

1. **Browser cookie session.** Authentication is the host-only `__Host-mecon_session` cookie (`securitySchemes.sessionCookie`); "no bearer tokens, no CORS". A native client has to keep a cookie jar, so credential storage, background use and app extensions all depend on `HTTPCookieStorage` rather than an explicit token the app could keep in the Keychain and scope. There is no operation to renew or exchange a session: `Session.expires_at` ends it.
2. **CSRF and Origin built for browsers.** Every write needs `X-CSRF-Token` (from `GET /session`) and an `Origin` the Backend allowlists (`parameters.Csrf`; the cases' "same / foreign / absent" origin). A native client sends no `Origin` of its own, so it must claim the web Reader's origin, which makes it indistinguishable from the web Reader and ties it to that deployment's allowlist. This package takes the origin as configuration.
3. **Out-of-band magic-link login.** `POST /login` mails a link; opening and confirming it approves the request, and since draft 19 the page shows a confirmation code that the user types into the app, which sends it to `POST /login/{request_id}/confirm`; only that answer carries the session cookie (`Set-Cookie` on the 204, which the transport must capture). This closes the hole where whichever browser opened the link could be the one signed in, and no longer loses a session when one poll response is lost. What stays awkward for a native app: there is still no deep-link or app-attestation path (the user copies a code between a mail page and the app), the code is limited to five attempts per request, and a `409 not_approved` is answered for a well-formed request id that was never issued, so the app cannot tell a mistyped id from an unconfirmed link. The conformance cases use a "sign-in by the implementation's own means" action, so the real login flow has no replayable case; the Backend journey covers it.
4. **No capability discovery before sign-in.** `GET /health` returns only `status` and `commit`. `contract_version` and the capability states exist only in `GET /session`, which needs a session, so a client cannot check compatibility with a Backend before the user signs in. The document has no operation list, and capabilities are per feature group (`messaging`, `send_extensions`, `contact_channel_writes`, `web_push`, ...), not per operation. An absent member means `unavailable`, and a capability-gated operation on a Backend without it answers 404, which is indistinguishable from a missing resource.
5. **Closed enums versus additive minors.** `contract_version` minors are additive, yet `CapabilityState`, `Device.role`, `Device.reachability`, `Message.source_path`, `Identity.send_authorization` and `Health.status` are closed enums with no stated rule for an unknown value. Only `EventEnvelope.kind` has a stated tolerance (a client "may refetch ... when it meets an unknown id"). This package fails closed on the enums and tolerates unknown event kinds; the contract should say what a client does.
6. **SSE id versus `event_id`.** `GET /events` resumes with `Last-Event-ID`, but the document does not say that a frame's SSE `id:` field equals `EventEnvelope.event_id`, nor what the SSE `event:` field carries. This package resumes from the `id:` value and falls back to `event_id` when a frame has no `id:`.
7. **No way to join a snapshot to the stream.** List responses carry `as_of` and `next_cursor`, but nothing links a snapshot to an events cursor, and `/events` without a cursor says nothing about replay. A client that loads snapshots and then opens the stream can miss changes in between, or receive changes already in the snapshot.
8. **Event retention is unspecified and short-lived connections are the norm.** An expired cursor is 410 `cursor_expired` ("according to server policy"), with no minimum retention stated. An iOS app cannot hold a stream in the background, so it will resume after long gaps and hit 410 often; the contract gives no cheaper catch-up than reloading every snapshot. The 50 s dead-stream rule (`GET /events`) is stated, but mobile networks change under a stream and no `retry:` value is promised.
9. **Events carry no content.** `EventEnvelope` holds only a kind and a `resource_id`, so each event costs a follow-up read. For background delivery the contract offers only Web Push (`PushSubscriptionCreate` takes a browser endpoint and RFC 8291 keys); there is no APNs or device-token registration for a native app.
10. **API root is not discoverable.** `servers` is the relative `/api/reader/v1`, "same origin as the Reader". A native client needs the user to supply an absolute URL, and there is no well-known document to find the API root, the Reader origin or the allowlisted origin from a Backend address.
11. **Open error codes.** `Error.code` is a free string with examples only; behaviour keys on codes (`csrf_failed` retries once, `origin_rejected` does not, `cursor_expired`, `throttled`). A closed, documented list per status would let a client branch safely. `Retry-After` is declared as an integer; the HTTP-date form is not covered, and this package reads only the integer.
12. **Fixture and case gaps.** There is no fixture for `Identity` (the tests build synthetic ones), none for `Session` with the optional capability members, and the only event fixture is a bare envelope, not a wire transcript of an SSE stream with heartbeats, `id:` fields and CRLF. The cases' stream replay "stops once caught up", and "an open stream receiving `session_revoked`" is listed as not covered, so reconnect and revocation on a live stream have no contract-level case.
13. **`session_revoked` reuses an event id.** The facade sends the revocation envelope without an SSE `id:` and with the stream's current cursor as its `event_id`, which is the id of the last event already delivered. A client that drops repeated event ids would therefore drop the revocation. This package handles `session_revoked` before de-duplicating, and the Backend journey covers it.
