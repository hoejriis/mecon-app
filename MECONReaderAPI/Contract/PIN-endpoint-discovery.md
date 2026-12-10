# Pinned endpoint discovery contract

Vendored copy of mecon-backend's endpoint-discovery v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://github.com/hoejriis/mecon-backend
- Source path: `contracts/endpoint-discovery/v1/` (the whole directory: profile, schemas, fixtures and cases)
- Commit: `22c2c3f3ad17dfe84ed7f6a3004b28ec75e0717f`
- Contract version (`profile.json` `version`): `1.0.0-draft.1`

## Updating

Run `MECONReaderAPI/scripts/sync-endpoint-discovery-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/endpoint-discovery-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI` and review the diff.

## Checksums (sha256)

```
575ea33d3234d54d18061a510bd8e8b1de3b549ca119b9442e51a0fb662c3bad  endpoint-discovery-v1/README.md
ca058295f4440e32cc7dcf368f60f1b8ef63b56902ce7ec68c6499c9d8385e10  endpoint-discovery-v1/cases/cases.schema.json
d3e28b8684c064a2113cd5a23691699b5da07860a0636943a203553f08f97214  endpoint-discovery-v1/cases/catalogue.json
69cda0772869d4281aef1f4367a42f3ba3bae707eb3254bec03dbb24fcdd55b7  endpoint-discovery-v1/cases/commands.json
a09c190d5b7bae0fc73db97f3741949b30504b0adbf3cb1f1d8580e47287de41  endpoint-discovery-v1/cases/negative.json
9b16a4b573e56b042a8edd219b90445fae15cf91607920814751d51807631048  endpoint-discovery-v1/cases/reconcile.json
0a8628f5e86a755d559cd8e7842ed3187ad959cb1a0d70443dca168982f28161  endpoint-discovery-v1/cases/selection.json
a76ad78f8624a70802f088a37aa5b3bd6dc28daf58f5a01f6e4cb2e0d845325f  endpoint-discovery-v1/cases/sessions.json
3747fed3f5ef4b772c5496203eb54e0f1f5504ac4a23523c68f1983f41b21902  endpoint-discovery-v1/cases/switching.json
9ab23d0288e31d434165549ef77e8d895212fea4f797655605450f16dfff0e45  endpoint-discovery-v1/cases/trust.json
008f9d2f16d1019a79a8b610d79ae6f16e48c0680481fdc3ee06cb2c3c0c387e  endpoint-discovery-v1/fixtures/examples.json
dc9921a5afa0a30f02368c8051fbe1c0a7b04cbd64f72c2c4539f0f16322166f  endpoint-discovery-v1/fixtures/world.json
98a719bc551d207582398c9791e215ede714802df7290e63feafa31596ff573e  endpoint-discovery-v1/profile.json
995064e310b8119db9c1fd7757633ea5c5087980050c3d5ffd0a97ac78a8e434  endpoint-discovery-v1/profile.schema.json
94db2dbcf26fd64c1e68540c5e6ef46d3f55251a425616d82fdae8849e802302  endpoint-discovery-v1/schemas/catalogue.schema.json
d8eb9a39ef71608cacf83b41145a43e4d22d7e0208457125e5cb7130d70a3f59  endpoint-discovery-v1/schemas/grant.schema.json
f1c383276eec71a46f29b8124f6c0cd4740cfd0511c904cb648504b5eb8ae303  endpoint-discovery-v1/schemas/handoff.schema.json
f2a0b5fa3a16e68f614ee0b94d2849ad3958a35c8b9dd35a6ac3b80af6fd2c91  endpoint-discovery-v1/schemas/identity.schema.json
```
