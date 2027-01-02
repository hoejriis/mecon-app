# MECONReaderAPI

A Swift package for the MECON Reader API v1, independent of any UI and of the native radio stack. It builds on iOS 18, macOS 15 and Linux, and uses the client generated from the contract ([`MECONReaderClient`](../MECONReaderClient/README.md)) with its runtime, swift-openapi-runtime. On Linux swift-crypto checks the signatures of endpoint discovery, but the parts that need CryptoKit or the Keychain are not there: `OfflineCache.live` and its cipher, the default `LeaseVerifier()`, the sealing of the coverage outbox and pinned endpoints. A Linux caller supplies its own through the same protocols, except for pinned endpoints, which are refused.

## Reference

The Reader API is described by its contract and what is generated from it, not here:

- [REFERENCE.md](REFERENCE.md): every operation and schema of the pinned contract, generated from it.
- [openapi.yaml](Contract/reader-api-v1/openapi.yaml): the contract itself, with the full text of each rule.
- [MECONReaderClient](../MECONReaderClient/README.md): the client and types generated from it.
- [Contract/PIN.md](Contract/PIN.md): the one Backend release all three vendored contracts come from, and how to move it.
- [COMPATIBILITY.md](COMPATIBILITY.md): where the contract is awkward for a native client.
- The comments in the source say how each type behaves.

Unless it is asked to, no test touches a real Backend or a real account: they use synthetic data against mock transports, and in CI mecon-backend's app test endpoint.

## Where things are

| For | Start at |
| --- | --- |
| One request per operation, typed errors, capabilities | `ReaderAPIClient`, `ReaderAPIError`, `ReaderCapabilities` |
| An endpoint and its session: sign in, confirm the code, restore, sign out | `ReaderAccount` |
| A snapshot of the account, kept current from the event stream | `ReadModelLoader`, `AccountSync` |
| Sending, and mapping a conversation to the connected device | `createSendAttempt`, `reportLocalSend`, `LocalMapping` |
| One timeline from the Backend's and the Companion's copies | `ConversationReconciler` |
| Joining a Deployment, endpoint choice and failover | `EndpointDiscoveryRunner`, `InvitationParser` |
| Device assignment offers | `AssignmentOffers.swift` |
| Offline leases, the encrypted store, offline sends | `LeaseVerifier`, `OfflineCache`, `OfflineGate` |
| Coverage: sources and credentials, the outbox and upload | `CoverageSourcesClient.swift`, `CoverageUploadController` |

## Rules a caller must know

- **An operation the Backend does not offer** throws `.unsupportedOperation` and makes no request.
- **No Reader API write is retried by itself**, except once after 403 `csrf_failed`, as the contract says. After a 5xx, a timeout or an unreadable answer the outcome is unknown; the only safe follow-up is the same call with the same idempotency key. `isDefiniteSendRefusal` tells the two apart. Repeat a send with `repeating: true`, which posts it even if sending was switched off since, and read `isDefiniteRepeatRefusal` on its failure.
- **The coverage upload does retry.** `CoverageUploader` keeps the batch and sends the same one again, after a backoff, on 429, any 5xx or a lost answer.
- **An accepted device write is not a done one.** Only `applied` reads as done.
- **Decoding is strict.** A missing member, a wrong type or a value outside a closed enum fails with `.decoding`; an extra member is ignored. That holds for a member that may be null too: null is a value, missing is an error. A send or write status and an event kind this package does not know decode as `unknown`, which is never shown as failed.
- **Every Reader API request is built by the generated client**, over this package's own transports: `ReaderAPIClient`'s (`GeneratedClient.swift`), the event stream's, and endpoint discovery's session check and sign-out. Events and error bodies never pass through its decoding; they are decoded with its types. Idempotency keys, the one CSRF retry, `Origin`, splitting the event stream and the reconnect rules are this package's own. `ci/check_reader_client_generated.py` fails on a Reader API path or decode written by hand.
- **A coverage credential's value is in one answer only.** Store it before anything else; a lost one can only be rotated.

## Security options

**Base URL.** The client refuses any base URL that is not `https`. Plain `http` is accepted only for `127.0.0.1`, `::1` and `localhost`, and only with `allowInsecureLoopback: true`. A refused URL does not throw from `init`: every request fails with `ReaderAPIError.insecureBaseURL` and the transport is never called. `ReaderAPIClient.validate(baseURL:allowInsecureLoopback:)` checks a URL up front.

**Session cookie.** `URLSessionTransport` has its own cookie storage, so the session cookie never enters `HTTPCookieStorage.shared`. Pass a `SessionCookieStore` to keep the sign-in across launches: `KeychainSessionCookieStore` (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`; no automated test) or `InMemorySessionCookieStore` (tests, Linux). A `SessionCookie` prints as `<redacted>`.

**Redirects.** Every redirect is refused: the client throws `ReaderAPIError.unexpectedStatus`. On Linux this holds only for the sessions the transport builds itself, not for one the caller passes in.

**Size caps.** `ResponseLimits` bounds what a Backend can make the client hold. A value equal to the cap passes; one byte more throws `ReaderAPIError.limitExceeded`.

| Limit | Default | Applies to |
| --- | --- | --- |
| `maxLineBytes` | 64 KiB | one line of an event stream |
| `maxEventDataBytes` | 1 MiB | the `data` of one event |
| `maxBodyBytes` | 8 MiB | a JSON response body, error bodies included |

**Opening the event stream.** On Apple platforms the stream opens when the first bytes of the body arrive, not at the response head (`DarwinEventStreamTests`). The connect timeout (30 s) therefore also covers the wait for the first frame or heartbeat, which the contract asks for within 25 s.

**Pinned endpoints.** A `pinned_spki` endpoint is accepted on Apple platforms only when its key matches the catalogue's pin, with no fallback to the system store; on Linux it is refused. The key must be P-256, P-384, RSA 2048 or RSA 4096.

## Running the tests

```
swift test --package-path MECONReaderAPI
```

With only the Command Line Tools (no Xcode) use `scripts/swift-test-local.sh`. CI runs the tests on Linux (`reader-linux`) and macOS (`spm-tests`). The real-Keychain tests run only with `MECON_KEYCHAIN_TESTS=1`. A test fails when the contract gains an example that is neither modelled nor listed as not modelled.

`ReaderSmokeTests` is a read-only pass against a real Backend. It runs only when `MECON_READER_SMOKE_URL` and `MECON_READER_SMOKE_SESSION_FILE` are set, and never in CI.

The journeys against mecon-backend's app test endpoint are described in [Testing](../docs/Testing.md#backend-journey).

## Not implemented

Web Push and Backend reports; the event stream and sends in endpoint discovery's own transport; Reader API traffic to a pinned endpoint; TLS pinning and background tasks for the coverage upload; the coverage contract's compatibility and federation routes.
