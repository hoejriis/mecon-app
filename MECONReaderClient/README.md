# MECONReaderClient

A Reader API client generated from the vendored reader-api contract ([`MECONReaderAPI/Contract`](../MECONReaderAPI/Contract/PIN.md), the one Backend pin). [`MECONReaderAPI`](../MECONReaderAPI/README.md) uses it for every read and wraps it in the models the app uses.

- `Sources/MECONReaderClient/Generated/`: the generated types and client. Do not edit them.
- `generate.sh`: writes them again, and the contract's [reference](../MECONReaderAPI/REFERENCE.md). Run it after each new pin and commit the result. `generate.sh --check` only compares; CI runs it.
- `Generator/`: the tools, in a package of their own, so a build of the client does not build the generator.

## Choices

- **Generator: Apple's [swift-openapi-generator](https://github.com/apple/swift-openapi-generator).** It reads OpenAPI 3.1, writes Swift 6 code that is `Sendable`, builds on macOS and Linux, and leaves the transport to the app, so the app's own session rules (redirects, cookies, pinning) can stay. OpenAPI Generator's Swift templates need Java and bring their own transport.
- **The generated code is committed.** The app build then needs neither the generator nor a build plugin, a new pin shows its effect on the client in review, and CI fails when the committed code is not what the pin gives. The generator and all it depends on are fixed in `Generator/Package.resolved`.
- **The contract is adapted before generation.** The generator only warns about a schema it cannot express, and then writes a client that refuses valid answers or does not compile. `Generator/Sources/Adaptation` rewrites them, and lets an answer of a newer Backend through (a new member, or a new value of an enum the app reads as unknown); its comments give each rule. `generate.sh` fails on any warning. The generator gives none when it drops the `properties` of an object that also has `oneOf`, `anyOf` or `allOf`, so the adaptation itself fails there unless the branches only limit those members.

## What the generated types do not check

The caller has to know these. `MECONReaderAPI` checks the first and the last of an answer; the second cannot be checked after decoding:

- Patterns, lengths and number bounds.
- That a nullable member is present: null and absent both read as `nil` (`Message.identity_id`, for example). Sent in a request, `nil` leaves the member out and never sends null.
- Conditions between members, such as "a contact update has a label or a favourite" and "a message report has no contact id".

## Tests

`swift test --package-path MECONReaderClient` decodes every example of the contract with its generated type, encodes it again and compares, so a member the types lost is found. A null counts as absent there, so a member that is null in every example is not checked. `swift test --package-path MECONReaderClient/Generator` tests the adaptation rules and the reference.
