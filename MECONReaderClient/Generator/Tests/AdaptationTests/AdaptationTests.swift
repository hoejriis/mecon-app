@testable import Adaptation
import Testing
import Yams

/// Each rule of `adapt` on the smallest contract that needs it, and what it must leave alone.
struct AdaptationTests {
  private func expect(_ contract: String, becomes adapted: String, _ location: SourceLocation = #_sourceLocation) throws {
    let result = try #require(try Yams.compose(yaml: adapt(contract, openEnums: [], clearable: [])), sourceLocation: location)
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
      try adapt("{schemas: {T: {properties: {kind: {type: string}}, \(keyword): \(branches)}}}", openEnums: [], clearable: [])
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
    let result = try adapt("{oneOf: [{type: string}, {type: 'null'}]}", openEnums: [], clearable: [])
    #expect(result.contains("'null'"), "\(result)")
  }

  @Test func `a closed object takes new members, and a map stays a map`() throws {
    try expect("{type: object, additionalProperties: false, properties: {a: {type: object, additionalProperties: false}}}",
               becomes: "{type: object, properties: {a: {type: object}}}")
    try expect("{type: object, additionalProperties: {type: string}}", becomes: "{type: object, additionalProperties: {type: string}}")
  }

  @Test func `only a listed enum becomes a plain string`() throws {
    let result = try adapt("{a: {type: string, enum: [x]}, b: {type: string, enum: [y]}}", openEnums: ["a"], clearable: [])
    #expect(try Yams.compose(yaml: result) == Yams.compose(yaml: "{a: {type: string}, b: {type: string, enum: [y]}}"))
  }

  @Test(arguments: ["gone", "a/deeper", "b"]) func `a listed enum that is not there is an error`(path: String) {
    #expect(throws: AdaptationError.noEnum(path: path)) {
      try adapt("{a: {type: string, enum: [x]}, b: {type: string}}", openEnums: [path], clearable: [])
    }
  }

  @Test func `an inline time becomes the reference to Timestamp`() throws {
    try expect("{type: string, format: date-time, description: When.}", becomes: "{description: When., $ref: '#/components/schemas/Timestamp'}")
    try expect("{required: [a, b], properties: {a: {type: [string, 'null'], format: date-time, description: Or null.}, b: {type: string}}}",
               becomes: "{required: [b], properties: {a: {description: Or null., $ref: '#/components/schemas/Timestamp'}, b: {type: string}}}")
    let timestamp = "{components: {schemas: {Timestamp: {type: string, format: date-time}}}}"
    try expect(timestamp, becomes: timestamp)
  }

  @Test func `a clearable member becomes the reference to ClearableText`() throws {
    let contract = "{components: {schemas: {U: {properties: {label: {type: [string, 'null'], description: Yours.}, n: {type: integer}}}}}}"
    let result = try adapt(contract, openEnums: [], clearable: ["components/schemas/U/properties/label"])
    #expect(try Yams.compose(yaml: result) == Yams.compose(yaml: """
    {components: {schemas: {U: {properties: {label: {$ref: '#/components/schemas/ClearableText'}, n: {type: integer}}}, ClearableText: {type: string}}}}
    """))
    #expect(throws: AdaptationError.noMember(path: "components/schemas/U/properties/gone")) {
      try adapt(contract, openEnums: [], clearable: ["components/schemas/U/properties/gone"])
    }
  }
}
