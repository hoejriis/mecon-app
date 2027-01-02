import Yams

/// The contract in the words swift-openapi-generator understands. The generator skips a schema it cannot express with only a warning, and
/// the client then does not compile or refuses a value the contract allows. Each rule below says the same with less, never something else:
///
/// 1. **Nullable by `oneOf`** (`oneOf: [X, {type: 'null'}]`). The generator drops the null, so a null would not decode. An inline X becomes
///    `type: [x, 'null']`. A referenced X becomes the plain reference, for a member that may also be absent.
/// 2. **Conditions on an object** (`oneOf` or `anyOf` whose branches only name members, such as "one of these is required", or an `allOf` of
///    `if` and `then` that do only that). They constrain values and describe no type; the generator would drop the whole object or add empty types. They go, and the caller has to keep them. A branch that
///    says more, such as a member the object does not have, is an error: beside `oneOf`, `anyOf` or `allOf` the generator drops the object's own
///    `properties`, and it does so without a warning.
/// 3. **`allOf` around one reference**, used for a description beside it. It becomes the reference with that description, so the member has the
///    type itself and not a wrapper around it.
/// 4. **`additionalProperties: false`** and **`unevaluatedProperties: false`** go. The generated decoder refuses a member it does not know, and a newer Backend may add one.
/// 5. **An enum in `openEnums`** becomes a plain string: a newer Backend may answer a value this contract does not have, and the app reads it as
///    unknown. As an enum it would fail the whole answer.
/// 6. **An inline date-time** becomes the reference to `Timestamp`, by rule 1 when it takes a null, so every time has the one type that
///    `openapi-generator-config.yaml` gives `Timestamp`.
/// 7. **A required member that may be null** becomes the reference to `NullableX`, a schema this rule adds, and `nullableTypes` gives it the type
///    `ReaderNullable<X>`. The generator writes an optional for a null and for an absent member alike, so an answer without the member would
///    read as null. The reference stays required, so the decoder refuses that answer. The member's own constraints, such as a pattern or a
///    bound, have no place in that type. The generated types check none, of any member, so the caller has to: such a member is an error until
///    it is checked there and named in `handChecked`. An optional member in `clearable` becomes the reference too: in a request its null
///    clears the value, and an optional alone would leave the null out. The endpoint checks what it is sent, so its constraints are no error.
/// 8. **A `const` without a `type`** gets the type of its value. Without one the generator takes any value at all.
/// 9. **Members beside an `allOf` of references** become one more branch of it. An object has the members of every branch either way, and the
///    generator reads only the branches.
/// 10. **A schema in `onlyRequired`** keeps just those members as required. The app acts on one member of an answer even when the rest is missing.
public func adapt(
  _ contract: String, openEnums: [String] = openEnums, clearable: [String] = clearable, onlyRequired: [String: [String]] = [:],
  handChecked: [String] = []
) throws -> String {
  guard var document = try Yams.compose(yaml: contract) else { throw AdaptationError.empty }
  for (name, members) in onlyRequired {
    guard let required = document["components"]?["schemas"]?[name]?["required"]?.sequence?.compactMap(\.string),
          members.allSatisfy(required.contains)
    else { throw AdaptationError.notRequired(schema: name) }
    document["components"]?["schemas"]?[name]?["required"] = Node(members.map { Node($0) })
  }
  for path in openEnums {
    let steps = path.split(separator: "/").map(String.init)
    guard try openEnum(&document, steps[...]) else { throw AdaptationError.noEnum(path: path) }
  }
  var nullable = NullableMembers(clearable: Set(clearable), handChecked: Set(handChecked))
  var adapted = try schema(document, at: [], &nullable)
  if let path = nullable.clearable.min() { throw AdaptationError.notClearable(path: path) }
  if let path = nullable.handChecked.min() { throw AdaptationError.notConstrained(path: path) }
  try add(nullable.schemas, to: &adapted)
  return try Yams.serialize(node: adapted, width: -1, allowUnicode: true)
}

/// The Swift type of each schema that rule 7 added to an adapted contract, for the generator's `typeOverrides`.
public func nullableTypes(_ adapted: String) throws -> [String: String] {
  let schemas = try Yams.compose(yaml: adapted)?["components"]?["schemas"]?.mapping ?? [:]
  var types: [String: String] = [:]
  for (key, value) in schemas {
    guard let name = key.string, name.hasPrefix(nullablePrefix) else { continue }
    let plain = String(name.dropFirst(nullablePrefix.count))
    types[name] = "ReaderNullable<\(value["$ref"] == nil ? plain : "Components.Schemas." + plain)>"
  }
  return types
}

/// The generator's configuration with the types of rule 7 added to its `typeOverrides`.
public func configuration(_ config: String, for adapted: String) throws -> String {
  guard var root = try Yams.compose(yaml: config)?.mapping else { throw AdaptationError.empty }
  var overrides = root["typeOverrides"]?.mapping ?? [:]
  var schemas = overrides["schemas"]?.mapping ?? [:]
  for (name, type) in try nullableTypes(adapted).sorted(by: { $0.key < $1.key }) {
    schemas[name] = Node(type)
  }
  overrides["schemas"] = .mapping(schemas)
  root["typeOverrides"] = .mapping(overrides)
  return try Yams.serialize(node: .mapping(root))
}

private let nullablePrefix = "Nullable"

/// The optional members of rule 7, by their place in the contract.
public let clearable = ["components/schemas/ContactUpdate/properties/label"]

/// The enums of rule 5 in the coverage ingestion contract. An item's `status` stays closed: what the app does with its record depends on it, so an
/// answer with another one is no acknowledgement and the batch stays queued.
public let coverageOpenEnums = [
  "components/schemas/Error/properties/code",
  "components/schemas/ItemResult/properties/reason"
]

/// The schemas of rule 10 in the coverage ingestion contract. The code of a refusal says that a credential is revoked or consent is withdrawn, which
/// the app must not miss because the body lacks something else.
public let coverageOnlyRequired = ["Error": ["code"]]

/// The enums of rule 5 in the Reader API contract, by their place in it.
public let openEnums = [
  "components/schemas/SendStatus",
  "components/schemas/DeviceWrite/properties/status",
  "components/schemas/Contact/properties/kind",
  "components/schemas/EventEnvelope/properties/kind",
  "components/schemas/LeaseOperation",
  "components/schemas/LeaseKey/properties/algorithm",
  "components/schemas/LeaseKey/properties/status",
  "components/schemas/SendOptions/properties/paths/properties/backend/properties/state",
  "components/schemas/SendOptions/properties/paths/properties/backend/properties/reason",
  "components/schemas/SendOptions/properties/paths/properties/relay/properties/state",
  "components/schemas/SendOptions/properties/paths/properties/relay/properties/reason",
  "components/schemas/SendOptions/properties/paths/properties/direct/properties/state",
  "components/schemas/SendOptions/properties/paths/properties/direct/properties/reason"
]

/// The required members of the Reader API contract that may be null and have constraints of their own, by their place in it.
/// `MECONReaderAPI` checks each in the `init` that reads the answer: `slot` in `DeviceWrite`, `label` in `CoverageSource`.
public let handChecked = [
  "components/schemas/DeviceWrite/properties/slot",
  "components/schemas/CoverageSource/properties/label"
]

/// What rule 7 gathers on its way through the contract.
private struct NullableMembers {
  /// The schemas to add, by name.
  var schemas: [String: Node] = [:]
  /// The members of `clearable` not met yet.
  var clearable: Set<String>
  /// The members of `handChecked` not met yet.
  var handChecked: Set<String>
}

/// Whether there was an enum to open.
private func openEnum(_ node: inout Node, _ path: ArraySlice<String>) throws -> Bool {
  guard var object = node.mapping else { return false }
  if let step = path.first {
    guard var next = object[step], try openEnum(&next, path.dropFirst()) else { return false }
    object[step] = next
  } else {
    guard object["enum"] != nil else { return false }
    object.remove("enum")
  }
  node = .mapping(object)
  return true
}

public enum AdaptationError: Error, Equatable, CustomStringConvertible {
  case empty
  /// The object at this path has members of its own beside a composition that is more than conditions on them.
  case membersBesideComposition(path: String, keyword: String)
  /// The contract has no enum at this path of `openEnums`.
  case noEnum(path: String)
  /// The contract has no member at this path of `clearable` that may be null.
  case notClearable(path: String)
  /// The contract has no such schema, or it does not require the members that rule 10 keeps.
  case notRequired(schema: String)
  /// Rule 7 has no type for this required member that may be null.
  case nullable(member: String)
  /// Rule 7 would drop these keywords of the member at this path, and `handChecked` does not name it.
  case constrained(path: String, keywords: [String])
  /// The contract has no member at this path of `handChecked` whose constraints rule 7 drops.
  case notConstrained(path: String)

  public var description: String {
    switch self {
    case .empty: "the contract is empty"
    case let .notClearable(path): "\(path): no member here that may be null; correct clearable in Adaptation.swift"
    case let .nullable(member): "\(member): required, may be null, and neither a reference nor a plain string, integer, number or boolean"
    case let .constrained(path, keywords):
      "\(path): required, may be null, and its \(keywords.joined(separator: ", ")) would be lost; check it in MECONReaderAPI, then name it in handChecked in Adaptation.swift"
    case let .notConstrained(path): "\(path): no constraints of a required member that may be null are lost here; correct handChecked in Adaptation.swift"
    case let .notRequired(schema): "components/schemas/\(schema): not there, or a member to keep is not required; correct coverageOnlyRequired in Adaptation.swift"
    case let .noEnum(path): "\(path): no enum here to open; correct openEnums in Adaptation.swift"
    case let .membersBesideComposition(path, keyword):
      "\(path): `\(keyword)` beside `properties` says more than conditions on those members; the generator would drop the members without a warning"
    }
  }
}

private func schema(_ node: Node, at path: [String], _ nullable: inout NullableMembers) throws -> Node {
  switch node {
  case let .sequence(items):
    return try Node(items.enumerated().map { try schema($0.element, at: path + [String($0.offset)], &nullable) }, items.tag, items.style)
  case let .mapping(members):
    var object = try Node.Mapping(members.map { try ($0.key, schema($0.value, at: path + [$0.key.string ?? "?"], &nullable)) }, members.tag, members.style)
    joinBranches(&object)
    try dropConditions(&object, at: path)
    for key in ["additionalProperties", "unevaluatedProperties"] where object[key]?.bool == false {
      object.remove(key)
    }
    typeConstant(&object)
    unwrapReference(&object)
    if path != ["components", "schemas", "Timestamp"] { referenceTime(&object) }
    inlineNull(&object)
    try nullableMembers(&object, at: path, &nullable)
    return .mapping(object)
  default:
    return node
  }
}

/// Rule 2.
private func dropConditions(_ object: inout Node.Mapping, at path: [String]) throws {
  guard let properties = object["properties"]?.mapping else { return }
  let members = Set(properties.keys.compactMap(\.string))
  for key in ["oneOf", "anyOf", "allOf"] {
    guard let branches = object[key]?.sequence else { continue }
    guard branches.allSatisfy({ key == "allOf" ? isImplication($0, on: members) : isCondition($0, on: members) }) else {
      throw AdaptationError.membersBesideComposition(path: path.joined(separator: "/"), keyword: key)
    }
    object.remove(key)
  }
}

/// Whether an `allOf` branch is an `if` and a `then` that only limit the values of `members`.
private func isImplication(_ branch: Node, on members: Set<String>) -> Bool {
  guard let branch = branch.mapping, Set(branch.keys.compactMap(\.string)) == ["if", "then"] else { return false }
  return branch.values.allSatisfy { isCondition($0, on: members) }
}

/// Whether a branch only limits the values of `members`, so that a type loses nothing without it.
private func isCondition(_ branch: Node, on members: Set<String>) -> Bool {
  guard let branch = branch.mapping, branch.keys.allSatisfy({ ["required", "not", "properties", "oneOf"].contains($0.string) }) else { return false }
  guard branch["oneOf"]?.sequence?.allSatisfy({ isCondition($0, on: members) }) ?? true else { return false }
  let required = branch["required"]?.sequence.map { $0.map { $0.string ?? "" } } ?? []
  let limits = branch["properties"]?.mapping.map(Array.init) ?? []
  return required.allSatisfy(members.contains) && limits.allSatisfy { name, limit in
    members.contains(name.string ?? "") && isLimit(limit)
  }
}

/// Whether a member's schema in a condition only limits its value. Beside a `const`, a `type` is the one of rule 8.
private func isLimit(_ member: Node) -> Bool {
  guard let keys = member.mapping?.keys.compactMap(\.string) else { return false }
  return keys.allSatisfy { ["const", "enum", "minItems", "maxItems"].contains($0) || ($0 == "type" && keys.contains("const")) }
}

/// Rule 8.
private func typeConstant(_ object: inout Node.Mapping) {
  guard let value = object["const"], object["type"] == nil else { return }
  if value.bool != nil {
    object["type"] = Node("boolean")
  } else if value.scalar != nil, value.int == nil, value.float == nil {
    object["type"] = Node("string")
  }
}

/// Rule 9.
private func joinBranches(_ object: inout Node.Mapping) {
  guard let branches = object["allOf"]?.sequence, object["properties"] != nil,
        branches.allSatisfy({ $0.mapping?["$ref"] != nil })
  else { return }
  var own: Node.Mapping = [Node("type"): Node("object")]
  for key in ["type", "required", "properties"] {
    if let value = object[key] { own[key] = value }
    object.remove(key)
  }
  object["allOf"] = Node(Array(branches) + [.mapping(own)])
}

/// Rule 3.
private func unwrapReference(_ object: inout Node.Mapping) {
  guard let parts = object["allOf"]?.sequence, parts.count == 1, let reference = parts.first?.mapping?["$ref"],
        object.keys.allSatisfy({ ["allOf", "description"].contains($0.string) })
  else { return }
  object.remove("allOf")
  object["$ref"] = reference
}

/// Rule 6.
private func referenceTime(_ object: inout Node.Mapping) {
  guard object["format"]?.string == "date-time", let type = object["type"] else { return }
  object.remove("type")
  object.remove("format")
  let time = Node([(Node("$ref"), Node("#/components/schemas/Timestamp"))])
  if type.string == "string" {
    object["$ref"] = time.mapping?["$ref"]
  } else {
    object["oneOf"] = Node([time, Node([(Node("type"), Node("null", Tag(.str), .singleQuoted))])])
  }
}

/// The one schema beside a null in a `oneOf`.
private func besideNull(_ object: Node.Mapping) -> Node.Mapping? {
  guard let branches = object["oneOf"]?.sequence, branches.count == 2 else { return nil }
  let others = branches.filter { $0.mapping?["type"]?.string != "null" }
  return others.count == 1 ? others.first?.mapping : nil
}

/// Rule 1, inline.
private func inlineNull(_ object: inout Node.Mapping) {
  guard let other = besideNull(object), let type = other["type"]?.string else { return }
  object.remove("oneOf")
  for member in other {
    object[member.key] = member.value
  }
  object["type"] = Node([Node(type), Node("null", Tag(.str), .singleQuoted)])
}

/// Rule 1 by reference, and rule 7: the member's object holds both the member and `required`.
private func nullableMembers(_ object: inout Node.Mapping, at path: [String], _ nullable: inout NullableMembers) throws {
  guard var properties = object["properties"]?.mapping else { return }
  let required = Set(object["required"]?.sequence?.compactMap(\.string) ?? [])
  for (key, value) in properties {
    guard let name = key.string, var member = value.mapping else { continue }
    let mayBeNull = besideNull(member) != nil || member["type"]?.sequence?.contains { $0.string == "null" } == true
    let isNullable = mayBeNull && (nullable.clearable.remove((path + ["properties", name]).joined(separator: "/")) != nil || required.contains(name))
    let plain: Node.Mapping
    if let reference = besideNull(member)?["$ref"] {
      plain = [Node("$ref"): reference]
    } else if isNullable, let types = member["type"]?.sequence?.compactMap(\.string), types.contains("null") {
      guard types.count == 2, member["enum"] == nil, let type = types.first(where: { $0 != "null" }), swiftTypes[type] != nil else {
        throw AdaptationError.nullable(member: (path + [name]).joined(separator: "/"))
      }
      plain = [Node("type"): Node(type)]
    } else {
      continue
    }
    if isNullable {
      if required.contains(name) {
        // Beside the null, a reference may have keywords of its own.
        let keywords = member.keys.map(\.string) + (besideNull(member)?.keys.map(\.string) ?? [])
        let lost = keywords.compactMap(\.self).filter { !["type", "oneOf", "description", "$ref"].contains($0) }
        let place = (path + ["properties", name]).joined(separator: "/")
        guard lost.isEmpty || nullable.handChecked.remove(place) != nil else {
          throw AdaptationError.constrained(path: place, keywords: lost.sorted())
        }
      }
      let target = plain["$ref"]?.string?.split(separator: "/").last.map(String.init) ?? swiftTypes[plain["type"]?.string ?? ""] ?? ""
      nullable.schemas[nullablePrefix + target] = .mapping(plain)
      member = member.filter { $0.key.string == "description" }.reduce(into: [:]) { $0[$1.key] = $1.value }
      member["$ref"] = Node("#/components/schemas/" + nullablePrefix + target)
    } else {
      member.remove("oneOf")
      member["$ref"] = plain["$ref"]
    }
    properties[key] = .mapping(member)
  }
  object["properties"] = .mapping(properties)
}

private let swiftTypes = ["string": "String", "integer": "Int", "number": "Double", "boolean": "Bool"]

/// Adds the schemas of rule 7.
private func add(_ nullable: [String: Node], to contract: inout Node) throws {
  guard !nullable.isEmpty, var root = contract.mapping else { return }
  var components = root["components"]?.mapping ?? [:]
  var schemas = components["schemas"]?.mapping ?? [:]
  for (name, schema) in nullable.sorted(by: { $0.key < $1.key }) {
    guard schemas[name] == nil else { throw AdaptationError.nullable(member: "components/schemas/" + name) }
    schemas[name] = schema
  }
  components["schemas"] = .mapping(schemas)
  root["components"] = .mapping(components)
  contract = .mapping(root)
}

private extension Node.Mapping {
  subscript(_ key: String) -> Node? {
    get { self[Node(key)] }
    set { self[Node(key)] = newValue }
  }

  mutating func remove(_ key: String) {
    self[Node(key)] = nil
  }
}
