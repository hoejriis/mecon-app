# MECONReaderClient

Two generated clients, each a module of its own because every generated client has the same type names.

`MECONReaderClient` is a Reader API client generated from the vendored reader-api contract ([`MECONReaderAPI/Contract`](../MECONReaderAPI/Contract/PIN.md), the one Backend pin). [`MECONReaderAPI`](../MECONReaderAPI/README.md) builds every Reader API request with it and wraps its answers in the models the app uses.

`MECONCoverageClient` is generated from the vendored coverage-ingestion contract. It has the one route the app calls, the native upload; `CoverageUploader` sends every batch through it. The credential and consent calls are Reader API routes and belong to the first client.

- `Sources/*/Generated/`: the generated types and clients. Do not edit them.
- `generate.sh`: writes them again, and the contract's [reference](../MECONReaderAPI/REFERENCE.md). Run it after each new pin and commit the result. `generate.sh --check` only compares; CI runs it.
- `Generator/`: the tools and each client's configuration, in a package of their own, so a build of the client does not build the generator.

## Choices

- **Generator: Apple's [swift-openapi-generator](https://github.com/apple/swift-openapi-generator).** It reads OpenAPI 3.1, writes Swift 6 code that is `Sendable`, builds on macOS and Linux, and leaves the transport to the app, so the app's own session rules (redirects, cookies, pinning) can stay. OpenAPI Generator's Swift templates need Java and bring their own transport.
- **The generated code is committed.** The app build then needs neither the generator nor a build plugin, a new pin shows its effect on the client in review, and CI fails when the committed code is not what the pin gives. The generator and all it depends on are fixed in `Generator/Package.resolved`.
- **The contract is adapted before generation.** The generator only warns about a schema it cannot express, and then writes a client that refuses valid answers or does not compile. `Generator/Sources/Adaptation` rewrites them, and lets an answer of a newer Backend through (a new member, or a new value of an enum the app reads as unknown); its comments give each rule. `generate.sh` fails on any warning. The generator gives none when it drops the `properties` of an object that also has `oneOf`, `anyOf` or `allOf`, so the adaptation itself fails there unless the branches only limit those members.

## What the generated types do not check

The caller has to know these. `MECONReaderAPI` checks both of an answer:

- Patterns, lengths and number bounds.
- Conditions between members, such as "a contact update has a label or a favourite" and "a message report has no contact id".

A required member that may be null has the type `ReaderNullable`, and an answer without it does not decode. Generation fails when such a member has a pattern or a bound that is not listed in `handChecked` (`Adaptation.swift`), so a new pin cannot add one unnoticed. An optional member is a Swift optional: null and absent both read as `nil`, and in a request `nil` leaves the member out and never sends null. The optional members in `clearable` are `ReaderNullable` too, so a request can send the null that clears a value.

## Tests

`swift test --package-path MECONReaderClient` decodes every example of the contracts' parts that are generated with its generated type, encodes it again and compares, so a member the types lost is found. It also names each member whose null was read as an absent one; only the optional members may be there. `swift test --package-path MECONReaderClient/Generator` tests the adaptation rules and the reference.
