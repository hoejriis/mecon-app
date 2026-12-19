# Pinned endpoint discovery contract

Vendored copy of mecon-backend's endpoint-discovery v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://git.deimos.dk/hoejriis/mecon-backend
- Source path: `contracts/endpoint-discovery/v1/` (the whole directory: profile, schemas, fixtures and cases)
- Commit: `931f5af8c4af442e32bbe81a222bc109f246c350`
- Contract version (`profile.json` `version`): `1.0.0-draft.3`

## Updating

Run `MECONReaderAPI/scripts/sync-endpoint-discovery-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/endpoint-discovery-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI` and review the diff.

## Checksums (sha256)

```
ba44e65c0c0d00d4958f5d14889ccf84eb8ebefd26ee1bd97e543801de7baea0  endpoint-discovery-v1/README.md
3da4dd35df333fe3eff24d99c16d51569dc0ff7ecc773d7522ab43bc2462ba59  endpoint-discovery-v1/cases/cases.schema.json
3e5215ae1f1e79266c82804008bc81d9e495ab605b6cb55c128a15552c0e65df  endpoint-discovery-v1/cases/catalogue.json
f36768a26f4517f40b1743f41ea1001fc8081244c4f95224965f8ec3ec64756d  endpoint-discovery-v1/cases/commands.json
4a8a341a829a4a2ee453afa2b96b0ba1e306262603c3edb2b52f912d2210f22d  endpoint-discovery-v1/cases/invitation.json
dc64e7a21582f1e092e3e9cdccf5a96b20fc3acbf3c6bb0a97a9ef0a0e154d1d  endpoint-discovery-v1/cases/negative.json
f8b7ebadae1630c7af2ec458663d62fd7b49580984de82017924bb283e88632c  endpoint-discovery-v1/cases/reconcile.json
471660c1e35ffaec65d8a1631b0478c5b6703be31e0e5ae32a6966657691ebc9  endpoint-discovery-v1/cases/selection.json
b9477f4e73f85dd57d87057f8ca782edb38ad42a9b037b2fde75e6db87f2f78b  endpoint-discovery-v1/cases/sessions.json
6e736dd1bf5246c9dd3412563bcb52afbb5ad041e92cbae149affedd01705659  endpoint-discovery-v1/cases/switching.json
c967993deaf41901c8e4491b11587525ada762260dca6468d8170344358b3cfd  endpoint-discovery-v1/cases/trust.json
8bab8c35e6f1e0583341cddc4c3a79afbd693c723a8552a35ad65469ddd4a2bc  endpoint-discovery-v1/fixtures/examples.json
0edba397b0a350889cf712084d6b526915395c9a36ef14c26458fc7bd9b5faba  endpoint-discovery-v1/fixtures/wire.json
35169f0de20b3f3431b08a7f8409e14d72df025872b995eae699b6d76d886df6  endpoint-discovery-v1/fixtures/world.json
e9e90de0b9b311f2aceb1b93d73fe9576e910fc772e5eee9372155c62b466276  endpoint-discovery-v1/profile.json
2095359dc807d5ecf50d8626a7b887c59d17f028a967b7c053dfe4f2604253d7  endpoint-discovery-v1/profile.schema.json
b84d170899882e50262ffcea20433c605698a45637a60af8af4d28f4b8627b66  endpoint-discovery-v1/schemas/catalogue.schema.json
b901dff7f5d67ec81bef94998a450096816b0f10cc95f4ec901e5c5dde831da6  endpoint-discovery-v1/schemas/grant.schema.json
f1c383276eec71a46f29b8124f6c0cd4740cfd0511c904cb648504b5eb8ae303  endpoint-discovery-v1/schemas/handoff.schema.json
8eaf339a6a9448a145d57756ff431ece582c8b2eb75f35da85fe4185fbc89482  endpoint-discovery-v1/schemas/identity.schema.json
f3dc69d13a9ff31c829172244e9ef71938d6005d88cf16269d2acc243874db2e  endpoint-discovery-v1/schemas/invitation.schema.json
659466214557be154a7c94f68319de6e46bdda3f833627a9dc2f16d70d5a6532  endpoint-discovery-v1/schemas/wire.schema.json
```
