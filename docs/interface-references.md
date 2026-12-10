# Interface references (proposed)

**Proposed, not approved or implemented.** These are original, text-only sketches to help website maintainers describe the intended app, in the same words the project uses. They are not designs, not a commitment and not a description of any shipped screen. They contain no real names, keys, locations or messages; every value is invented. They do not use images or third-party branding, and nothing here describes a native Fleet or Instance administration interface, which stays in the web Reader.

## 1. Chat with identity and connection state

**Proposed, not approved or implemented.**

```
+--------------------------------------------+
| < Chats        Example channel             |
| Connection: Companion (Bluetooth)          |
| Sending as: Example identity               |
+--------------------------------------------+
|  Alex Example               10:02          |
|  Anyone hearing this?                      |
|                                            |
|                       10:03   You          |
|             Loud and clear.  [Delivered]   |
+--------------------------------------------+
| [ Message...                      ] [Send] |
| Path: local radio                          |
+--------------------------------------------+
```

Notes:

- The header always states how the app is connected: nearby Companion, Backend online, both, or neither. Standalone use needs no account.
- The sending identity and the send path (local radio or Backend) are shown before sending; the app never switches path silently.
- Outcome labels are truthful: submitted, transmitted, acknowledged, timed out, failed, unknown. Submission is not shown as receipt.

## 2. Observer state

**Proposed, not approved or implemented.** A local-only part is built: the Reception Capture settings page has the on/off setting and the captured, dropped and stored counts, and a clear action. It has no upload and no Backend state. It is simulated only and not verified on hardware; see [ARCHITECTURE.md](ARCHITECTURE.md).

```
+--------------------------------------------+
| Observation                                |
+--------------------------------------------+
| Packet observation      [ Off | On ]       |
| Status: Observing                          |
| Companion: connected                       |
| Backend: reachable                         |
| Waiting to upload: 12 receptions           |
| Dropped (buffer limit): 0                  |
+--------------------------------------------+
| Observation does not use your location.    |
+--------------------------------------------+
```

Notes:

- States to distinguish: off, waiting for a Companion, observing, paused (background or no connection), upload blocked (not authorized or Backend unreachable).
- The buffer is bounded by size and age; losses are counted and shown rather than hidden.

## 3. Coverage contribution (separate opt-in)

**Proposed, not approved or implemented.**

```
+--------------------------------------------+
| Coverage contribution                      |
+--------------------------------------------+
| Share location-correlated measurements     |
|                          [ Off | On ]      |
| Off by default. Separate from observation. |
|                                            |
| When on, receptions are paired with your   |
| position and signal measurements.          |
| No message content is shared.              |
|                                            |
| [ Run a simple coverage test ]             |
+--------------------------------------------+
```

Notes:

- This toggle is independent of packet observation: either can be on without the other, and turning one off does not change the other.
- Enabling it asks for explicit consent and location permission; it can be turned off at any time.
- An active test follows firmware airtime limits.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the boundaries these sketches assume.
