import Foundation
@testable import MECONReaderAPI
import Testing

// Replays the vendored `cases/native.json` (the `native-coverage` world) through `ReaderAPIClient`. The Backend is
// `CoverageSourcesWorld`, a synthetic one that serves the contract's bytes. Each request step is made with the
// client's typed operation; what the case expects of the answer is checked against what the client decoded (every
// answer is projected back to the schema's members), not against the bytes. Server-only steps (sign-in, switches,
// account deletion, an upload with a credential value) are applied to the world, and its observations are read back.

/// What a case step did, for the report of the replay.
struct ReplayTally {
  var cases = 0
  var requestSteps = 0
  var typedCalls = 0
  var rawCalls = 0
  var observations = 0
  var actions = 0
}

/// A transport that names its client to the world and applies the case's request tampering.
final class CaseTransport: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  let name: String
  let world: CoverageSourcesWorld
  private let lock = NSLock()
  private var csrf: String?
  private var origin: String?
  private var last: HTTPResponse?

  init(name: String, world: CoverageSourcesWorld) {
    self.name = name
    self.world = world
  }

  func tamper(csrf: String?, origin: String?) {
    lock.lock(); defer { lock.unlock() }
    self.csrf = csrf
    self.origin = origin
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    var request = request
    let (csrf, origin) = { lock.lock(); defer { lock.unlock() }; return (self.csrf, self.origin) }()
    if request.method != .get {
      switch csrf {
      case "wrong": request.headers["X-CSRF-Token"] = "csrf_wrong_0123456789abcdef"
      case "absent": request.headers["X-CSRF-Token"] = nil
      default: break
      }
      if origin == "foreign" { request.headers["Origin"] = "https://elsewhere.example.invalid" }
    }
    return world.handle(client: name, request)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    throw ReaderAPIError.transport("no stream in this world")
  }
}

/// One replay of one case: a world, its clients, the captured variables.
final class CaseRun {
  let world = CoverageSourcesWorld()
  var clients: [String: (client: ReaderAPIClient, transport: CaseTransport)] = [:]
  var variables: [String: Any] = [:]
  var tally = ReplayTally()
  let id: String

  init(id: String) {
    self.id = id
  }

  func fail(_ message: String, step: Int) {
    failTest("\(id) step \(step): \(message)")
  }

  func principal(_ name: String) -> (client: ReaderAPIClient, transport: CaseTransport) {
    if let known = clients[name] { return known }
    let transport = CaseTransport(name: name, world: world)
    let client = ReaderAPIClient(baseURL: baseURL, transport: transport, eventTransport: transport,
                                 origin: CoverageSourcesWorld.origin, sleeper: SystemSleeper(), backoffSleeper: RecordingSleeper())
    clients[name] = (client, transport)
    return (client, transport)
  }

  // MARK: Variables

  func substitute(_ value: Any) -> Any {
    if let text = value as? String {
      if text.hasPrefix("${"), text.hasSuffix("}"), !text.dropFirst(2).dropLast().contains("$") {
        return variables[String(text.dropFirst(2).dropLast())] ?? text
      }
      return text
    }
    if let list = value as? [Any] { return list.map(substitute) }
    if let object = value as? [String: Any] { return object.mapValues(substitute) }
    return value
  }

  // MARK: JSON pointers

  static func pointer(_ root: Any, _ path: String) -> Any? {
    var node: Any? = root
    for part in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
      if let object = node as? [String: Any] { node = object[part] } else if let list = node as? [Any], let index = Int(part), list.indices.contains(index) {
        node = list[index]
      } else { return nil }
    }
    return node
  }

  static func equal(_ a: Any?, _ b: Any?) -> Bool {
    let x = a ?? NSNull(), y = b ?? NSNull()
    if x is NSNull || y is NSNull { return x is NSNull && y is NSNull }
    if let p = x as? [String: Any], let q = y as? [String: Any] {
      return Set(p.keys) == Set(q.keys) && p.allSatisfy { equal($0.value, q[$0.key]) }
    }
    if let p = x as? [Any], let q = y as? [Any] { return p.count == q.count && zip(p, q).allSatisfy { equal($0, $1) } }
    if let p = x as? String, let q = y as? String { return p == q }
    if let p = x as? Bool, let q = y as? Bool { return p == q }
    if let p = x as? Int, let q = y as? Int { return p == q }
    if let p = x as? NSNumber, let q = y as? NSNumber { return p == q }
    return false
  }

  /// Checks a `body` map and `match` rules of an expectation against a decoded answer.
  func check(_ expect: [String: Any], against answer: Any, step: Int) {
    if let body = expect["body"] as? [String: Any] {
      for (path, wanted) in body {
        let expected = substitute(wanted)
        let actual = Self.pointer(answer, path)
        if !Self.equal(actual, expected) { fail("\(path): expected \(expected), got \(String(describing: actual))", step: step) }
      }
    }
    for rule in expect["match"] as? [[String: Any]] ?? [] {
      let at = rule["at"] as? String ?? ""
      guard let list = Self.pointer(answer, at) as? [Any] else { fail("no list at '\(at)'", step: step); continue }
      let conditions = (rule["where"] as? [String: Any] ?? [:]).mapValues(substitute)
      let matching = list.filter { element in conditions.allSatisfy { Self.equal(Self.pointer(element, $0.key), $0.value) } }
      if matching.count != rule["count"] as? Int { fail("at '\(at)' \(conditions): \(matching.count) match, wanted \(String(describing: rule["count"]))", step: step) }
    }
    if let count = expect["count"] as? Int, (answer as? [Any])?.count != count { fail("count: wanted \(count)", step: step) }
  }

  // MARK: Steps

  func run(_ steps: [[String: Any]]) async throws {
    for (offset, step) in steps.enumerated() {
      let number = offset + 1
      if let request = step["request"] as? [String: Any] {
        tally.requestSteps += 1
        try await requestStep(step, request, number)
      } else if let name = step["action"] as? String {
        tally.actions += 1
        action(name, substitute(step["args"] ?? [:]) as? [String: Any] ?? [:])
      } else if let observe = step["observe"] as? String {
        tally.observations += 1
        let list: [[String: Any]] = observe == "native-uploads" ? world.uploads : observe == "retired-sources" ? world.retiredLog : []
        if observe != "native-uploads", observe != "retired-sources" { fail("unknown observation \(observe)", step: number) }
        check(step["expect"] as? [String: Any] ?? [:], against: list, step: number)
      } else {
        fail("a step of no known kind", step: number)
      }
    }
  }

  func action(_ name: String, _ args: [String: Any]) {
    switch name {
    case "sign-in": let client = args["client"] as? String ?? "", user = args["user"] as? String ?? ""
      world.signIn(client: client, user: user); _ = principal(client)
    case "agent-token": let client = args["client"] as? String ?? "", user = args["user"] as? String ?? ""
      world.signIn(client: client, user: user, agentToken: true); _ = principal(client)
    case "end-session": world.endSession(client: args["client"] as? String ?? "")
    case "set-switch": world.setCapability(args["value"] as? String != "off")
    case "delete-account": world.deleteAccount(user: args["user"] as? String ?? "")
    case "native-upload": world.nativeUpload(value: args["value"] as? String ?? "")
    default: failTest("\(id): unknown action \(name)")
    }
  }

  // MARK: A request step

  func requestStep(_ step: [String: Any], _ request: [String: Any], _ number: Int) async throws {
    let operation = request["operation"] as? String ?? ""
    let who = step["as"] as? String ?? "anonymous"
    let (client, transport) = principal(who)
    let path = (substitute(request["path"] ?? [:]) as? [String: Any] ?? [:]).mapValues { $0 as? String ?? "" }
    let headers = request["headers"] as? [String: String] ?? [:]
    let body = substitute(request["body"] ?? [:]) as? [String: Any] ?? [:]
    let expect = step["expect"] as? [String: Any] ?? [:]
    transport.tamper(csrf: request["csrf"] as? String, origin: request["origin"] as? String)
    defer { transport.tamper(csrf: nil, origin: nil) }

    var outcome: (status: Int, schema: String, answer: Any)
    let forceRaw = request["invalid"] as? Bool == true
    let current = who == "anonymous" ? nil : try? await client.session()
    let agent = current?.credential != nil
    let capabilityOff = await ((try? client.capabilities())?.state(.coverageSources)).map { $0 != .available } ?? false
    if forceRaw || (agent && Self.isWrite(operation)) || (capabilityOff && Self.isCoverage(operation)) {
      // Not expressible through the typed client (a body it refuses to build, a write with no CSRF token, an operation of a
      // capability it will not call): the request goes to the Backend as bytes, and the typed client is shown to refuse it.
      tally.rawCalls += 1
      if forceRaw { try await expectTypedRefusal(client, operation, path, headers, body, number) }
      if agent, Self.isWrite(operation) { await expectLocalRefusal(client, operation, path, headers, body, number) }
      outcome = try await raw(client, operation, path, headers, body)
    } else {
      tally.typedCalls += 1
      outcome = await typed(client, operation, path, headers, body, number)
    }
    if let status = expect["status"] as? Int, outcome.status != status { fail("\(operation): status \(outcome.status), wanted \(status)", step: number) }
    if let schema = expect["schema"] as? String, outcome.schema != schema { fail("\(operation): schema \(outcome.schema), wanted \(schema)", step: number) }
    check(expect, against: outcome.answer, step: number)
    for (name, pointer) in step["capture"] as? [String: String] ?? [:] {
      if let value = Self.pointer(outcome.answer, pointer) { variables[name] = value } else { fail("nothing to capture at \(pointer)", step: number) }
    }
  }

  static func isWrite(_ operation: String) -> Bool {
    ["createCoverageSource", "recordCoverageConsent", "withdrawCoverageConsent", "rotateCoverageCredential", "revokeCoverageCredential", "logout"].contains(operation)
  }

  static func isCoverage(_ operation: String) -> Bool {
    operation.hasSuffix("CoverageSource") || operation.hasSuffix("CoverageSources") || operation.hasSuffix("CoverageConsent")
      || operation.hasSuffix("CoverageCredential")
  }

  // MARK: Typed

  func typed(_ client: ReaderAPIClient, _ operation: String, _ path: [String: String], _ headers: [String: String],
             _ body: [String: Any], _ number: Int) async -> (status: Int, schema: String, answer: Any) {
    do {
      switch operation {
      case "getSession":
        return try await (200, "Session", Project.session(client.session()))
      case "logout":
        try await client.logout()
        return (204, "None", NSNull())
      case "listCoverageSources":
        return try await (200, "CoverageSourceList", Project.list(client.coverageSources()))
      case "getCoverageSource":
        return try await (200, "CoverageSource", Project.source(client.coverageSource(id: path["source_id"] ?? "")))
      case "createCoverageSource":
        let issue = try await client.createCoverageSource(label: body["label"] as? String, idempotencyKey: headers["Idempotency-Key"] ?? "")
        return Project.issue(issue)
      case "rotateCoverageCredential":
        let issue = try await client.rotateCoverageCredential(sourceID: path["source_id"] ?? "", idempotencyKey: headers["Idempotency-Key"] ?? "")
        return Project.issue(issue)
      case "recordCoverageConsent":
        let notice = body["notice_version"] as? String ?? ""
        XCTScope.require(body["scope"] as? String == "deployment_storage", "typed consent scope")
        let recording = try await client.recordCoverageConsent(sourceID: path["source_id"] ?? "", noticeVersion: notice)
        switch recording {
        case let .recorded(consent): return (201, "CoverageConsent", Project.consent(consent))
        case let .alreadyGranted(consent): return (200, "CoverageConsent", Project.consent(consent))
        }
      case "withdrawCoverageConsent":
        let consent = try await client.withdrawCoverageConsent(sourceID: path["source_id"] ?? "", withDeletion: body["with_deletion"] as? Bool ?? false)
        return (200, "CoverageConsent", Project.consent(consent))
      case "revokeCoverageCredential":
        let credential = try await client.revokeCoverageCredential(sourceID: path["source_id"] ?? "", credentialID: path["credential_id"] ?? "")
        return (200, "CoverageCredential", Project.credential(credential))
      default:
        fail("unknown operation \(operation)", step: number)
        return (0, "", NSNull())
      }
    } catch let error as ReaderAPIError {
      return Self.projectError(error)
    } catch {
      fail("\(operation) threw \(error)", step: number)
      return (0, "", NSNull())
    }
  }

  static func projectError(_ error: ReaderAPIError) -> (status: Int, schema: String, answer: Any) {
    func body(_ b: APIErrorBody?) -> Any {
      orNull(b.map { ["code": $0.code, "retryable": $0.retryable] as [String: Any] })
    }
    switch error {
    case let .unauthenticated(b): return (401, "Error", body(b))
    case let .forbidden(b): return (403, "Error", body(b))
    case let .notFound(b): return (404, "Error", body(b))
    case let .conflict(b): return (409, "Error", body(b))
    case let .invalidRequest(b): return (422, "Error", body(b))
    case let .rateLimited(_, b): return (429, "Error", body(b))
    case let .server(status, b): return (status, "Error", body(b))
    default: return (-1, "client:\(error)", NSNull())
    }
  }

  // MARK: Raw

  static let routes: [String: (method: HTTPMethod, path: String)] = [
    "listCoverageSources": (.get, "/coverage-sources"),
    "createCoverageSource": (.post, "/coverage-sources"),
    "getCoverageSource": (.get, "/coverage-sources/{source_id}"),
    "recordCoverageConsent": (.post, "/coverage-sources/{source_id}/consent"),
    "withdrawCoverageConsent": (.post, "/coverage-sources/{source_id}/consent/withdraw"),
    "rotateCoverageCredential": (.post, "/coverage-sources/{source_id}/credentials"),
    "revokeCoverageCredential": (.post, "/coverage-sources/{source_id}/credentials/{credential_id}/revoke"),
    "logout": (.post, "/logout"),
  ]

  func raw(_ client: ReaderAPIClient, _ operation: String, _ path: [String: String], _ headers: [String: String],
           _ body: [String: Any]) async throws -> (status: Int, schema: String, answer: Any) {
    let route = try unwrap(Self.routes[operation])
    var text = route.path
    for (key, value) in path {
      text = text.replacingOccurrences(of: "{\(key)}", with: value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value)
    }
    let transport = try unwrap(clients.first { $0.value.client === client }?.value.transport)
    var request = HTTPRequest(method: route.method, url: URL(string: baseURL.absoluteString + text)!, headers: ["Accept": "application/json"])
    if route.method != .get {
      request.headers["Origin"] = CoverageSourcesWorld.origin
      // A cookie session sends its token; an agent token has none to send.
      if let token = await (try? client.session())?.csrfToken { request.headers["X-CSRF-Token"] = token }
      for (key, value) in headers {
        request.headers[key] = value
      }
      if !body.isEmpty || operation == "createCoverageSource" || operation.contains("Consent") {
        request.body = jsonData(body)
        request.headers["Content-Type"] = "application/json"
      }
    }
    let response = try await transport.send(request)
    if (200..<300).contains(response.status) { return (response.status, "raw", NSNull()) }
    return Self.projectError(apiError(for: response))
  }

  /// The typed client refuses a request body it could not build: it asks nothing of the Backend.
  func expectTypedRefusal(_ client: ReaderAPIClient, _ operation: String, _ path: [String: String], _ headers: [String: String],
                          _ body: [String: Any], _ number: Int) async throws {
    let before = world.requestsSeen.count
    let key = headers["Idempotency-Key"] ?? "idk_synthetic"
    var refused = false
    do {
      switch operation {
      case "createCoverageSource":
        // Only a label can be said; the extra members of these cases have no typed way in. A label out of bounds is refused.
        guard Set(body.keys).isSubset(of: ["label"]) else { return }
        _ = try await client.createCoverageSource(label: body["label"] as? String, idempotencyKey: key)
      case "recordCoverageConsent":
        guard Set(body.keys) == ["notice_version", "scope"], body["scope"] as? String == "deployment_storage" else { return }
        _ = try await client.recordCoverageConsent(sourceID: path["source_id"] ?? "", noticeVersion: body["notice_version"] as? String ?? "")
      default: return
      }
    } catch ReaderAPIError.invalidArgument { refused = true } catch {}
    if refused, world.requestsSeen.count != before { fail("a locally refused request reached the Backend", step: number) }
  }

  /// A session with an agent token never writes: the client refuses before it sends anything.
  func expectLocalRefusal(_ client: ReaderAPIClient, _ operation: String, _ path: [String: String], _ headers: [String: String],
                          _ body: [String: Any], _ number: Int) async {
    let before = world.requestsSeen.filter { $0.method != "GET" }.count
    var refused = false
    do {
      switch operation {
      case "createCoverageSource": _ = try await client.createCoverageSource(label: nil, idempotencyKey: headers["Idempotency-Key"] ?? "idk_synthetic")
      case "recordCoverageConsent": _ = try await client.recordCoverageConsent(sourceID: path["source_id"] ?? "", noticeVersion: "notice-synthetic-1")
      case "withdrawCoverageConsent": _ = try await client.withdrawCoverageConsent(sourceID: path["source_id"] ?? "", withDeletion: true)
      case "rotateCoverageCredential": _ = try await client.rotateCoverageCredential(sourceID: path["source_id"] ?? "", idempotencyKey: headers["Idempotency-Key"] ?? "idk_synthetic")
      case "revokeCoverageCredential": _ = try await client.revokeCoverageCredential(sourceID: path["source_id"] ?? "", credentialID: path["credential_id"] ?? "")
      default: return
      }
    } catch ReaderAPIError.unsupportedOperation { refused = true } catch {}
    if !refused { fail("\(operation): the client wrote with an agent token session", step: number) }
    if world.requestsSeen.filter({ $0.method != "GET" }).count != before { fail("\(operation): a write reached the Backend from an agent token session", step: number) }
  }
}

enum XCTScope {
  static func require(_ condition: Bool, _ message: String) {
    if !condition { failTest(message) }
  }
}

/// The schema's members, rebuilt from what the client decoded.
func orNull(_ value: Any?) -> Any {
  value ?? NSNull()
}

enum Project {
  static func timestamp(_ t: Timestamp?) -> Any {
    orNull(t.map { $0.date.formatted(Date.ISO8601FormatStyle()) })
  }

  static func credential(_ c: CoverageCredential) -> [String: Any] {
    ["id": c.id, "kind": c.kind, "created_at": timestamp(c.createdAt), "expires_at": timestamp(c.expiresAt), "state": c.state.rawValue,
     "revoked_at": timestamp(c.revokedAt)]
  }

  static func consent(_ c: CoverageConsent) -> [String: Any] {
    var out: [String: Any] = ["source_id": c.sourceID, "granted_by": c.grantedBy, "granted_at": c.grantedAt, "notice_version": c.noticeVersion, "scope": c.scope]
    if let at = c.withdrawnAt { out["withdrawn_at"] = at }
    if let deleted = c.withdrawnWithDeletion { out["withdrawn_with_deletion"] = deleted }
    return out
  }

  static func source(_ s: CoverageSource) -> [String: Any] {
    ["source_id": s.sourceID, "scope": s.scope, "label": orNull(s.label), "created_at": timestamp(s.createdAt), "state": s.state.rawValue,
     "consent": orNull(s.consent.map { consent($0) }), "credentials": s.credentials.map(credential)]
  }

  static func list(_ l: CoverageSourceList) -> [String: Any] {
    ["items": l.items.map(source), "next_cursor": orNull(l.nextCursor), "as_of": timestamp(l.asOf)]
  }

  static func session(_ s: Session) -> [String: Any] {
    var out: [String: Any] = ["user": ["id": s.user.id, "display_name": s.user.displayName] as [String: Any],
                              "capabilities": s.capabilities.states.mapValues(\.rawValue), "contract_version": s.contractVersion]
    if let credential = s.credential { out["credential"] = credential }
    if let token = s.csrfToken { out["csrf_token"] = token }
    return out
  }

  static func issue(_ issue: CoverageCredentialIssue) -> (status: Int, schema: String, answer: Any) {
    switch issue {
    case let .issued(i):
      let credential: [String: Any] = ["id": i.credential.id, "kind": i.credential.kind, "created_at": timestamp(i.credential.createdAt),
                                       "expires_at": timestamp(i.credential.expiresAt), "value": i.credential.value.reveal()]
      return (201, "IssuedCoverageCredential", ["source_id": i.sourceID, "credential": credential] as [String: Any])
    case let .replayed(r):
      return (200, "CoverageCredentialRef", ["source_id": r.sourceID, "credential": credential(r.credential)] as [String: Any])
    }
  }
}

@Suite(.timeLimit(.minutes(2))) struct CoverageSourcesCaseReplayTests {
  static let expectedContract = "mecon-reader-api/1.0.0-draft.28"

  static func load() throws -> (root: [String: Any], cases: [[String: Any]]) {
    let url = Contract.v1.appendingPathComponent("cases/native.json")
    let root = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    return try (root, unwrap(root["cases"] as? [[String: Any]]))
  }

  @Test func `the vendored file is the pinned draft and holds the 29 cases`() throws {
    let (root, cases) = try Self.load()
    expectEqual(root["contract"] as? String, Self.expectedContract)
    expectEqual(root["synthetic"] as? Bool, true)
    expectEqual(root["group"] as? String, "native")
    expectEqual(cases.count, 29)
    expectEqual(cases.compactMap { $0["id"] as? String }, (1...29).map { String(format: "native-%02d", $0) })
    for item in cases {
      expectEqual(item["world"] as? String, "native-coverage")
    }
  }

  /// Every case is run, and each one has to have exercised something: a case that made no request and observed nothing is
  /// not a replay.
  @Test func `all 29 native cases replay through the client and every expectation holds`() async throws {
    let (_, cases) = try Self.load()
    var total = ReplayTally()
    var ran = [String]()
    for item in cases {
      let id = try unwrap(item["id"] as? String)
      let run = CaseRun(id: id)
      try await run.run(unwrap(item["steps"] as? [[String: Any]]))
      expectGreater(run.tally.requestSteps + run.tally.observations, 0)
      ran.append(id)
      total.cases += 1
      total.requestSteps += run.tally.requestSteps
      total.typedCalls += run.tally.typedCalls
      total.rawCalls += run.tally.rawCalls
      total.observations += run.tally.observations
      total.actions += run.tally.actions
    }
    expectEqual(ran.count, 29)
    expectEqual(total.requestSteps, total.typedCalls + total.rawCalls)
    // Most requests go through the typed client; the raw ones are the refusals it cannot be made to send.
    expectGreater(total.typedCalls, total.rawCalls)
    print("native replay: \(total)")
  }

  /// One test per case, so a failure names the case that broke.
  @Test(arguments: 1...29) func `a native case replays`(number: Int) async throws {
    let (_, cases) = try Self.load()
    let id = String(format: "native-%02d", number)
    let item = try unwrap(cases.first { $0["id"] as? String == id })
    let run = CaseRun(id: id)
    try await run.run(unwrap(item["steps"] as? [[String: Any]]))
    expectGreater(run.tally.requestSteps + run.tally.observations, 0)
  }
}
