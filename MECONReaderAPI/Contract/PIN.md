# Pinned Reader API contract

Vendored copy of the public Reader API v1 contract. Do not edit these files by hand;
the test suite fails when a vendored file no longer matches its checksum below.

- Source repository: https://github.com/hoejriis/mecon-backend
- Source path: `contracts/reader-api/v1/` (`openapi.yaml`, `fixtures/`, `cases/leases.json`, `cases/native.json` and `packet-hash-vectors.json`)
- Commit: `dc1ac38df08b00caeee5eec29f47047fd44ea570`
- Contract version (`info.version`): `1.0.0-draft.28`

## Updating

Run `MECONReaderAPI/scripts/sync-contract.sh <new-40-hex-commit>` from a checkout of this
repository. It fetches that commit, replaces `Contract/reader-api-v1/` and rewrites this file.
Then run `swift test --package-path MECONReaderAPI`, review the diff and record any
new compatibility gaps in the README.

## Checksums (sha256)

```
bca9bb761a8d71f90a3d5bd13b077eb0344813d3ee4e11c06b544734602d3393  reader-api-v1/cases/leases.json
95fd44ee419693e85cd70a86e8832ff8c55c87d4670caff9891acc44c7e721c4  reader-api-v1/cases/native.json
045a59591a7bcd4aa1de9369724c88e7f6c60219447fb86be68bebcfaadd1ac6  reader-api-v1/fixtures/README.md
4a103a9d2e28d703a13c7ea027830379a5b567ddcd649beed982e351f861b1ae  reader-api-v1/fixtures/assignment-offers.json
8df76b6ecd76fab33ee0e1fdad5017c0004c69f077db9f94131268602407bcef  reader-api-v1/fixtures/channel-catalogue.json
4d1d2eaed253bb5fab954a8163f155b0170a62a520d5029651f095af693d8e18  reader-api-v1/fixtures/channel-invite.json
a42f754d0d73cff7c2e844f4f5cb96714d0f7e3784aa7691be81859fe34c2d17  reader-api-v1/fixtures/channels-list-no-hash.json
a696a06987de597dd67ab89708d9f7e03c13d6de752242a5a8642b543ec681eb  reader-api-v1/fixtures/channels-list.json
003cfc9072057790b577f8c0e6e02bcf998b038dce748d7dbaf87f9ee143870f  reader-api-v1/fixtures/contact-write-queued.json
ffc32301f7206d40e7140afd046d23c2d6f2c36756549fe152ab819249a40696  reader-api-v1/fixtures/conversation-one.json
2b0818c988d76409736c9907236a857bbb8eb9b9b471c5186dcb395c9cf3ecb5  reader-api-v1/fixtures/conversations-merged-pair.json
07167f6093b5397a3a6bd0b7b08edece1baf00009cad5503c3d5beaaaacd3cac  reader-api-v1/fixtures/coverage-consent.json
37aaae250146e7bfd04fd497235832bd0bc062d229081e5423e5c29238526e22  reader-api-v1/fixtures/coverage-credential-issued.json
b832244a04fce7b1cf7e961e1a477bc1f7b752e64c5134331efff29bb16c2e9b  reader-api-v1/fixtures/coverage-sources.json
d51567ef671727aa8fcfe2150b853db820ccc357b357e9c45f16ea9b4b30bea4  reader-api-v1/fixtures/device-write-failed.json
33be4d77b4934dbd1db9aa0b8355947372e23285b5eeca0d0d4323da2ceaba19  reader-api-v1/fixtures/devices-empty.json
28821a9e532adbf9d25f1aafba9fcf811277e7ef3fcc706310990721fa400b84  reader-api-v1/fixtures/devices-one.json
af92c662dc642d665bcd3da7201346d6b4b744d42108b9e4212ef90a1969f104  reader-api-v1/fixtures/error-401.json
ca79732a0cf11ef406d195d2299b29f5b498284d190e7f144dc702c22152ef81  reader-api-v1/fixtures/error-403.json
e536fa0a0a0891c79ba3ccd99b08d37ea5675556fbded10c2117b61aa10f5bf0  reader-api-v1/fixtures/error-404-conversation.json
4def982fc9bf01b2ad3237a1310539bd4de47e1d11cd397047e96ae68d766a2f  reader-api-v1/fixtures/error-410-events.json
a02bba01079312e40bc0505b097342cbba4a84e5b1c61c19b131a5a78c1d66cb  reader-api-v1/fixtures/event-session-revoked.json
01a9cb878b8c103bdc3abcf3ac89f3c3c7c9c60a66af7455eeb6db32b3f75794  reader-api-v1/fixtures/health.json
3ecf0988aa0ee62e71a57895b579d2b379848001a4b6118eb0a807cfab91dd36  reader-api-v1/fixtures/lease-issued.json
559d36cff49f86819d3bf48668d194213ed23f22fbf6265f49bc9ff8366c2077  reader-api-v1/fixtures/lease-keys.json
4fe77b713cf60445d3874be855a16476be00df3e2c34eb08ca689feb4a452d68  reader-api-v1/fixtures/local-send-record.json
fd306a24cb12b22050630e496a9640b8ca3d8089a2bc284a63c803f43a9befcd  reader-api-v1/fixtures/login-approved.json
63570002dc7f1e2d72451a4faf53146c6ab24d31847c4b02ae08bec3a0d7b2b1  reader-api-v1/fixtures/login-delivered.json
77e76c5a32a55af62d4c2d7df6ad43e07af156b2796dc2c20b7ddf91942f6566  reader-api-v1/fixtures/login-expired.json
054986dc031a8c575845e93af0e11f76a8d67164ce7c15ca131bffb9e1d1a1b4  reader-api-v1/fixtures/login-pending.json
26282d1259f6620bd63d832b6b5b101be3c904231fbb604892246dcc9f7acd9f  reader-api-v1/fixtures/login-started.json
15342230da06b4a5cf10a621e7a86420e7f6c28bb1dbc0ee2c45f8ea4da04bc2  reader-api-v1/fixtures/messages-channel-null-identity.json
2683e4adfd5245ab19ff75e265dc66ee3af43e729180db32e3cb0891d0dfa5d3  reader-api-v1/fixtures/native-push-registration.json
9cb8bd0ced794e161a0fdd89f57064318fd03d1e27bd05b948b9fc8346a3139b  reader-api-v1/fixtures/push-key.json
cfd9ad89ce70014c8d37b9243ff88e33b8bc53d3617feb8503ff82c7bd8055d6  reader-api-v1/fixtures/push-subscription.json
0df73e7fe0351686bc0a4032e11f46370db0cab1810ce2bb732e69ead4fe3880  reader-api-v1/fixtures/send-attempt-device-unknown.json
67c7a42fc8ae2d3a18cb2a6d1beb775834a066fb77bd9d77bcbd3eddeea717a5  reader-api-v1/fixtures/send-attempt-relayed.json
7e04e803beaa2463a8d1c1ca24fca193ebe6e07e909322f68ce12e72ab1ca1d8  reader-api-v1/fixtures/send-attempt-unsupported-transmitted.json
7361ffbf961ce345fd5983605057de4c671e0bccdf345c53a8dd3755cf80e16c  reader-api-v1/fixtures/send-options-relay.json
97b4c6c47308dd94e485bac75b8a17d446f81ba97bf684f435e46e2906368b81  reader-api-v1/fixtures/send-options.json
8f0a533c7a20d5bf7fb8efb423e72e0afc36f158e35aa8fb67a34f0510b0c28f  reader-api-v1/fixtures/send-refusal-over-budget.json
0243833a843feb2eac92cebcc3c80fa444f42bb6c6e3f58f63ce2804441431b6  reader-api-v1/fixtures/session-agent-token.json
35f42d46e1b4798793fad1f67bc067194ae271f46b2d81d28224eaee7d28e073  reader-api-v1/fixtures/session-device-user.json
0efe7ab0a0fbf2d6b0181a3415691873f7d6816692d2dc6cb76227c02ffa76f2  reader-api-v1/fixtures/session-no-devices.json
837f15714a816450a79c2a548109782e38559477089722d219a64cd1a637ea19  reader-api-v1/openapi.yaml
a0583b1b94eb2285fc43b2c15f02502ca35029a67f592c0486f6465200542100  reader-api-v1/packet-hash-vectors.json
```
