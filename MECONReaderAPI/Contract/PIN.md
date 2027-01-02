# Pinned mecon-backend contracts

The three contracts vendored in this directory come from one mecon-backend release. Do not edit them or this file
by hand: `MECONReaderAPI/scripts/contracts.py` writes both, and CI compares them with the release.

- Source repository: https://github.com/hoejriis/mecon-backend (GitHub mirror)
- Release tag: `v0.9.71`
- Commit: `27aa2a5da0cd9b0739d635c482aecac5704910be`

| Contract | Source | Version |
| --- | --- | --- |
| `reader-api-v1/` | `contracts/reader-api/v1/` (`openapi.yaml`, `fixtures`, `cases/leases.json`, `cases/native.json`, `packet-hash-vectors.json`) | `1.0.0-draft.28` |
| `coverage-ingestion-v1/` | `contracts/coverage-ingestion/v1/` (the whole directory) | `1.0.0-draft.2` |
| `endpoint-discovery-v1/` | `contracts/endpoint-discovery/v1/` (the whole directory) | `1.0.0-draft.5` |

## Updating

Run `MECONReaderAPI/scripts/contracts.py sync vX.Y.Z` with a newer release tag. It replaces the three directories and
rewrites this file. Then set `ReaderContract.version` to the new `info.version`, run `MECONReaderClient/generate.sh` for the
generated client and reference and `swift test --package-path MECONReaderAPI`, review the diff and record any new
compatibility gaps in `MECONReaderAPI/COMPATIBILITY.md`.

## Checksums (sha256)

```
0848a00fa94c5b09c83a94ee9f26f8f33dfabe074a7665bc3e88c56f3402259b  coverage-ingestion-v1/README.md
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
fa2380bcd54539f0f368d08726c8b898be3f57f42206e39bb42eeb806e2fc132  endpoint-discovery-v1/profile.json
2095359dc807d5ecf50d8626a7b887c59d17f028a967b7c053dfe4f2604253d7  endpoint-discovery-v1/profile.schema.json
f1d387ddb061c5a8c98e8ffd97660eaeff5f53af19b72f26f78242fc733f92d2  endpoint-discovery-v1/schemas/catalogue.schema.json
b901dff7f5d67ec81bef94998a450096816b0f10cc95f4ec901e5c5dde831da6  endpoint-discovery-v1/schemas/grant.schema.json
f1c383276eec71a46f29b8124f6c0cd4740cfd0511c904cb648504b5eb8ae303  endpoint-discovery-v1/schemas/handoff.schema.json
8eaf339a6a9448a145d57756ff431ece582c8b2eb75f35da85fe4185fbc89482  endpoint-discovery-v1/schemas/identity.schema.json
3cbc417183d52a8ce552902f1a4058072ae25d6e4fabbc161dde776b7af197ba  endpoint-discovery-v1/schemas/invitation.schema.json
659466214557be154a7c94f68319de6e46bdda3f833627a9dc2f16d70d5a6532  endpoint-discovery-v1/schemas/wire.schema.json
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
9f3a60b85491c0cf23c09db77f560579a6588ab013db417187d4970f1370ee02  reader-api-v1/openapi.yaml
a0583b1b94eb2285fc43b2c15f02502ca35029a67f592c0486f6465200542100  reader-api-v1/packet-hash-vectors.json
```
