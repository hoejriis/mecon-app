# Pinned endpoint discovery contract

Vendored copy of mecon-backend's endpoint-discovery v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://github.com/hoejriis/mecon-backend
- Source path: `contracts/endpoint-discovery/v1/` (the whole directory: profile, schemas, fixtures and cases)
- Commit: `7534cb7e32785ccdc0c4579ea9a721ccd683e25d`
- Contract version (`profile.json` `version`): `1.0.0-draft.2`

## Updating

Run `MECONReaderAPI/scripts/sync-endpoint-discovery-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/endpoint-discovery-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI` and review the diff.

## Checksums (sha256)

```
807e399b7e44068a8e3a1876f84529a08a9775e80764bedb6e7981de181c6ca5  endpoint-discovery-v1/README.md
3da4dd35df333fe3eff24d99c16d51569dc0ff7ecc773d7522ab43bc2462ba59  endpoint-discovery-v1/cases/cases.schema.json
c5b859e9357460644248ad212d47950a6212e6fd49b2776716283a44479908e7  endpoint-discovery-v1/cases/catalogue.json
f25f649ae1fc23d0b5fe58ab5b831ccd1ff724a23c90aa998e0888148d11824d  endpoint-discovery-v1/cases/commands.json
0a60e8a85d7ebb528fdb0e9d24e7e48286d33b9f83315c588c191f766917bb06  endpoint-discovery-v1/cases/invitation.json
00e2b9b19a3bcc3eda2ef5ac17672f191f88f3fdf7f87e86b6593c2429795022  endpoint-discovery-v1/cases/negative.json
f000e665984d63d064db1be874bf3f555ce5b20a9b2433b819e12d48f5bf8d30  endpoint-discovery-v1/cases/reconcile.json
d92c54c2b71eb53e9f44a6be53207bdf953a79189da71d5bbcd7bdc45b3434ac  endpoint-discovery-v1/cases/selection.json
2b20ec5a5720bd45294d1f582a71b546650e97461c25551c3e9829c372b431d0  endpoint-discovery-v1/cases/sessions.json
ae4478d1854b8714edc2a9984f74903a5f2b05cdea98bd20d5bd90f22b6263f5  endpoint-discovery-v1/cases/switching.json
f17cca718dd2b90a7a72217faab487cfbc5b42ea61d86467d0f9f7e439a19ee6  endpoint-discovery-v1/cases/trust.json
be5bd638dd6581d6af5d9e2e3618530faaa1d71e58207c3dba288a8e34a00e8d  endpoint-discovery-v1/fixtures/examples.json
7d32dd2b734c811f01dd4c53907e7c05809b21eedcc1e4ecc7d8db91e89ce0f6  endpoint-discovery-v1/fixtures/world.json
dea885ff0563d5ea71d1a3062e67f4cffb5104361c4184b2273286108ec1d02b  endpoint-discovery-v1/profile.json
3095e7cc5cc7262e7d22a7644023848c483c66a2139025b0917848019a7c4d3a  endpoint-discovery-v1/profile.schema.json
94db2dbcf26fd64c1e68540c5e6ef46d3f55251a425616d82fdae8849e802302  endpoint-discovery-v1/schemas/catalogue.schema.json
d8eb9a39ef71608cacf83b41145a43e4d22d7e0208457125e5cb7130d70a3f59  endpoint-discovery-v1/schemas/grant.schema.json
f1c383276eec71a46f29b8124f6c0cd4740cfd0511c904cb648504b5eb8ae303  endpoint-discovery-v1/schemas/handoff.schema.json
f2a0b5fa3a16e68f614ee0b94d2849ad3958a35c8b9dd35a6ac3b80af6fd2c91  endpoint-discovery-v1/schemas/identity.schema.json
f3dc69d13a9ff31c829172244e9ef71938d6005d88cf16269d2acc243874db2e  endpoint-discovery-v1/schemas/invitation.schema.json
```
