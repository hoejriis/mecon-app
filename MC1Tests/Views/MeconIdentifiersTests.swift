import Foundation
@testable import MC1
import Testing

/// Holds the views' sources against `MeconIdentifiers` and `MeconState`. The sources are read,
/// not the view tree: there is no view-inspection harness, and most screens need a signed-in
/// account or a camera to show all their states. A use is written `.meconIdentifier(.caseName`.
@Suite("MECON accessibility identifiers")
struct MeconIdentifiersTests {
  /// Every MECON view file and the screens whose identifiers it carries.
  private static let views: [String: Set<MeconIdentifiers.Screen>] = [
    "Chats/Backend/BackendChatRow.swift": [.chats],
    "Chats/Backend/BackendChatView.swift": [.chat],
    "Chats/Backend/BackendComposer.swift": [.composer],
    "Chats/Backend/BackendOfflineViews.swift": [.offlineShell, .offlineChat, .offlineComposer],
    // An upstream file, listed for its MECON Backend section.
    "Chats/ConversationListContent.swift": [.chats],
    "Settings/CoverageView.swift": [.coverage, .coverageConsent],
    "Settings/InvitationScannerView.swift": [.scanner],
    "Settings/MeconAboutRows.swift": [.about],
    "Settings/MeconBackendChannelsView.swift": [.channels],
    "Settings/MeconBackendContactsView.swift": [.contacts, .contact],
    "Settings/MeconBackendOffersSection.swift": [.offers],
    "Settings/MeconBackendView.swift": [.backend],
    "Settings/MeconBackendWriteRow.swift": [.writes],
    "Settings/MeconBuildIdentityLine.swift": [.settings],
    "Settings/MeconConversationView.swift": [.conversation, .history],
    "Settings/MeconLicenseView.swift": [.about],
    "Settings/ReceptionCaptureView.swift": [.capture],
  ]

  /// Upstream components that MECON screens show. They may carry MECON identifiers, which
  /// then count; none does today.
  private static let sharedComponents: Set<String> = [
    "Chats/Components/ChatShareMenu.swift",
    "Chats/ScanChannelQRView.swift",
    "Chats/UnreadBadges.swift",
    "Components/ConversationTimestamp.swift",
  ]

  /// The files that set a value, and for which states. A new one is added here with the
  /// reason in `MeconState`: the screen shows no text for it.
  private static let values: [String: Set<MeconState>] = [
    "Chats/Backend/BackendOfflineViews.swift": [.shellUnlocking],
    "Settings/MeconBackendContactsView.swift": [.favourite],
  ]

  // MARK: - The sources

  @Test
  func `every identifier is used once, on a listed screen's view`() throws {
    var used: [String] = []
    for path in Set(Self.views.keys).union(Self.sharedComponents) {
      let source = try Self.source(path)
      let scan = Self.scan(source)
      used += scan.identifiers
      #expect(scan.unreadable == [], "\(path): write the case at the call, .meconIdentifier(.caseName)")
      let found = Set(MeconIdentifiers.allCases.filter { scan.identifiers.contains("\($0)") }.compactMap(Self.screen))
      #expect(found == Self.views[path, default: []], "\(path)")
      if Self.views[path] != nil {
        let code = Self.code(source)
        #expect(!code.contains(".accessibilityIdentifier("), "\(path) bypasses MeconIdentifiers")
        #expect(!code.contains(".accessibilityValue("), "\(path) bypasses MeconState")
      }
    }
    let cases = MeconIdentifiers.allCases.map { "\($0)" }
    #expect(Set(cases).subtracting(used).sorted() == [], "unused")
    #expect(used.count == Set(used).count, "used twice: \(Dictionary(grouping: used) { $0 }.filter { $1.count > 1 }.keys)")
    #expect(used.count == cases.count)
  }

  @Test
  func `no MECON view file is without identifiers`() throws {
    let named: Set = [
      "ConversationListContent.swift", "CoverageView.swift", "InvitationScannerView.swift", "ReceptionCaptureView.swift",
    ]
    let files = try Set(Self.filesOnDisk().filter { path in
      let name = (path as NSString).lastPathComponent
      return name.hasPrefix("Mecon") || named.contains(name) || path.hasPrefix("Chats/Backend/")
    })
    #expect(files == Set(Self.views.keys))
    let without = try files.filter { try Self.scan(Self.source($0)).identifiers.isEmpty }
    #expect(without.sorted() == [])
  }

  @Test
  func `no other view file uses a MECON identifier or value`() throws {
    let sources = try Dictionary(uniqueKeysWithValues: Self.filesOnDisk().map { try ($0, Self.source($0)) })
    #expect(sources.count > Self.views.count)
    #expect(Self.strays(in: sources) == [])
  }

  @Test
  func `identifiers read mecon, screen, element, and every screen is listed`() {
    for identifier in MeconIdentifiers.allCases {
      let parts = identifier.rawValue.split(separator: ".")
      #expect(parts.count == 3 && parts.first == "mecon", "\(identifier.rawValue)")
      #expect(Self.screen(identifier) != nil, "\(identifier.rawValue)")
    }
    let listed = Self.views.values.reduce(into: Set<MeconIdentifiers.Screen>()) { $0.formUnion($1) }
    #expect(listed == Set(MeconIdentifiers.Screen.allCases))
    #expect(MeconIdentifiers.channelsLeave.id(item: "a") == "mecon.channels.leave.a")
  }

  // MARK: - The scanner, against bad sources

  @Test
  func `a use in a comment or a string is no use`() {
    let source = #"""
    /* .meconIdentifier(.chatsRow)
       /* nested */ .meconIdentifier(.chatsOffline) */
    Text(title) // .meconIdentifier(.chatsRow)
    let help = ".meconIdentifier(.chatsRow) \(name(".meconIdentifier(.chatsOffline)"))"
    let raw = #"a " .meconIdentifier(.chatsRow)"#
    let long = """
      .meconIdentifier(.chatsRow)
      """
    Text(title).meconIdentifier(.captureToggle) /* trailing */
    """#
    #expect(Self.scan(source).identifiers == ["captureToggle"])
    #expect(Self.scan(source).unreadable == [])
  }

  @Test
  func `a use outside the listed files is found, whatever the file is called`() {
    let sources = [
      "Components/Row.swift": #"Text(x).accessibilityIdentifier("mecon.chats.row")"#,
      "New/Card.swift": "Text(x).meconIdentifier(.chatsRow)",
      "New/Badge.swift": "Text(x).meconValue(.favourite)",
      "New/Old.swift": #"Text(x).accessibilityIdentifier("mecon-backend-row-\(id)")"#,
      "Other/Plain.swift": #"Text(x).accessibilityIdentifier("row") // .meconIdentifier(.chatsRow)"#,
      "Chats/Backend/BackendChatRow.swift": "Text(x).meconIdentifier(.chatsRow)",
    ]
    #expect(Self.strays(in: sources) == ["Components/Row.swift", "New/Badge.swift", "New/Card.swift", "New/Old.swift"])
  }

  @Test
  func `a qualified case is read, and a variable is reported as one`() {
    let qualified = Self.scan("a.meconIdentifier(MeconIdentifiers.chatsRow, item: id)")
    #expect(qualified.identifiers == ["chatsRow"])
    #expect(qualified.unreadable == [])
    let variable = Self.scan("a.meconIdentifier(id)\nb.meconIdentifier(flag ? .chatsRow : .chatsOffline)")
    #expect(variable.identifiers == [])
    #expect(variable.unreadable == ["id", "flag ? .chatsRow : .chatsOffline"])
  }

  // MARK: - Values

  @Test
  func `a value is set only for the listed states`() throws {
    for path in Set(Self.views.keys).union(Self.sharedComponents) {
      let code = try Self.code(Self.source(path))
      let mentioned = code.matches(of: /[\s(,]\.(\w+)/).map { String($0.1) }
      let states = Set(MeconState.allCases.filter { mentioned.contains("\($0)") })
      #expect(states == Self.values[path, default: []], "\(path)")
      #expect(code.contains(".meconValue(") == (Self.values[path] != nil), "\(path)")
    }
  }

  /// A heuristic on the source: the view expression a `.meconValue` is attached to must not
  /// name the string its value reads. It cannot see text inside a child view or a helper's
  /// argument, another string with the same words, or what VoiceOver merges at run time.
  @Test
  func `no element with a value shows the same phrase`() throws {
    for (path, states) in Self.values {
      let elements = try Self.elementsWithValue(in: Self.code(Self.source(path)))
      #expect(!elements.isEmpty, "\(path)")
      for element in elements {
        for state in states {
          #expect(!element.contains(Self.shownAs(state)), "\(path) shows \(state) and sets it as a value:\n\(element)")
        }
      }
    }
  }

  /// `L10n` falls back to the English text when a key is missing, so the table is asked.
  @Test
  func `every state reads from the strings table, not as its raw name`() {
    for state in MeconState.allCases {
      let (table, key) = Self.tableEntry(state)
      let missing = "missing"
      let entry = Bundle.main.localizedString(forKey: key, value: missing, table: table)
      #expect(entry != missing, "\(table).strings has no \(key)")
      #expect(state.text == entry, "\(state.rawValue)")
      let raw = state.rawValue
      #expect(![raw, String(raw.split(separator: ".").last ?? ""), "\(state)"].contains(state.text), "\(raw)")
    }
  }

  private static func tableEntry(_ state: MeconState) -> (table: String, key: String) {
    switch state {
    case .favourite: ("Settings", "mecon_backend.contacts.favourite")
    case .shellUnlocking: ("Chats", "chats.backend.a11y.unlocking")
    }
  }

  private static func shownAs(_ state: MeconState) -> Regex<Substring> {
    switch state {
    case .favourite: /(?:Strings|Contacts)\.favourite\b/
    case .shellUnlocking: /A11y\.unlocking\b/
    }
  }

  /// For each `.meconValue(` line, the lines from the start of its view expression to it.
  private static func elementsWithValue(in code: String) -> [String] {
    let lines = code.split(separator: "\n").map(String.init).filter { !$0.allSatisfy(\.isWhitespace) }
    func indent(_ line: String) -> Int {
      line.prefix { $0 == " " }.count
    }
    func continues(_ line: String) -> Bool {
      line.drop { $0 == " " }.first.map { ".})".contains($0) } == true
    }
    return lines.indices.filter { lines[$0].contains(".meconValue(") }.map { use in
      var start = use
      var depth = indent(lines[use])
      while start > 0, continues(lines[start]) || indent(lines[start]) > depth {
        start -= 1
        if continues(lines[start]) { depth = min(depth, indent(lines[start])) }
      }
      return lines[start...use].joined(separator: "\n")
    }
  }

  // MARK: - Reading

  private static let viewsDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent() // Views
    .deletingLastPathComponent() // MC1Tests
    .deletingLastPathComponent()
    .appendingPathComponent("MC1/Views")

  private static func filesOnDisk() throws -> [String] {
    try FileManager.default.subpathsOfDirectory(atPath: viewsDirectory.path).filter { $0.hasSuffix(".swift") }
  }

  private static func source(_ path: String) throws -> String {
    try String(contentsOf: viewsDirectory.appendingPathComponent(path), encoding: .utf8)
  }

  private static func scan(_ source: String) -> (identifiers: [String], unreadable: [String]) {
    var identifiers: [String] = []
    var unreadable: [String] = []
    for match in code(source).matches(of: /\.meconIdentifier\(\s*(?:(?:MeconIdentifiers)?\.(\w+)|([^,)\n]*))/) {
      if let name = match.1 { identifiers.append(String(name)) } else { unreadable.append(String(match.2 ?? "")) }
    }
    return (identifiers, unreadable)
  }

  /// The files outside the lists that use a MECON identifier or value.
  private static func strays(in sources: [String: String]) -> [String] {
    sources.filter { path, source in
      guard views[path] == nil, !sharedComponents.contains(path) else { return false }
      let code = code(source)
      return code.contains(".meconIdentifier(") || code.contains(".meconValue(") || code.contains("MeconIdentifiers")
        || self.code(source, keepingStrings: true).contains(/\.accessibility(Identifier|Value)\(\s*"mecon[.\-]/)
    }.keys.sorted()
  }

  /// The source without its comments and, unless kept, its string literals.
  private static func code(_ source: String, keepingStrings: Bool = false) -> String {
    let text = Array(source)
    var out = ""
    var index = 0

    func starts(_ token: String, at position: Int? = nil) -> Bool {
      let position = position ?? index
      return position + token.count <= text.count && String(text[position..<position + token.count]) == token
    }

    // Past a string literal that opens here with `hashes` pound signs.
    func skipString(hashes: Int) {
      let quote = starts("\"\"\"") ? "\"\"\"" : "\""
      let pounds = String(repeating: "#", count: hashes)
      index += quote.count
      while index < text.count, !starts(quote + pounds) {
        if starts("\\" + pounds + "(") {
          index += hashes + 2
          skipInterpolation()
        } else if starts("\\" + pounds) {
          index += hashes + 2
        } else {
          index += 1
        }
      }
      index += quote.count + hashes
    }

    // Past the closing parenthesis of an interpolation, over any strings inside it.
    func skipInterpolation() {
      var depth = 1
      while index < text.count, depth > 0 {
        let hashes = text[index...].prefix { $0 == "#" }.count
        if starts("\"", at: index + hashes) {
          index += hashes
          skipString(hashes: hashes)
        } else {
          depth += text[index] == "(" ? 1 : text[index] == ")" ? -1 : 0
          index += 1
        }
      }
    }

    while index < text.count {
      let hashes = text[index] == "#" ? text[index...].prefix { $0 == "#" }.count : 0
      if starts("//") {
        while index < text.count, text[index] != "\n" {
          index += 1
        }
      } else if starts("/*") {
        var depth = 0
        repeat {
          if starts("/*") {
            depth += 1
            index += 2
          } else if starts("*/") {
            depth -= 1
            index += 2
          } else {
            if text[index] == "\n" { out.append("\n") }
            index += 1
          }
        } while depth > 0 && index < text.count
      } else if starts("\"", at: index + hashes) {
        let start = index
        index += hashes
        skipString(hashes: hashes)
        if keepingStrings { out += String(text[start..<min(index, text.count)]) }
      } else {
        out.append(text[index])
        index += 1
      }
    }
    return out
  }

  private static func screen(_ identifier: MeconIdentifiers) -> MeconIdentifiers.Screen? {
    let parts = identifier.rawValue.split(separator: ".")
    return parts.count > 1 ? MeconIdentifiers.Screen(rawValue: String(parts[1])) : nil
  }
}
