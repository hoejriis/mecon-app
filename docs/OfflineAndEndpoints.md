# Offline authorisation and multiple endpoints

How the app keeps a MECON account usable when the Backend cannot be reached, and how it picks among a Deployment's endpoints. The document has six parts:
- the threat model it defends against;
- the states and transitions;
- what is built today, with the code that does it;
- the checks that show it conforms;
- the known gaps;
- the open choices.

Standalone radio use (a Companion with no MECON account) is out of scope. It never goes offline in this sense, and nothing here changes it.

Paths below are relative to `MECONReaderAPI/Sources/MECONReaderAPI/` unless they start with `MC1/`. The contracts are the vendored copies under `MECONReaderAPI/Contract/` (Reader API, lease rules, endpoint discovery), pinned as `MECONReaderAPI/Contract/PIN.md` says.

## 1. Threat model

### What is protected

| Asset | Where it lives |
| --- | --- |
| Cached history, contacts, channels, identities, drafts and offline send attempts of one user on one Deployment or host | The sealed offline store (`OfflineCache/`) |
| The offline lease: which identities, devices and channels may send or receive offline, and until when | The sealed store, verified on every use |
| The Backend session | A cookie in the Keychain (`SessionCookieStore.swift`), and per-endpoint sessions of a joined Deployment (`EndpointDiscovery/`) |
| The Deployment's endpoint catalogue and its trust root | The discovery store (`EndpointDiscovery/DiscoveryPersistence.swift`) |
| The guarantee that a command is sent at most once | The send state of each attempt (`Send.swift`, `OfflineCache/OfflineMode.swift`) |

### Who the app defends against

1. **A network attacker** between the app and any endpoint: on hotel Wi-Fi, an LTE middlebox, or a hostile local network. They can read, drop, delay, replay and redirect traffic, and run a server under any name.
2. **A hostile or stale endpoint** inside a Deployment's catalogue: a compromised Local or Proxy instance, or one that was removed from the catalogue.
3. **Someone holding the unlocked phone briefly**, or a locked phone for a long time. A phone that is lost and later found, or that is seized.
4. **A revoked user or device**: a session, credential or lease the Backend has withdrawn while the phone kept a copy.
5. **Clock manipulation on the phone**, to stretch a lease past its end.

Out of scope:
- **A fully compromised phone** (jailbreak, malware with the app's own rights): it can read whatever the app can read while it runs.
- **A compromised Backend signing key:** the lease and catalogue keys are the Backend's to protect.
- **Traffic analysis** of radio or Backend traffic.

### Defences and their limits

| Threat | Defence | Limit |
| --- | --- | --- |
| Network attacker against the Backend | TLS with system trust for a configured host and for a `public_ca` endpoint of a Deployment. On the discovery routes a `pinned_spki` endpoint is judged by the pin in the signed catalogue alone, with no fallback to the system store. Redirects are refused (`EndpointDiscovery/SPKIPin.swift`, `URLSessionEndpointTransport.swift`, `HTTP.swift`) | Pinning covers only the discovery routes. Reader API traffic, the session cookie included, uses an unpinned `URLSessionTransport`, also in a joined Deployment. A configured host and a `public_ca` endpoint rely on the system's certificate authorities. The route allowlist in `RouteGuard.swift` is not enforced (section 5) |
| Forged or old catalogue | Ed25519 over the canonical JSON, a root chain from the invitation's genesis key, no trust on first use, rollback and version conflicts refused, and by default at most 8 endpoints and a validity of at most 30 days (`EndpointDiscovery/CatalogueChecker.swift`) | A stale catalogue stays usable until 90 days (by default) past its expiry, so that a phone kept offline still finds an endpoint |
| Endpoint that is not the one named | A signed identity proof over Deployment, instance, host and a nonce. An endpoint is chosen, and given a session in normal use, only after it | The invite token is sent on the first catalogue fetch, before any proof. Discovery's `signOut()` sends each session to its endpoint, a `refused` one included. The proof does not bind the later Reader API connection. The nonce is derived from the time and the endpoint id, not random |
| Phone read while locked | The store is AES-256-GCM under a random key held in the Keychain as `WhenUnlockedThisDeviceOnly`, never synchronised. The file has complete protection and is excluded from backups (`OfflineCache/OfflineCacheCipher.swift`, `OfflineCacheStorage.swift`) | This covers the offline store. The discovery sessions (Keychain, `AfterFirstUnlockThisDeviceOnly`) and the discovery file (`completeUntilFirstUserAuthentication`) are readable on a locked phone that has been unlocked once since it started (`EndpointDiscovery/DiscoveryPersistence.swift`) |
| Phone held unlocked | Offline reading and sending need Face ID, Touch ID or the device passcode first (`OfflineCache/OfflineCacheUnlocker.swift`); without an unlocker the store stays locked | The unlock is a gate in the app, not a key: the store's key is readable whenever the phone is unlocked. Once unlocked, it stays unlocked until the app is online again or the account closes, including across a move to the background |
| Revoked session or credential | Online, the `session_revoked` event deletes the store, its key and the remembered account. So does a 401 with `session_revoked` or `credential_revoked` from the event stream, the initial load, an event's refetch, a history read, a session read, the lease calls or a discovery probe's session check. So does a lease whose key the Backend no longer serves. A revocation's purge is marked in the Keychain first, so one that is lost with the app or fails runs at the next launch or sign-in | Offline, a revocation cannot be known: the lease's lifetime, at most 7 days, bounds how long a revoked account can still send through its Companion. Cached history has no such bound. A revocation seen by a send, a write or mark-read does not purge today (see section 5) |
| Clock set back to reuse an expired lease | A high-water mark of trusted time that never moves back. A clock below it refuses every lease (`Lease/LeaseVerifier.swift`) | Moving the clock forward is not detected, and does not help an attacker. Time that passed while the app never ran is not seen |
| A command sent twice | An offline attempt id is recorded before transmission and never transmitted again. A Backend send keeps its idempotency key and is checked again only on the same instance, and only when the user asks. An endpoint switch turns a submitting send into not confirmed | Backend-path attempts live in memory only, so a restart loses the not-confirmed record |

## 2. States and transitions

### Account (`ReaderAccount.State`)

```
noEndpoint ──configure──▶ signedOut ──start sign-in──▶ awaitingApproval ──link opened──▶ awaitingCode ──code──▶ signedIn
                                                              │                                                   ▲
                                                              └──────────────── approved, no code ────────────────┘

awaitingApproval ──▶ ended(approvalLost | linkExpired | accessDenied)
awaitingCode     ──▶ ended(linkExpired | codeAttemptsExhausted)
session read     ──▶ ended(sessionExpired) on 401 with a stored session, ended(revoked) on 401 with
                     session_revoked or credential_revoked, ended(accessDenied) on 403
sign out ──▶ signedOut        remove endpoint ──▶ noEndpoint
```

### Sync (`SyncStatus`, `AccountSync.swift`)

A first start goes `connecting → loading → connecting → live`; with a snapshot and a cursor already held it goes `connecting → live`. A dropped stream goes `live → reconnecting → live`. `reloading` happens on a `410` (expired cursor), on `authorization_changed` or `resync_required`, and on a reload the app asks for. The app also shows `reloading` while it switches endpoint with a snapshot on screen. It ends as `ended(signedOut | revoked | accountChanged | failed)`. `ended(revoked)` deletes the offline store.

### Offline mode (`OfflineCache/OfflineMode.swift`, `MC1/Services/MeconBackend/MeconBackendModel.swift`)

- **Enters** when the stream has failed to reconnect twice, or it ended `failed` on a transport, timeout or 5xx error. With no sync status at all, it also enters when the session read got no usable answer, or a joined Deployment's discovery chose no endpoint. A snapshot kept across an endpoint switch counts as `reloading`, so discovery choosing no endpoint then does not enter offline mode (section 5).
- **Leaves** when the event stream reconnects by itself (`live`), when discovery picks an endpoint that answers, or when a session read is answered. The app tries a session read on return to the foreground, when the network path returns to satisfied, and on the user's Try again.

Inside offline mode the store goes through `locked → unlocking → unlocked`, or `refused` when the owner check fails. It locks again when the app is online or the account closes.

### Lease (`OfflineCache/OfflineCache.swift`, `Lease/`)

| Held lease | What it allows |
| --- | --- |
| none | Reading cached history after the unlock. No offline send or receive. |
| valid now, at trusted time | Send and receive through the connected Companion, for each identity, device and channel the lease names, when the Companion's public key starts with the identity's key prefix (at least 6 hex digits) |
| expired, not yet valid, or below the high-water mark | As none. The lease is renewed when online. |

The lease is renewed, when it is missing or past half its lifetime, each time a sync starts (sign-in, launch, an endpoint switch, a restart of a stream that was not live) and on the app's own session refreshes (after a push, for example). An ordinary return to the foreground with a live stream does not renew it. A `404` or `503` defers the next try by 6 hours. A lease whose key is gone from `GET /leases/keys` purges the store.

### Offline send attempt (`OfflineAttemptState`)

`sending → sent | failed | notConfirmed`.
- It is recorded `sending` before it is transmitted.
- An app that did not live to see the result shows it as `notConfirmed`.
- It is never transmitted again, and never reported to the Backend afterwards.

### Endpoint discovery (`EndpointDiscovery/DiscoveryParameters.swift`, `DiscoveryStore.swift`)

- **Client:** `notEnrolled → probing → connected | needsSignin`. It moves `connected → probing` when the endpoint is lost, `→ noEndpoint` when no candidate is left, and `→ catalogueDead` 90 days after the catalogue's expiry. The counts and times here are the defaults of `DiscoveryParameters`.
- **Endpoint:** `unknown`, `up`, `down`, `refused` and `unsupported`. It is `up` on its first good probe. It is `down` after 3 failed probes, at once when the current endpoint refuses or closes the connection, or when an `up` endpoint has answered only `429` for more than 45 s. A failed identity proof or pin makes it `refused`.
- **Preference:** when any `up` endpoint holds a session, only those are considered. A degraded endpoint ranks below every healthy one of any kind. Then trusted Local, then Cloud, then Local via Proxy, then the catalogue's round-trip hint, the current endpoint, and the id.
- **Failback:** a return to a preferred endpoint needs 3 good probes and a hold-down of 60 to 900 s. It also waits while an attempt the discovery client knows of is posting.

## 3. What is built today

- **Offline store:** one sealed file and one key per user and Deployment or host. It holds history (at most 30 days and 50 MB), the lease, lease keys, the high-water mark, drafts (at most 100 of 16 KiB) and attempts (at most 200).
  - It is deleted on sign-out, endpoint removal, leaving the Deployment, another user on the same scope, the stream's revoked end, a session read or discovery probe that answers revoked, and a revoked lease key.
  - A revocation is marked before the session's cookie is forgotten, and the mark goes only once the purge has succeeded. Until then the account is not offered for offline reading.
  - A sign-out keeps the configured endpoint and the discovery enrolment. The manual endpoint is cleared only by removing it, the enrolment by leaving the Deployment. Changing the manual endpoint to another host keeps the old host's store and key.
- **Lease verification:** Ed25519 over `MECON-LEASE-1\0` and the payload, by an active or retired key from `GET /leases/keys`, checked before the payload is parsed. Further checks:
  - `key_id` matches;
  - `issued_at` is inside the key's validity;
  - contract version 1.x;
  - the user matches;
  - the lifetime is at most 7 days;
  - trusted time is not below the high-water mark, and `issued_at - 60 s <= now < expires_at`. The 60 s (`LeaseVerifier.issuedAtSkew`) allows a device clock a little behind the issuing Backend's; `expires_at` has no allowance.
  - a newly issued lease is checked at the time it arrived, not when the request went out.

  `authorize` then checks identity, operation, device and channel.
- **Local unlock:** `LAContext` with `.deviceOwnerAuthentication`. Without it the store stays locked.
- **Drafts:** written to the store after a 1 s pause, restored after sign-in or unlock, never sent by themselves.
- **Discovery:** enrolment from an invitation, the catalogue checks, SPKI pinning on the discovery routes, identity proofs, probing, the preference order, and one session per endpoint, kept by grant or exchange.
  - Leaving the Deployment tries to sign out of every endpoint. One that does not answer is queued, and the queue is then erased with the discovery store (section 5).
  - The app builds a new account per endpoint, with its own cookie.

## 4. Conformance plan

Each line is a check that runs in CI today, or one to add. The test files are under `MECONReaderAPI/Tests/MECONReaderAPITests/` and `MC1Tests/Services/`.

| Property | How it is shown | Today |
| --- | --- | --- |
| Store sealed, key device-only, deleted on each purge trigger | `OfflineCacheTests`, `MeconBackendOfflineCacheTests` | Covered; the Keychain query is checked, not the item on a device |
| Lease signature, key, lifetime, version, user and time rules | `LeaseVerifierTests`, `LeaseEd25519Tests`, and `LeaseCaseReplayTests`, which replays the contract's lease cases | Covered |
| A lease issued while the device clock is slightly behind the Backend's is accepted | `OfflineCacheTests` (a Backend 1 s and 30 s ahead, 61 s ahead refused, a slow request) and `LeaseVerifierTests` (the allowance's bounds) | Covered |
| Offline send only under a valid lease and matching Companion key, at most once | `OfflineModeTests`, `MeconBackendOfflineModeTests` | Covered |
| Revocation seen by any path purges | `AccountSyncTests` shows the read model discarded; `OfflineCacheTests` and `MeconBackendOfflineCacheTests` show the store purged | Stream, lease calls, session read and discovery probe covered (`ReaderAccountTests`, `MeconBackendOfflineModeTests`, `EndpointDiscoveryClientTests`, `DeploymentJoinTests`), and a purge that was lost or failed (`PendingPurgeTests`); send, write and mark-read do not purge yet |
| Unlock gates offline read and send | `MeconBackendOfflineModeTests`, with a fake unlocker | Covered; the real `LAContext` path has no automated test |
| Catalogue checks, pinning, identity proof, preference, failover | `EndpointDiscovery/` tests (Catalogue, Ed25519, JCS, Pin, SPKIPinHandshake, Client, Conformance, WireVector, Journey) and `MeconBackendDiscoveryTests` | Covered for the package; the app wiring is partly covered |
| Never resend an uncertain command across endpoints | `MeconBackendDiscoveryTests` (the endpoint switch and overtaken-send cases) | Covered for the Backend path inside one run of the app |
| The discovery contract's conformance cases | `EndpointDiscoveryConformanceTests`, which replays all 109 cases in the 9 vendored case files | Covered for the package |

## 5. Known gaps

Measured against the vendored contracts at the pin in `MECONReaderAPI/Contract/PIN.md`.

1. **Revocation seen by a send, a write or mark-read.** A `session_revoked` or `credential_revoked` answer to these does not purge the store, the lease or the remembered account. Until something else purges, cached history can still be read after the unlock, with or without a lease, within the 30-day retention. Offline send and receive end with the lease.
2. **Network changes are not passed to discovery.** The discovery client's `networkChanged()` and `clockJumped()` have no caller in the app.
3. **Sign-out ends only the current endpoint's session.** The other sessions stay in the discovery store. From the code (not tested), a later endpoint switch can follow one of them and sign back in.
4. **Reader API traffic is not pinned.** Discovery ranks a trusted Local endpoint first and pins its key, but the app's Reader API client does not take a pin yet. Its traffic, the session cookie included, uses system trust only, and a pinned endpoint whose certificate the system does not trust cannot serve it.
5. **Sends do not go through the discovery client's send states.** The package's posting, waiting, ambiguous and recheck machine is unused by the app. Failback therefore cannot see an app send in progress, and `429` and `401` on a send are treated as final refusals where the contract says to keep the attempt and post it again to the same instance.
6. **Backend send attempts are not persisted**, so a restart loses a not-confirmed send and its idempotency key.
7. **Ordering uses the catalogue's round-trip hint**, not a measured round trip. There is no manual catalogue refresh.
8. **The identity-proof nonce is predictable** (time and endpoint id). The contract asks for a fresh one.
9. **The unlock does not relock on backgrounding.**
10. **The route allowlist is not wired in.** The transports use fixed routes. Only `EndpointDiscoveryClient.checkRequest(path:)` calls `RouteGuard`, and nothing calls that.
11. **Losing every endpoint does not enter offline mode while a snapshot is shown.** When discovery chooses no endpoint while a snapshot is on screen, the sync status stays `reloading`, so offline mode is not entered.
12. **Leaving a Deployment can leave sessions unrevoked.** An endpoint that does not answer the sign-out is queued, but the discovery store is then erased, so it is never retried.

## 6. Open choices

Open; not yet decided. Each changes behaviour users see:

1. **Relock:** whether offline reading relocks when the app goes to the background, and after how long.
2. **Unlock binding:** whether the unlock should be bound to the key (a Keychain access control requiring user presence), at the cost of a prompt on every cold start while online.
3. **Lease key anchor:** whether lease keys need an anchor beyond the authenticated TLS session, for example signed by the discovery root.
4. **Pinned Local endpoint:** when Reader API traffic to a pinned Local endpoint is wanted, which decides whether Local stays first in the order before then.
