@testable import Adaptation
import Testing
import Yams

/// Each rule of `adapt` on the smallest contract that needs it, and what it must leave alone.
struct AdaptationTests {
  private func expect(_ contract: String, becomes adapted: String, _ location: SourceLocation = #_sourceLocation) throws {
    let result = try #require(try Yams.compose(yaml: adapt(contract)), sourceLocation: location)
    let wanted = try #require(try Yams.compose(yaml: adapted), sourceLocation: location)
    #expect(result == wanted, sourceLocation: location)
  }

  @Test func `a null beside a reference makes the member optional`() throws {
    try expect("""
    type: object
    required: [id, note]
    properties:
      id: {type: string}
      note:
        description: Null when there is none.
        oneOf: [{$ref: '#/Note'}, {type: 'null'}]
    """, becomes: """
    type: object
    required: [id]
    properties:
      id: {type: string}
      note: {description: Null when there is none., $ref: '#/Note'}
    """)
  }

  @Test func `the null may come first, and an empty required list goes`() throws {
    try expect("{required: [a], properties: {a: {oneOf: [{type: 'null'}, {$ref: '#/A'}]}}}", becomes: "{properties: {a: {$ref: '#/A'}}}")
  }

  @Test func `a null beside an inline type becomes a type with null, still required`() throws {
    try expect("{required: [h], properties: {h: {oneOf: [{type: string, pattern: '^a$'}, {type: 'null'}]}}}",
               becomes: "{required: [h], properties: {h: {type: [string, 'null'], pattern: '^a$'}}}")
  }

  @Test func `conditions on an object's members go`() throws {
    try expect("""
    type: object
    properties: {a: {type: string}, b: {type: string}}
    anyOf: [{required: [a]}, {required: [b]}]
    """, becomes: "{type: object, properties: {a: {type: string}, b: {type: string}}}")
    try expect("""
    properties: {t: {type: string}, m: {type: string}}
    oneOf: [{properties: {t: {const: m}}, required: [m], not: {required: [c]}}]
    """, becomes: "{properties: {t: {type: string}, m: {type: string}}}")
  }

  /// The generator would drop `kind` from each of these without a warning.
  @Test(arguments: [
    ("oneOf", "[{properties: {text: {type: string}}, required: [text]}, {properties: {blob: {type: string}}}]"),
    ("anyOf", "[{required: [kind]}, {required: [text]}]"),
    ("oneOf", "[{required: [kind]}, {$ref: '#/B'}]"),
    ("oneOf", "[{type: object, properties: {kind: {const: a}}}]"),
    ("anyOf", "[{properties: {kind: {properties: {deeper: {type: string}}}}}]"),
    ("allOf", "[{type: object, properties: {text: {type: string}}}]")
  ]) func `a composition that says more than conditions on the members is an error`(keyword: String, branches: String) {
    #expect(throws: AdaptationError.membersBesideComposition(path: "schemas/T", keyword: keyword)) {
      try adapt("{schemas: {T: {properties: {kind: {type: string}}, \(keyword): \(branches)}}}")
    }
  }

  @Test func `a reference wrapped for its description is the reference`() throws {
    try expect("{description: Which one., allOf: [{$ref: '#/Id'}]}", becomes: "{description: Which one., $ref: '#/Id'}")
  }

  @Test(arguments: [
    "{oneOf: [{$ref: '#/A'}, {$ref: '#/B'}]}",
    "{required: [x], properties: {x: {oneOf: [{$ref: '#/A'}, {$ref: '#/B'}, {type: 'null'}]}}}",
    "{oneOf: [{type: object, required: [k]}, {type: object, required: [l]}]}",
    "{allOf: [{$ref: '#/Meta'}, {type: object, required: [items]}]}",
    "{type: [string, 'null']}",
    "{required: [oneOf], properties: {oneOf: {type: string}, allOf: {type: string}}}"
  ]) func `anything else stays as it is`(schema: String) throws {
    try expect(schema, becomes: schema)
  }

  @Test func `the null stays a word, not YAML's null`() throws {
    let result = try adapt("{oneOf: [{type: string}, {type: 'null'}]}")
    #expect(result.contains("'null'"), "\(result)")
  }
}
