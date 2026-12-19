# Pinned coverage-ingestion contract

Vendored copy of mecon-backend's coverage-ingestion v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://git.deimos.dk/hoejriis/mecon-backend
- Source path: `contracts/coverage-ingestion/v1/` (the whole directory: README, OpenAPI document, rules, cases and fixtures)
- Commit: `c17227f7a757723b0d42021a2e758f05f8fbb3df`
- Contract version (`info.version`): `1.0.0-draft.2`
- Used by this package: the native upload route only. The compatibility route and the federation catch-up are vendored but not implemented.

## Updating

Run `MECONReaderAPI/scripts/sync-coverage-ingestion-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/coverage-ingestion-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI` and review the diff.

## Checksums (sha256)

```
733e3c36446d1d8e3527809ba1128fee4868f5ae4fd076a91855ccfedf7e81d4  coverage-ingestion-v1/README.md
b83d1ece856ef9a281ae48492ac980cc6bb1d8e54af5b3b66876b386ffb94be5  coverage-ingestion-v1/cases/adapter.json
30cc5fe96488ea36891b335b1723eb578b3fdad924b694a38cf1abfb13e06267  coverage-ingestion-v1/cases/cases.schema.json
3e266aaa3d42f5aaacbeae4a2bed62a12d073afc86937a45c930e1873f6d943d  coverage-ingestion-v1/cases/federation.json
f282bf06b32b97618a930308fbc245131188c18898654b58930a873a1e765f9b  coverage-ingestion-v1/cases/ingestion.json
450e4c2e94bfb14da629f66bd2091c9341c79a116cb48a5c2018341ab273057f  coverage-ingestion-v1/cases/world.json
3fab8dd0a26080515f9aa9bb1212df97ca0ce8b8f22bbb690cbf91ad01e565bc  coverage-ingestion-v1/fixtures/adapter-request-edge.json
7b77b94df1e70032bd9124c2c1762f01217701beebb2d56ff1ccf48d0206cb75  coverage-ingestion-v1/fixtures/adapter-request-mixed.json
f7564aff68fb224af558e429fbd6e7aa1253173d32d9b0f9485b9c18d8e74b9e  coverage-ingestion-v1/fixtures/adapter-response-edge.json
f1ffc718a8f9411031fba81ba291423821edb2b5e7ec7f32b148210a2e87e513  coverage-ingestion-v1/fixtures/adapter-response-mixed.json
fa4a3bebaf4b37215ae2421f9b17427da01f6026fd85ad2e4de2a226bfe047fd  coverage-ingestion-v1/fixtures/error-401.json
54a4f383cacbd9afa1a8bfdb14e21dc8ddff85ec42223408d1be778b5079f387  coverage-ingestion-v1/fixtures/error-403.json
2a2e4cba61f3c07a87239b50aa1a632e7ab9a6bbe690551d332c1048e920bf99  coverage-ingestion-v1/fixtures/error-410-cursor-expired.json
1212b6a12dd61f69772066cbd0edb79aa5a9d0f98e541d9264eceaaf8246f381  coverage-ingestion-v1/fixtures/error-413.json
b28a4b2d37f403538fcec18dbc4e033eed44060e3eb242c8a3b15ef0e28b77e3  coverage-ingestion-v1/fixtures/error-429.json
30dfe1a6a03f46e50229bf5072388b42efb4a6c1b0248973672d1d0b37523369  coverage-ingestion-v1/fixtures/federation-page-last.json
cfa2513767742e1c5bfac722eed78db42d32d52293a0614aebdc7f7229cfaa0a  coverage-ingestion-v1/fixtures/federation-page.json
7359bf7f4c4ded315876b5e666792804e678563f2a420e4faa8add50a31294da  coverage-ingestion-v1/fixtures/native-request.json
7f51f12a2af54b7cee7a573b917144c34fc7fc2ffd77a088cc03f800552e9071  coverage-ingestion-v1/fixtures/native-response-partial.json
485222a77efdc8f434e5c4eeff214990bc0ef2993e77b51839ae67db983cd6c7  coverage-ingestion-v1/fixtures/native-response.json
b3b4806ebdfbdafee4f9d528adb4663178bc910c183a67e6a1e5bc3c110193b4  coverage-ingestion-v1/openapi.yaml
0d7d2cc6e0bcfe536fd7d9e19c09dbe273c45a2a1878946b2b191b7b51ad853c  coverage-ingestion-v1/rules.json
```
