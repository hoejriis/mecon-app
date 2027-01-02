import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// The account model following the endpoint that endpoint discovery chose, over fake endpoints:
/// one synthetic Backend per endpoint host. The discovery client itself is tested in the
/// package; here its choice is given directly.
@Suite("MECON Backend endpoint discovery", .serialized)
@MainActor
struct MeconBackendDiscoveryTests {
  private let deployment = "dep_00112233445566778899aabbccddeeff"
  private let manualURL = URL(string: "https://manual.example.invalid/api/reader/v1")

  private func endpoint(_ id: String, instance: String, host: String, idScope: String = "deployment",
                        session: String? = "synthetic-session") -> DiscoveredEndpoint {
    DiscoveredEndpoint(deploymentId: deployment, endpointId: id, instanceId: instance, origin: "https://\(host)",
                       kind: .cloud, idScope: idScope, sessionId: session, sessionExpires: 2_000_000_000)
  }

  /// A model whose manual account talks to `manual` and whose discovered accounts talk to
  /// the backend of the endpoint's host.
  private func makeModel(manual: FakeBackend = FakeBackend(sendCapability: "available"),
                         endpoints: [String: FakeBackend]) throws -> MeconBackendModel {
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = try ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: #require(manualURL)),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: manual, eventTransport: manual) }
    )
    let model = MeconBackendModel(account: account) { endpoint, url in
      let backend = endpoints[url.host ?? ""] ?? FakeBackend(signedIn: false)
      let cookies = InMemorySessionCookieStore(initial: endpoint.sessionId.map { SessionCookie(value: $0) })
      return ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies },
        makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
      )
    }
    model.sendPollInterval = .milliseconds(10)
    return model
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  private func loaded(_ model: MeconBackendModel, host: String) async throws {
    try await waitUntil("snapshot of \(host)") { model.snapshot?.scope.host == host }
    try await waitUntil("stream live at \(host)") { if case .live = model.syncStatus { true } else { false } }
  }

  private func phase(_ model: MeconBackendModel, _ id: String) -> BackendOutgoing.Phase? {
    model.outgoing.first { $0.id == id }?.phase
  }

  private static func event(_ id: String) -> String {
    let body = #"{"event_id":"\#(id)","kind":"attempt_status","occurred_at":"2030-01-15T10:00:00Z","resource_id":null,"version":1}"#
    return "id: \(id)\ndata: \(body)\n\n"
  }

  // MARK: Manual mode

  @Test
  func `manual mode is unchanged: one endpoint, sends bound to no instance, drafts dropped on sign-out`() async throws {
    let manual = FakeBackend(sendCapability: "available")
    let model = try makeModel(manual: manual, endpoints: [:])
    await model.loadIfNeeded()
    try await loaded(model, host: "manual.example.invalid")
    #expect(model.discovery == nil)
    #expect(model.endpoint == manualURL)
    let chat = try #require(model.chats.first)
    #expect(chat.id == BackendChat.stableID(
      scope: AccountScope(host: "manual.example.invalid", userID: "usr_synthetic_alice"), conversationID: "conv_1"
    ))

    model.setDraft("draft (synthetic)", for: "conv_1")
    #expect(model.draft(for: "conv_1") == "draft (synthetic)")
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("accepted") { model.outgoing.first { $0.id == id }?.attemptID != nil }
    let item = try #require(model.outgoing.first)
    #expect(item.instance == nil)
    #expect(model.isOnInstance(of: item))
    #expect(manual.sendRequests.count == 1)

    // Leaving a discovery mode that was never entered changes nothing.
    await model.leaveDiscovery()
    #expect(model.outgoing.map(\.id) == [id])

    await model.signOut()
    #expect(model.drafts.isEmpty)
    #expect(model.outgoing.isEmpty)
  }

  @Test
  func `leaving discovery returns to the manual endpoint and drops the Deployment's account`() async throws {
    let manual = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available")
    let model = try makeModel(manual: manual, endpoints: ["cloud.example.invalid": cloud])
    await model.loadIfNeeded()
    try await loaded(model, host: "manual.example.invalid")
    model.setDraft("manual draft", for: "conv_1")

    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid"))
    #expect(model.drafts.isEmpty, "entering discovery is another account")
    try await loaded(model, host: "cloud.example.invalid")
    model.setDraft("deployment draft", for: "conv_1")

    await model.leaveDiscovery()
    #expect(model.discovery == nil)
    #expect(model.drafts.isEmpty)
    try await loaded(model, host: "manual.example.invalid")
    #expect(model.endpoint == manualURL)
    await model.signOut()
  }

  // MARK: Switching

  @Test
  func `a switch keeps the draft and the send's identity; the send in flight is not confirmed and goes only to its own instance`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available")
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    let onLocal = endpoint("ep-local", instance: "i-local", host: "local.example.invalid")
    let onCloud = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid")
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")

    model.setDraft("still typing (synthetic)", for: "conv_1")
    local.holdSends(true)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("posted and held") { local.sendRequests.count == 1 }
    let request = try #require(model.outgoing.first?.request)
    #expect(model.outgoing.first?.instance == "i-local")

    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(phase(model, id) == .notConfirmed, "its answer may never come: it may have been sent")
    #expect(model.draft(for: "conv_1") == "still typing (synthetic)")
    #expect(model.outgoing.map(\.id) == [id])
    #expect(model.outgoing.first?.request == request, "same attempt id, text and scope")

    // The answer from the endpoint left arrives late and changes nothing.
    local.holdSends(false)
    try await loaded(model, host: "cloud.example.invalid")
    try await Task.sleep(for: .milliseconds(100))
    #expect(phase(model, id) == .notConfirmed)

    // On another instance "check again" posts nothing: it cannot deduplicate the send.
    let item = try #require(model.outgoing.first)
    #expect(!model.isOnInstance(of: item))
    model.checkAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(cloud.sendRequests.isEmpty)
    #expect(local.sendRequests.count == 1)
    #expect(phase(model, id) == .notConfirmed)

    // Back on its own instance, the user's check posts the identical request there.
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    #expect(model.draft(for: "conv_1") == "still typing (synthetic)")
    model.checkAgain(id)
    try await waitUntil("checked") { local.sendRequests.count == 2 }
    try await waitUntil("accepted") { model.outgoing.first?.attemptID != nil }
    let posts = local.sendRequests
    #expect(posts[0].body == posts[1].body)
    #expect(posts.map { $0.headers["Idempotency-Key"] } == [id, id])
    #expect(cloud.sendRequests.isEmpty, "never sent to the other instance")
    await model.signOut()
  }

  @Test
  func `a send the switch overtakes before it leaves is posted nowhere`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available")
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")

    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid"))
    try await loaded(model, host: "cloud.example.invalid")
    try await Task.sleep(for: .milliseconds(100))
    #expect(local.sendRequests.isEmpty)
    #expect(cloud.sendRequests.isEmpty)
    #expect(phase(model, id) == .notConfirmed)
    await model.signOut()
  }

  @Test
  func `another endpoint of the same instance may take the user's check`() async throws {
    let local = FakeBackend(sendCapability: "available", sendAnswers: [.lose])
    let proxy = FakeBackend(sendCapability: "available")
    let model = try makeModel(endpoints: ["local.example.invalid": local, "proxy.example.invalid": proxy])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("not confirmed") { phase(model, id) == .notConfirmed }

    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-proxy", instance: "i-local", host: "proxy.example.invalid"))
    try await loaded(model, host: "proxy.example.invalid")
    try await Task.sleep(for: .milliseconds(50))
    #expect(proxy.sendRequests.isEmpty, "never posted again by itself")
    model.checkAgain(id)
    try await waitUntil("checked through the proxy") { proxy.sendRequests.count == 1 }
    #expect(proxy.sendRequests.first?.body == local.sendRequests.first?.body)
    await model.signOut()
  }

  // MARK: A switch while another sync is asked for

  @Test
  func `a push refresh while the new endpoint's session is read drops no draft and no send`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available")
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    model.pushSettleDelay = .milliseconds(50)
    await model.loadIfNeeded()
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    let sent = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("accepted") { model.outgoing.first?.attemptID != nil }
    model.setDraft("still typing (synthetic)", for: "conv_1")

    // The switch waits in `restore()`: the new endpoint's first session read has no answer.
    cloud.stage { $0.holdingFirstSession = true }
    let onCloud = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid")
    let deployment = deployment
    let switching = Task { await model.followDiscovery(deploymentID: deployment, endpoint: onCloud) }
    try await waitUntil("restore is held") { cloud.sessionReads == 1 }

    // The push refresh reads the new endpoint's session too, and gets its answer first.
    let refresh = Task { await model.refreshForPush(conversationID: "conv_1", inForeground: false) }
    try await waitUntil("the refresh read the session") { cloud.sessionReads == 2 }
    try await Task.sleep(for: .milliseconds(200))
    #expect(model.draft(for: "conv_1") == "still typing (synthetic)")
    #expect(model.outgoing.map(\.id) == [sent])
    #expect(model.snapshot != nil, "kept on screen until the new one is read")

    cloud.stage { $0.holdingFirstSession = false }
    await switching.value
    _ = await refresh.value
    try await loaded(model, host: "cloud.example.invalid")
    #expect(model.draft(for: "conv_1") == "still typing (synthetic)")
    #expect(model.outgoing.map(\.id) == [sent])
    await model.signOut()
  }

  @Test
  func `leaving while a switch is under way ends at the manual endpoint`() async throws {
    let manual = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available")
    let model = try makeModel(manual: manual, endpoints: ["cloud.example.invalid": cloud])
    await model.loadIfNeeded()
    try await loaded(model, host: "manual.example.invalid")
    cloud.stage { $0.holdingFirstSession = true }
    let onCloud = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid")
    let deployment = deployment
    let switching = Task { await model.followDiscovery(deploymentID: deployment, endpoint: onCloud) }
    try await waitUntil("restore is held") { cloud.sessionReads == 1 }

    let leaving = Task { await model.leaveDiscovery() }
    try await Task.sleep(for: .milliseconds(100))
    cloud.stage { $0.holdingFirstSession = false }
    await switching.value
    await leaving.value
    #expect(model.discovery == nil)
    #expect(model.endpoint == manualURL)
    try await loaded(model, host: "manual.example.invalid")
    await model.signOut()
  }

  // MARK: Reconciling

  @Test
  func `the snapshot stays during a switch, is replaced by the new endpoint's, and chats keep their ids`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    let before = model.chats.map(\.id)
    #expect(before.count == 1)

    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid"))
    #expect(model.snapshot?.scope.host == "local.example.invalid", "kept on screen until the new one is read")
    #expect(model.syncStatus == .connecting || model.syncStatus == .loading)
    #expect(model.chats.map(\.id) == before)
    try await loaded(model, host: "cloud.example.invalid")
    #expect(model.chats.map(\.id) == before, "an open chat stays open across the switch")
    #expect(cloud.eventOpens.count == 1)
    await model.signOut()
  }

  @Test
  func `ids of an instance's own scope are not matched: the snapshot goes at once`() async throws {
    let model = try makeModel(endpoints: ["local.example.invalid": FakeBackend(), "cloud.example.invalid": FakeBackend()])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    let before = model.chats.map(\.id)

    await model.followDiscovery(deploymentID: deployment,
                                endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid", idScope: "instance"))
    #expect(model.snapshot == nil)
    try await loaded(model, host: "cloud.example.invalid")
    #expect(model.chats.count == 1)
    #expect(model.chats.map(\.id) != before)
    await model.signOut()
  }

  @Test
  func `each endpoint's stream resumes from its own cursor, never another's`() async throws {
    let local = FakeBackend(streamFrames: [Self.event("e_local_1")])
    let cloud = FakeBackend(streamFrames: [Self.event("e_cloud_1")])
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    let onLocal = endpoint("ep-local", instance: "i-local", host: "local.example.invalid")
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    try await Task.sleep(for: .milliseconds(100))

    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid"))
    try await loaded(model, host: "cloud.example.invalid")
    try await Task.sleep(for: .milliseconds(100))
    #expect(cloud.eventOpens.map { $0.headers["Last-Event-ID"] } == [nil], "the local cursor is not used here")

    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await waitUntil("local stream opened again") { local.eventOpens.count == 2 }
    #expect(local.eventOpens.map { $0.headers["Last-Event-ID"] } == [nil, "e_local_1"])
    #expect(model.snapshot?.scope.host == "local.example.invalid", "what was read there is shown again")
    try await waitUntil("live again") { if case .live = model.syncStatus { true } else { false } }
    await model.signOut()
  }

  // MARK: Sessions and users

  @Test
  func `a renewed session at the same endpoint switches nothing`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let model = try makeModel(endpoints: ["local.example.invalid": local])
    var onLocal = endpoint("ep-local", instance: "i-local", host: "local.example.invalid")
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    local.holdSends(true)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("posted and held") { local.sendRequests.count == 1 }
    onLocal.sessionExpires = (onLocal.sessionExpires ?? 0) + 3600
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    #expect(phase(model, id) == .submitting)
    #expect(model.discovery?.endpoint?.sessionExpires == onLocal.sessionExpires)
    local.holdSends(false)
    try await waitUntil("accepted") { model.outgoing.first?.attemptID != nil }
    #expect(local.eventOpens.count == 1)
    await model.signOut()
  }

  @Test
  func `with no session at the new endpoint nothing is sent and nothing is dropped`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available", signedIn: false)
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    let sent = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("accepted") { model.outgoing.first?.attemptID != nil }
    model.setDraft("draft (synthetic)", for: "conv_1")

    await model.followDiscovery(deploymentID: deployment,
                                endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid", session: nil))
    #expect(model.capabilities == nil)
    #expect(model.send(text: "draft (synthetic)", conversationID: "conv_1", scopeID: nil) == nil)
    #expect(model.draft(for: "conv_1") == "draft (synthetic)")
    #expect(model.outgoing.map(\.id) == [sent])
    #expect(model.snapshot != nil)
    try await Task.sleep(for: .milliseconds(50))
    #expect(cloud.sendRequests.isEmpty)

    // No endpoint at all: the same.
    await model.followDiscovery(deploymentID: deployment, endpoint: nil)
    #expect(model.draft(for: "conv_1") == "draft (synthetic)")
    #expect(model.outgoing.map(\.id) == [sent])
    await model.signOut()
  }

  @Test
  func `another user's session on the new endpoint is another account: nothing is carried over`() async throws {
    let local = FakeBackend(sendCapability: "available")
    let cloud = FakeBackend(sendCapability: "available", userID: "usr_synthetic_bob")
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-local", instance: "i-local", host: "local.example.invalid"))
    try await loaded(model, host: "local.example.invalid")
    _ = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    model.setDraft("alice's draft", for: "conv_1")

    await model.followDiscovery(deploymentID: deployment, endpoint: endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid"))
    #expect(model.drafts.isEmpty)
    #expect(model.outgoing.isEmpty)
    try await waitUntil("bob's snapshot") { model.snapshot?.scope.userID == "usr_synthetic_bob" }
    await model.signOut()
  }

  // MARK: Device offers

  /// A model on `i-local` with the device offer listed there.
  private func offered(local: FakeBackend, cloud: FakeBackend, idScope: String = "deployment") async throws
    -> (model: MeconBackendModel, onLocal: DiscoveredEndpoint, onCloud: DiscoveredEndpoint) {
    local.stage { $0.offeringDevice = true }
    cloud.stage { $0.offeringDevice = true }
    let model = try makeModel(endpoints: ["local.example.invalid": local, "cloud.example.invalid": cloud])
    let onLocal = endpoint("ep-local", instance: "i-local", host: "local.example.invalid", idScope: idScope)
    let onCloud = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid", idScope: idScope)
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    await model.loadOffers()
    return (model, onLocal, onCloud)
  }

  @Test
  func `an unconfirmed answer to an offer is kept across a switch and repeated only on its own instance`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let (model, onLocal, onCloud) = try await offered(local: local, cloud: cloud)
    local.stage { $0.losingOfferAnswers = true }
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("not confirmed") { model.offers.first?.canTryAgain == true }
    let answer = try #require(model.offers.first?.answer)
    #expect(answer.instance == "i-local")

    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(model.offers.map(\.answer) == [answer])
    try await loaded(model, host: "cloud.example.invalid")
    await model.loadOffers()
    #expect(model.offers.map(\.answer) == [answer], "the offer listed here is the same one: still not confirmed")
    #expect(try !model.canRepeatAnswer(to: #require(model.offers.first)))
    model.repeatOfferAnswer("aoff_1")
    model.answerOffer("aoff_1", .decline)
    try await Task.sleep(for: .milliseconds(100))
    #expect(cloud.offerPosts.isEmpty, "never posted to the other instance")
    #expect(local.offerPosts.count == 1)
    #expect(model.offers.map(\.answer) == [answer])

    local.stage { $0.losingOfferAnswers = false }
    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    await model.loadOffers()
    #expect(model.offers.map(\.answer) == [answer], "kept although it is no longer listed")
    #expect(local.offerPosts.count == 1, "never repeated by itself")
    #expect(try model.canRepeatAnswer(to: #require(model.offers.first)))
    model.repeatOfferAnswer("aoff_1")
    try await waitUntil("accepted") { model.offers.first?.answer?.phase == .done }
    #expect(local.offerPosts.map(\.url.lastPathComponent) == ["accept", "accept"])
    #expect(local.offerPosts.map { $0.headers["Idempotency-Key"] } == [answer.key, answer.key])
    #expect(cloud.offerPosts.isEmpty)
    await model.signOut()
  }

  @Test
  func `a switch leaves an answer under way not confirmed, and its late end does not end the repeat`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let (model, onLocal, onCloud) = try await offered(local: local, cloud: cloud)
    local.stage { $0.heldOfferPosts = [1, 2] }
    model.answerOffer("aoff_1", .decline)
    try await waitUntil("posted and held") { local.offerPosts.count == 1 }

    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(model.offers.first?.answer?.phase == .notConfirmed)
    try await loaded(model, host: "cloud.example.invalid")

    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    model.repeatOfferAnswer("aoff_1")
    try await waitUntil("repeated and held") { local.offerPosts.count == 2 }

    // The first post's answer arrives now.
    local.stage { $0.heldOfferPosts = [2] }
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.offers.first?.answer?.phase == .submitting)
    local.stage { $0.heldOfferPosts = [] }
    try await waitUntil("declined") { model.offers.first?.answer?.phase == .done }
    #expect(local.offerPosts.count == 2)
    #expect(Set(local.offerPosts.map { $0.headers["Idempotency-Key"] }).count == 1)
    await model.signOut()
  }

  @Test
  func `an offer without an unconfirmed answer does not outlive its endpoint`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let (model, onLocal, onCloud) = try await offered(local: local, cloud: cloud)
    #expect(model.offers.count == 1)
    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(model.offers.isEmpty, "not answered")

    await model.followDiscovery(deploymentID: deployment, endpoint: onLocal)
    try await loaded(model, host: "local.example.invalid")
    await model.loadOffers()
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("accepted") { model.offers.first?.answer?.phase == .done }
    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(model.offers.isEmpty, "answered")
    await model.signOut()
  }

  @Test(arguments: [false, true])
  func `a read of the offers that a switch overtakes is dropped`(refused: Bool) async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let (model, _, onCloud) = try await offered(local: local, cloud: cloud, idScope: "instance")
    local.stage { $0.holdingOffers = true }
    let reads = local.offerReads
    let read = Task { await model.loadOffers() }
    try await waitUntil("the read is out") { local.offerReads == reads + 1 }

    // The switch waits for the new endpoint's session, the old account's scope still in place.
    cloud.stage { $0.holdingFirstSession = true }
    let change = Task { await model.followDiscovery(deploymentID: deployment, endpoint: onCloud) }
    try await waitUntil("the switch is under way") { cloud.sessionReads == 1 }
    local.stage {
      $0.refusingOffers = refused
      $0.holdingOffers = false
    }
    await read.value
    #expect(model.offers.isEmpty, "the other instance's offer is not listed here")
    #expect(!model.offersFailed)
    cloud.stage { $0.holdingFirstSession = false }
    await change.value
    try await loaded(model, host: "cloud.example.invalid")
    #expect(model.offers.isEmpty)
    await model.loadOffers()
    #expect(model.offers.map(\.id) == ["i-cloud/aoff_1"])
    await model.signOut()
  }

  @Test
  func `an unconfirmed answer is not taken for the offer of an instance with ids of its own`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend()
    let (model, _, onCloud) = try await offered(local: local, cloud: cloud, idScope: "instance")
    local.stage { $0.losingOfferAnswers = true }
    try model.answerOffer(#require(model.offers.first?.id), .accept)
    try await waitUntil("not confirmed") { model.offers.first?.canTryAgain == true }

    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    try await loaded(model, host: "cloud.example.invalid")
    await model.loadOffers()
    #expect(model.offers.map(\.id) == ["i-local/aoff_1", "i-cloud/aoff_1"])
    #expect(model.offers.map { $0.answer?.phase } == [.notConfirmed, nil])
    model.answerOffer("i-cloud/aoff_1", .accept)
    try await waitUntil("accepted here") { model.offers.last?.answer?.phase == .done }
    #expect(cloud.offerPosts.map { Array($0.url.pathComponents.suffix(2)) } == [["aoff_1", "accept"]])
    #expect(model.offers.first?.answer?.phase == .notConfirmed)
    await model.signOut()
  }

  @Test
  func `another user's session on the new endpoint keeps no answer to an offer`() async throws {
    let local = FakeBackend()
    let cloud = FakeBackend(userID: "usr_synthetic_bob")
    let (model, _, onCloud) = try await offered(local: local, cloud: cloud)
    local.stage { $0.losingOfferAnswers = true }
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("not confirmed") { model.offers.first?.canTryAgain == true }
    await model.followDiscovery(deploymentID: deployment, endpoint: onCloud)
    #expect(model.offers.isEmpty)
    await model.signOut()
  }

  @Test
  func `an endpoint of another Deployment, or with no https origin, is not followed`() async throws {
    let model = try makeModel(endpoints: ["cloud.example.invalid": FakeBackend()])
    var foreign = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid")
    foreign.deploymentId = "dep_ffffffffffffffffffffffffffffffff"
    await model.followDiscovery(deploymentID: deployment, endpoint: foreign)
    #expect(model.discovery?.endpoint == nil)
    #expect(model.endpoint == nil)
    var plain = endpoint("ep-cloud", instance: "i-cloud", host: "cloud.example.invalid")
    plain.origin = "http://cloud.example.invalid"
    await model.followDiscovery(deploymentID: deployment, endpoint: plain)
    #expect(model.discovery?.endpoint == nil)
    #expect(model.snapshot == nil)
  }
}
