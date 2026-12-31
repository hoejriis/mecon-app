import Yams

/// The contract in the words swift-openapi-generator understands. The generator skips a schema it cannot express with only a warning, and
/// the client then does not compile or refuses a value the contract allows. Each rule below says the same with less, never something else:
///
/// 1. **Nullable by `oneOf`** (`oneOf: [X, {type: 'null'}]`). The generator drops the null, so a null would not decode. An inline X becomes
///    `type: [x, 'null']`. A referenced X becomes the plain reference and leaves `required`, which makes it an optional that takes both a null and
///    an absent member. That it must be present is no longer said.
/// 2. **Conditions on an object** (`oneOf` or `anyOf` whose branches only name members, such as "one of these is required"). They constrain values
///    and describe no type; the generator would drop the whole object or add empty types. They go, and the caller has to keep them. A branch that
///    says more, such as a member the object does not have, is an error: beside `oneOf`, `anyOf` or `allOf` the generator drops the object's own
///    `properties`, and it does so without a warning.
/// 3. **`allOf` around one reference**, used for a description beside it. It becomes the reference with that description, so the member has the
///    type itself and not a wrapper around it.
/// 4. **`additionalProperties: false`** goes. The generated decoder refuses a member it does not know, and a newer Backend may add one.
/// 5. **An enum in `openEnums`** becomes a plain string: a newer Backend may answer a value this contract does not have, and the app reads it as
///    unknown. As an enum it would fail the whole answer.
/// 6. **An inline date-time** becomes the reference to `Timestamp`, by rule 1 when it takes a null, so every time has the one type that
///    `openapi-generator-config.yaml` gives `Timestamp`.
/// 7. **A member in `clearable`** becomes the reference to `ClearableText`, a schema this rule adds and a type of our own encodes: in a request its
///    null clears the value, and a generated optional leaves a null out.
public func adapt(_ contract: String, openEnums: [String] = openEnums, clearable: [String] = clearable) throws -> String {
  guard let document = try Yams.compose(yaml: contract) else { throw AdaptationError.empty }
  var adapted = try schema(document, at: [])
  for path in openEnums {
    let steps = path.split(separator: "/").map(String.init)
    guard try change(&adapted, steps[...], { node in
      guard node.mapping?["enum"] != nil else { throw AdaptationError.noEnum(path: path) }
      node.mapping?.remove("enum")
    }) else { throw AdaptationError.noEnum(path: path) }
  }
  for path in clearable {
    let steps = path.split(separator: "/").map(String.init)
    guard try change(&adapted, steps[...], { $0 = Node([(Node("$ref"), Node("#/components/schemas/ClearableText"))]) }) else {
      throw AdaptationError.noMember(path: path)
    }
    _ = try change(&adapted, ["components", "schemas"]) { $0.mapping?["ClearableText"] = Node([(Node("type"), Node("string"))]) }
  }
  return try Yams.serialize(node: adapted, width: -1, allowUnicode: true)
}

/// The enums of rule 5, by their place in the contract.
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

/// The members of rule 7, by their place in the contract.
public let clearable = ["components/schemas/ContactUpdate/properties/label"]

/// Changes the node at `path`; false when the contract has none there.
private func change(_ node: inout Node, _ path: ArraySlice<String>, _ body: (inout Node) throws -> Void) throws -> Bool {
  guard let step = path.first else {
    try body(&node)
    return true
  }
  guard var object = node.mapping, var next = object[step], try change(&next, path.dropFirst(), body) else { return false }
  object[step] = next
  node = .mapping(object)
  return true
}

public enum AdaptationError: Error, Equatable, CustomStringConvertible {
  case empty
  /// The object at this path has members of its own beside a composition that is more than conditions on them.
  case membersBesideComposition(path: String, keyword: String)
  /// The contract has no enum at this path of `openEnums`.
  case noEnum(path: String)
  /// The contract has nothing at this path of `clearable`.
  case noMember(path: String)

  public var description: String {
    switch self {
    case .empty: "the contract is empty"
    case let .noMember(path): "\(path): not in the contract; correct clearable in Adaptation.swift"
    case let .noEnum(path): "\(path): no enum here to open; correct openEnums in Adaptation.swift"
    case let .membersBesideComposition(path, keyword):
      "\(path): `\(keyword)` beside `properties` says more than conditions on those members; the generator would drop the members without a warning"
    }
  }
}

private func schema(_ node: Node, at path: [String]) throws -> Node {
  switch node {
  case let .sequence(items):
    return try Node(items.enumerated().map { try schema($0.element, at: path + [String($0.offset)]) }, items.tag, items.style)
  case let .mapping(members):
    var object = try Node.Mapping(members.map { try ($0.key, schema($0.value, at: path + [$0.key.string ?? "?"])) }, members.tag, members.style)
    try dropConditions(&object, at: path)
    if object["additionalProperties"]?.bool == false { object.remove("additionalProperties") }
    unwrapReference(&object)
    if path != ["components", "schemas", "Timestamp"] { referenceTime(&object) }
    inlineNull(&object)
    optionalReferences(&object)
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
    guard key != "allOf", branches.allSatisfy({ isCondition($0, on: members) }) else {
      throw AdaptationError.membersBesideComposition(path: path.joined(separator: "/"), keyword: key)
    }
    object.remove(key)
  }
}

/// Whether a branch only limits the values of `members`, so that a type loses nothing without it.
private func isCondition(_ branch: Node, on members: Set<String>) -> Bool {
  guard let branch = branch.mapping, branch.keys.allSatisfy({ ["required", "not", "properties"].contains($0.string) }) else { return false }
  let required = branch["required"]?.sequence.map { $0.map { $0.string ?? "" } } ?? []
  let limits = branch["properties"]?.mapping.map(Array.init) ?? []
  return required.allSatisfy(members.contains) && limits.allSatisfy { name, limit in
    members.contains(name.string ?? "") && (limit.mapping?.keys.allSatisfy { ["const", "enum"].contains($0.string) } ?? false)
  }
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

/// Rule 1, by reference: the member's object holds both the member and `required`.
private func optionalReferences(_ object: inout Node.Mapping) {
  guard var properties = object["properties"]?.mapping else { return }
  var optional: Set<String> = []
  for (key, value) in properties {
    guard let name = key.string, var member = value.mapping, let reference = besideNull(member)?["$ref"] else { continue }
    member.remove("oneOf")
    member["$ref"] = reference
    properties[key] = .mapping(member)
    optional.insert(name)
  }
  guard !optional.isEmpty else { return }
  object["properties"] = .mapping(properties)
  guard let required = object["required"]?.sequence else { return }
  let left: [Node] = required.filter { !optional.contains($0.string ?? "") }
  if left.isEmpty { object.remove("required") } else { object["required"] = Node(left) }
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
