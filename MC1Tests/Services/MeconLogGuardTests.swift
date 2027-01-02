import Foundation
import Testing

/// Reads the sources and refuses any MECON log line that could carry content. A line may only
/// interpolate what is listed here; an outcome, error, request or model value does not pass.
private enum MeconLogGuard {
  /// The values that may be handed to `MeconLog.id` or `MeconDiagnostics.identifier`: ids of
  /// models and requests, error codes and hosts. Nothing that names a token, cookie or text.
  static let idArguments: Set<String> = [
    "attempt.clientAttemptID", "attempt.id", "body?.code", "body?.requestID", "channelID", "code", "contactID",
    "conversationID", "deployment", "deploymentID", "discovery?.deploymentID", "id", "identityID", "next?.endpointId",
    "outgoing[index].conversationID", "outgoing[index].id", "parsed.deploymentId", "record.id",
    "request.clientAttemptID", "request.endpoint.host", "result.reason", "url.host", "write.id",
  ]

  /// Closed enums' raw values.
  static let rawValues: Set<String> = [
    "answer.choice.rawValue", "attempt.request.environment.rawValue", "attempt.status.rawValue", "exchange.method.rawValue", "fault.rawValue",
    "kind.rawValue", "state.rawValue", "why.rawValue", "write.kind.rawValue", "write.status.rawValue",
  ]

  /// Numbers, Bools and calls that answer only with fixed text or a number.
  static let anyFile: [String] = [
    #"^MeconLog\.describe\(error\)$"#,
    #"^MeconLog\.milliseconds\((since: started|exchange\.duration)\)$"#,
    #"^milliseconds\(exchange\.duration\)$"#,
    #"^MeconDiagnostics\.describe\((oldValue|state|ended)\)$"#,
    #"^Self\.logName\((oldValue|syncStatus|new|outgoing\[index\]\.phase)\)$"#,
    #"^LoggingCoverageTransport\.describe\(result\)$"#,
    #"^[A-Za-z_][A-Za-z0-9_.\[\]]*\.(logDescription|logName)$"#,
    // A choice between two fixed texts.
    #"^[A-Za-z_][A-Za-z0-9_.]* \? "[^"\\]*" : "[^"\\]*"$"#,
  ]

  /// Plain names, each only in the file where its type is known.
  static let perFile: [String: Set<String>] = [
    // `name` is a `StaticString`; the others are Bools.
    "MeconBackendModel.swift": ["name", "inForeground", "isOffline", "within", "attempt",
                                "BackendErrorSummary(end: end).kind"],
    // `path` is one of `ReaderAPIExchangeLog`'s templates; a refusal's reason is a closed enum and its path is filtered
    // segment by segment when it is made.
    "MeconLog.swift": ["path", #"exchange.status.map(String.init) ?? "none""#, "refusal.reason.rawValue", "refusal.path"],
    "LoggingCoverageTransport.swift": ["batch", "request.body.count", "response.status", "accepted", "duplicate",
                                       "rejected", "remaining", "size", #"status.map(String.init) ?? "none""#],
    "PushAppDelegate.swift": ["NativePush.hex(deviceToken).prefix(8)"],
    "MeconDiagnostics.swift": [#"code.flatMap(identifier) ?? "no code""#],
    "BackendWrites.swift": [],
    // The package's own describer: fixed texts, numbers, and the two values `LogIdentifier.filter` has passed.
    "Diagnostics.swift": ["kind", #"httpStatus.map(String.init) ?? "none""#, #"safeCode ?? "none""#,
                          #"safeRequestID ?? "none""#, "number", "limit.rawValue"],
  ]

  /// Files where a line is built up in a variable called `line`, which is checked instead.
  static let lineBuilders: Set<String> = ["MeconLog.swift", "LoggingCoverageTransport.swift"]

  /// Where a line or something it calls may be written: the app and the packages it is built from.
  static let folders = ["MC1", "MC1Widgets", "MC1Services/Sources", "MeshCore/Sources", "MECONReaderAPI/Sources"]

  /// The bodies whose text a line may hold. In the package's `Diagnostics.swift` also the `kind` its describer names.
  static func describers(in file: String) -> String {
    let kind = file == "Diagnostics.swift" ? "var kind|" : ""
    return "(" + kind + #"var logName|var logDescription|func logName|func describe\(_ (result|state))[^{\n]*\{"#
  }

  /// Every source that writes a line or declares a describer.
  static func sources(under root: URL) throws -> [(file: String, source: String)] {
    var sources: [(file: String, source: String)] = []
    for folder in folders {
      let files = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
      while let url = files?.nextObject() as? URL {
        guard url.pathExtension == "swift" else { continue }
        let source = try String(contentsOf: url, encoding: .utf8)
        guard source.contains("MeconLog") || source.contains("logName") || source.contains("logDescription") else { continue }
        sources.append((url.lastPathComponent, source))
      }
    }
    return sources
  }

  static func allows(_ expression: String, in file: String) -> Bool {
    if rawValues.contains(expression) || perFile[file]?.contains(expression) == true { return true }
    for function in ["MeconLog.id(", "MeconDiagnostics.identifier("] where expression.hasPrefix(function) {
      let rest = expression.dropFirst(function.count)
      guard let end = rest.lastIndex(of: ")") else { return false }
      let tail = rest[rest.index(after: end)...]
      return idArguments.contains(String(rest[..<end])) && (tail.isEmpty || tail == #" ?? "unreadable""#)
    }
    return anyFile.contains { expression.range(of: $0, options: .regularExpression) != nil }
  }

  /// What is wrong in one source file: empty when every line is made of fixed text and allowed values.
  static func violations(in source: String, file: String) -> [String] {
    let code = Array(withoutComments(source))
    let text = String(code)
    var found: [String] = []
    func check(_ expressions: [String]) {
      found += expressions.filter { !allows($0, in: file) }.map { "\(file): interpolates \($0)" }
    }

    let receiver = file == "MeconLog.swift" ? #"(?:MeconLog\.|\b)(?:backend)"# : #"MeconLog\s*\.\s*(?:backend|push|appDelegate|coverage)"#
    for match in matches(receiver + #"\b"#, in: text) {
      let after = text[match.upperBound...]
      guard let call = after.range(of: #"^\s*\.\s*(info|warning|error)\("#, options: .regularExpression) else {
        // The declaration in `MeconLog` itself; anywhere else a logger may not be kept or passed on.
        if !text[..<match.lowerBound].hasSuffix("static let ") { found.append("\(file): a logger is used without a call") }
        continue
      }
      var index = text.distance(from: text.startIndex, to: call.upperBound)
      let (expressions, complete) = concatenation(code, &index, lineAllowed: lineBuilders.contains(file))
      check(expressions)
      skipSpace(code, &index)
      if !complete || index >= code.count || code[index] != ")" {
        found.append("\(file): a line that is not fixed text")
      }
    }
    if file != "MeconLog.swift", text.contains("MeconLog(") { found.append("\(file): makes its own logger") }
    if lineBuilders.contains(file) {
      for match in matches(#"(\bvar line =|\bline \+=)"#, in: text) {
        var index = text.distance(from: text.startIndex, to: match.upperBound)
        let (expressions, complete) = concatenation(code, &index, lineAllowed: true)
        check(expressions)
        if !complete { found.append("\(file): a line that is not fixed text") }
      }
    }
    // The vetted describers the lines call.
    for match in matches(describers(in: file), in: text) {
      var index = text.distance(from: text.startIndex, to: match.upperBound)
      var depth = 1
      while index < code.count, depth > 0 {
        if code[index] == "\"" {
          check(literal(code, &index))
          continue
        }
        depth += code[index] == "{" ? 1 : code[index] == "}" ? -1 : 0
        index += 1
      }
    }
    return found
  }

  private static func matches(_ pattern: String, in text: String) -> [Range<String.Index>] {
    var ranges: [Range<String.Index>] = []
    var start = text.startIndex
    while let range = text.range(of: pattern, options: .regularExpression, range: start..<text.endIndex) {
      ranges.append(range)
      start = range.upperBound
    }
    return ranges
  }

  /// Blanks `//` comments, leaving string literals as they are.
  private static func withoutComments(_ source: String) -> String {
    source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
      var quoted = false
      var previous: Character = " "
      for index in line.indices {
        let character = line[index]
        if character == "\"", previous != "\\" { quoted.toggle() }
        if !quoted, character == "/", previous == "/" { return line[..<line.index(before: index)] }
        previous = character
      }
      return line
    }.joined(separator: "\n")
  }

  private static func skipSpace(_ code: [Character], _ index: inout Int) {
    while index < code.count, code[index].isWhitespace {
      index += 1
    }
  }

  /// Reads `"…" + line + "…"` from `index`: the interpolations, and whether it was all such terms.
  private static func concatenation(_ code: [Character], _ index: inout Int, lineAllowed: Bool) -> ([String], Bool) {
    var expressions: [String] = []
    while true {
      skipSpace(code, &index)
      if index < code.count, code[index] == "\"" {
        expressions += literal(code, &index)
      } else if lineAllowed, String(code[index..<min(index + 4, code.count)]) == "line" {
        index += 4
      } else {
        return (expressions, false)
      }
      var next = index
      skipSpace(code, &next)
      guard next < code.count, code[next] == "+" else { return (expressions, true) }
      index = next + 1
    }
  }

  /// Reads the string literal at `index`, answering with what it interpolates.
  private static func literal(_ code: [Character], _ index: inout Int) -> [String] {
    var expressions: [String] = []
    index += 1
    while index < code.count, code[index] != "\"" {
      guard code[index] == "\\" else {
        index += 1
        continue
      }
      guard index + 1 < code.count, code[index + 1] == "(" else {
        index += 2
        continue
      }
      index += 2
      let start = index
      var depth = 1
      while index < code.count {
        if code[index] == "\"" {
          _ = literal(code, &index)
          continue
        }
        depth += code[index] == "(" ? 1 : code[index] == ")" ? -1 : 0
        if depth == 0 { break }
        index += 1
      }
      expressions.append(String(code[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines))
      index += 1
    }
    index += 1
    return expressions
  }
}

@Suite("MECON log line guard")
struct MeconLogGuardTests {
  @Test
  func `every MECON log line in the sources holds only allowed values`() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let sources = try MeconLogGuard.sources(under: root)
    let calls = sources.reduce(0) { $0 + $1.source.components(separatedBy: "MeconLog.").count - 1 }
    let found = sources.flatMap { MeconLogGuard.violations(in: $0.source, file: $0.file) }
    // Guards against the scan finding nothing to read, or leaving out a describer: one in the package, one in a
    // file that writes no line itself.
    #expect(sources.count >= 10)
    #expect(calls > 80)
    #expect(sources.contains { $0.file == "Diagnostics.swift" && $0.source.contains("var logDescription") })
    #expect(sources.contains { $0.file == "PushRefresh.swift" })
    #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
  }

  @Test(arguments: [
    #"MeconLog.backend.info("offline lease \(outcome)")"#,
    #"MeconLog.backend.info("failed \(error)")"#,
    #"MeconLog.push.warning("sent \(request) for \(model.name)")"#,
    #"MeconLog.backend.info("code \(body.message)")"#,
    #"MeconLog.backend.info("token \(MeconLog.id(token))")"#,
    #"MeconLog.backend.info("csrf \(MeconDiagnostics.identifier(session.csrfToken) ?? "none")")"#,
    #"MeconLog.backend.info("x " + "\(text)")"#,
    #"MeconLog.backend.info("x" + text)"#,
    #"MeconLog.backend.info(message)"#,
    #"MeconLog.backend.info(String(describing: outcome))"#,
    #"let log = MeconLog.backend"#,
    #"let own = MeconLog(category: "x")"#,
    #"var logName: String { "failed \(error)" }"#,
  ])
  func `the guard refuses`(source: String) {
    #expect(!MeconLogGuard.violations(in: source, file: "Probe.swift").isEmpty)
  }

  @Test(arguments: [
    #"var logDescription: String { "kind=\(kind) message=\(errorBody?.message ?? "none")" }"#,
    #"var logDescription: String { "code=\(errorBody?.code ?? "none")" }"#,
    #"var kind: String { "server \(body)" }"#,
  ])
  func `the guard refuses in the package's describer`(source: String) {
    #expect(!MeconLogGuard.violations(in: source, file: "Diagnostics.swift").isEmpty)
  }

  @Test(arguments: [
    #"MeconLog.backend.info("sign-in requested")"#,
    #"MeconLog.backend.info("write=\(MeconLog.id(write.id)) " + "\(error.logDescription)") // \(outcome)"#,
    #"MeconLog.coverage.info("join \(result.accepted ? "enrolled" : "failed")")"#,
  ])
  func `the guard accepts`(source: String) {
    #expect(MeconLogGuard.violations(in: source, file: "Probe.swift") == [])
  }
}
