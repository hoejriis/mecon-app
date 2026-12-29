# Pinned endpoint discovery contract

Vendored copy of mecon-backend's endpoint-discovery v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://github.com/hoejriis/mecon-backend
- Source path: `contracts/endpoint-discovery/v1/` (the whole directory: profile, schemas, fixtures and cases)
- Commit: `4a6b67da164cea9eaeb8f806d67d69e44cde8a3e`
- Contract version (`profile.json` `version`): `1.0.0-draft.5`

## Updating

Run `MECONReaderAPI/scripts/sync-endpoint-discovery-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/endpoint-discovery-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI` and review the diff.

## Checksums (sha256)

```
d8949fea2a78e33aa3a63de5697634bdd39595a6fb0bed65fbdf668751020ffa  endpoint-discovery-v1/README.md
3da4dd35df333fe3eff24d99c16d51569dc0ff7ecc773d7522ab43bc2462ba59  endpoint-discovery-v1/cases/cases.schema.json
a235b6c12e5a2700694c163ae6a4806befa658fc3041f01192cd339d57b5cb17  endpoint-discovery-v1/cases/catalogue.json
467cbd34fd0189af5719dd509d138ab00257e89f7c352870976213514de69c13  endpoint-discovery-v1/cases/commands.json
a468997e944339b3d36cf0b4c91af999de6aed22ff0f14d1e9cb0ee8b28cb60d  endpoint-discovery-v1/cases/invitation.json
8c06d4c35b453b538bea9004f51c012c61f7fe40ffc0690e928e222197ae63f5  endpoint-discovery-v1/cases/negative.json
49dfd8cca9e023ea60c6abf550b2c0759a73e49c1222a12bc366f1a8451a37b0  endpoint-discovery-v1/cases/reconcile.json
8e650478f644c32fe5d001630e351d4d9b7f652af09e4e394f409c7bc67c2456  endpoint-discovery-v1/cases/selection.json
bfe92a43b50ea75447e3cc8c8dcbe37f9e7f55027e8677fd2c59fb6a168ba9bc  endpoint-discovery-v1/cases/sessions.json
09ca599cde3a089eb57eeb377a827c8a0c25acc6cfe4b351562af0f977972181  endpoint-discovery-v1/cases/switching.json
7f336663f63534ae8b918bbef1592e75e2c3a06e611417c7cc86e9f15e4b5914  endpoint-discovery-v1/cases/trust.json
7384dc1f63fe5ecf9665d802fadeb8ca01b7059acf1f2d3311e3c2f545be0d04  endpoint-discovery-v1/fixtures/examples.json
4dce4d8211dca449fcbababf47457fef31a500522dfe471082ab2d1e93ddd6c1  endpoint-discovery-v1/fixtures/wire.json
e5c916f14a77a4ac02da0b6f2f564ed904fac48b8ba26ebe1d29fecd86847506  endpoint-discovery-v1/fixtures/world.json
635d25c1e1cb3ac55774a146f927b8aa49b08569b0dcc268fb082c7431d9e1ad  endpoint-discovery-v1/profile.json
2095359dc807d5ecf50d8626a7b887c59d17f028a967b7c053dfe4f2604253d7  endpoint-discovery-v1/profile.schema.json
f1d387ddb061c5a8c98e8ffd97660eaeff5f53af19b72f26f78242fc733f92d2  endpoint-discovery-v1/schemas/catalogue.schema.json
b901dff7f5d67ec81bef94998a450096816b0f10cc95f4ec901e5c5dde831da6  endpoint-discovery-v1/schemas/grant.schema.json
f1c383276eec71a46f29b8124f6c0cd4740cfd0511c904cb648504b5eb8ae303  endpoint-discovery-v1/schemas/handoff.schema.json
8eaf339a6a9448a145d57756ff431ece582c8b2eb75f35da85fe4185fbc89482  endpoint-discovery-v1/schemas/identity.schema.json
3cbc417183d52a8ce552902f1a4058072ae25d6e4fabbc161dde776b7af197ba  endpoint-discovery-v1/schemas/invitation.schema.json
659466214557be154a7c94f68319de6e46bdda3f833627a9dc2f16d70d5a6532  endpoint-discovery-v1/schemas/wire.schema.json
```
