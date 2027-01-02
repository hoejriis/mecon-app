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

  @Test func `a null beside a reference makes an optional member the reference`() throws {
    try expect("""
    type: object
    required: [id]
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

  @Test func `implications that only limit the members go, and the members stay`() throws {
    try expect("""
    type: object
    properties: {kind: {type: string}, heard: {type: array}, node: {type: object}, none: {type: boolean}}
    allOf:
      - {if: {properties: {kind: {const: rx}}}, then: {required: [heard], properties: {heard: {minItems: 1, maxItems: 1}}}}
      - {if: {properties: {kind: {const: disc}}}, then: {oneOf: [{required: [node]}, {required: [none]}]}}
      - {if: {properties: {kind: {const: defer}}}, then: {not: {anyOf: [{required: [heard]}]}}}
    """, becomes: """
    type: object
    properties: {kind: {type: string}, heard: {type: array}, node: {type: object}, none: {type: boolean}}
    """)
  }

  @Test(arguments: [
    "{if: {properties: {a: {const: 1}}}, then: {required: [b]}}",
    "{if: {properties: {a: {const: 1}}}, then: {properties: {a: {format: date}}}}",
    "{if: {properties: {a: {const: 1}}}, then: {oneOf: [{required: [b]}]}}",
    "{if: {required: [a]}, then: {}, else: {required: [a]}}",
    "{type: object, properties: {b: {type: string}}}"
  ]) func `an allOf branch that says more than a limit is an error`(branch: String) {
    #expect(throws: AdaptationError.membersBesideComposition(path: "", keyword: "allOf")) {
      try adapt("{type: object, properties: {a: {type: integer}}, allOf: [\(branch)]}", openEnums: [], clearable: [])
    }
  }

  @Test func `members beside an allOf of references become a branch of it`() throws {
    try expect("{description: D., allOf: [{$ref: '#/A'}], required: [b], properties: {b: {type: string}}, unevaluatedProperties: false}",
               becomes: "{description: D., allOf: [{$ref: '#/A'}, {type: object, required: [b], properties: {b: {type: string}}}]}")
  }

  @Test func `a closed object is open, so a reference around which it was closed is the reference`() throws {
    try expect("{description: D., allOf: [{$ref: '#/A'}], unevaluatedProperties: false}", becomes: "{description: D., $ref: '#/A'}")
  }

  @Test func `a schema keeps only the members it must have as required`() throws {
    let contract = "{components: {schemas: {E: {required: [a, b], properties: {a: {type: string}, b: {type: string}}}, F: {required: [a, b]}}}}"
    #expect(try Yams.compose(yaml: adapt(contract, openEnums: [], clearable: [], onlyRequired: ["E": ["a"]])) == Yams.compose(yaml:
      "{components: {schemas: {E: {required: [a], properties: {a: {type: string}, b: {type: string}}}, F: {required: [a, b]}}}}"))
    for (name, member) in [("G", "a"), ("E", "c")] {
      #expect(throws: AdaptationError.notRequired(schema: name)) {
        try adapt(contract, openEnums: [], clearable: [], onlyRequired: [name: [member]])
      }
    }
  }

  @Test func `a constant without a type gets the type of its value`() throws {
    try expect("{a: {const: true}, b: {const: word}, c: {type: string, const: 'true'}, d: {const: 1}}",
               becomes: "{a: {const: true, type: boolean}, b: {const: word, type: string}, c: {type: string, const: 'true'}, d: {const: 1}}")
  }

  @Test func `a null beside an inline type becomes a type with null`() throws {
    try expect("{properties: {h: {oneOf: [{type: string, pattern: '^a$'}, {type: 'null'}]}}}",
               becomes: "{properties: {h: {type: [string, 'null'], pattern: '^a$'}}}")
  }

  @Test func `a required member that may be null stays required, with a type of its own`() throws {
    let contract = """
    components:
      schemas:
        A: {type: object}
        T:
          type: object
          required: [first, last, text, count, at]
          properties:
            first: {description: Or null., oneOf: [{type: 'null'}, {$ref: '#/components/schemas/A'}]}
            last: {oneOf: [{$ref: '#/components/schemas/A'}, {type: 'null'}]}
            text: {type: [string, 'null'], description: Or null.}
            count: {oneOf: [{type: integer}, {type: 'null'}]}
            at: {type: [string, 'null'], format: date-time}
            free: {type: [string, 'null']}
    """
    try expect(contract, becomes: """
    components:
      schemas:
        A: {type: object}
        T:
          type: object
          required: [first, last, text, count, at]
          properties:
            first: {description: Or null., $ref: '#/components/schemas/NullableA'}
            last: {$ref: '#/components/schemas/NullableA'}
            text: {description: Or null., $ref: '#/components/schemas/NullableString'}
            count: {$ref: '#/components/schemas/NullableInt'}
            at: {$ref: '#/components/schemas/NullableTimestamp'}
            free: {type: [string, 'null']}
        NullableA: {$ref: '#/components/schemas/A'}
        NullableInt: {type: integer}
        NullableString: {type: string}
        NullableTimestamp: {$ref: '#/components/schemas/Timestamp'}
    """)
    let config = try configuration("{generate: [types], typeOverrides: {schemas: {Timestamp: Own}}}", for: adapt(contract, openEnums: [], clearable: []))
    #expect(try Yams.compose(yaml: config) == Yams.compose(yaml: """
    generate: [types]
    typeOverrides:
      schemas:
        Timestamp: Own
        NullableA: ReaderNullable<Components.Schemas.A>
        NullableInt: ReaderNullable<Int>
        NullableString: ReaderNullable<String>
        NullableTimestamp: ReaderNullable<Components.Schemas.Timestamp>
    """))
  }

  @Test func `an optional member in clearable may be sent as null`() throws {
    let contract = "{components: {schemas: {U: {properties: {label: {type: [string, 'null'], description: Yours.}, n: {type: [integer, 'null']}}}}}}"
    let result = try adapt(contract, openEnums: [], clearable: ["components/schemas/U/properties/label"])
    #expect(try Yams.compose(yaml: result) == Yams.compose(yaml: """
    components:
      schemas:
        U:
          properties:
            label: {description: Yours., $ref: '#/components/schemas/NullableString'}
            n: {type: [integer, 'null']}
        NullableString: {type: string}
    """))
  }

  /// The endpoint checks what it is sent. A required member is read from an answer as well, so being in `clearable` does not spare it.
  @Test func `a constraint is an error for a required member in clearable, not for an optional one`() throws {
    let member = "properties: {label: {type: [string, 'null'], maxLength: 5}}", path = "T/properties/label"
    let adapted = try adapt("{components: {schemas: {}}, T: {\(member)}}", openEnums: [], clearable: [path])
    #expect(try nullableTypes(adapted) == ["NullableString": "ReaderNullable<String>"])
    #expect(throws: AdaptationError.constrained(path: path, keywords: ["maxLength"])) {
      try adapt("{components: {schemas: {}}, T: {required: [label], \(member)}}", openEnums: [], clearable: [path])
    }
  }

  @Test(arguments: ["gone", "plain"]) func `a member in clearable that is not there or takes no null is an error`(name: String) {
    let path = "components/schemas/U/properties/" + name
    #expect(throws: AdaptationError.notClearable(path: path)) {
      try adapt("{components: {schemas: {U: {properties: {plain: {type: string}}}}}}", openEnums: [], clearable: [path])
    }
  }

  /// It would lose the check that the member is there.
  @Test(arguments: ["{type: [string, 'null'], enum: [x, null]}", "{type: [object, 'null']}", "{type: [string, integer, 'null']}"])
  func `a required member that may be null and has no such type is an error`(member: String) {
    #expect(throws: AdaptationError.nullable(member: "T/m")) {
      try adapt("{components: {schemas: {}}, T: {required: [m], properties: {m: \(member)}}}", openEnums: [], clearable: [])
    }
  }

  /// Nothing else tells that the caller has to check the value: neither the added type nor the generator says so.
  @Test(arguments: [
    ("{type: [string, 'null'], pattern: '^a$', maxLength: 5}", ["maxLength", "pattern"]),
    ("{oneOf: [{type: integer, minimum: 1}, {type: 'null'}], description: Or null.}", ["minimum"]),
    ("{oneOf: [{$ref: '#/A'}, {type: 'null'}], minLength: 1}", ["minLength"]),
    ("{oneOf: [{$ref: '#/A', maxLength: 5}, {type: 'null'}]}", ["maxLength"])
  ]) func `a constraint of a required member that may be null is an error until the caller checks it`(member: String, keywords: [String]) throws {
    let contract = "{components: {schemas: {}}, T: {required: [m], properties: {m: \(member)}}}"
    #expect(throws: AdaptationError.constrained(path: "T/properties/m", keywords: keywords)) {
      try adapt(contract, openEnums: [], clearable: [])
    }
    let adapted = try adapt(contract, openEnums: [], clearable: [], handChecked: ["T/properties/m"])
    #expect(try nullableTypes(adapted).count == 1)
  }

  @Test(arguments: [
    "{required: [m], properties: {m: {type: [string, 'null']}}}", "{properties: {m: {type: [string, 'null'], maxLength: 5}}}",
    "{required: [m], properties: {m: {type: string, maxLength: 5}}}", "{}"
  ]) func `a member named as checked by hand that loses nothing is an error`(schema: String) {
    #expect(throws: AdaptationError.notConstrained(path: "T/properties/m")) {
      try adapt("{components: {schemas: {}}, T: \(schema)}", openEnums: [], clearable: [], handChecked: ["T/properties/m"])
    }
  }

  @Test func `a schema of the contract with the name of an added one is an error`() {
    #expect(throws: AdaptationError.nullable(member: "components/schemas/NullableInt")) {
      try adapt("{components: {schemas: {NullableInt: {}, T: {required: [m], properties: {m: {type: [integer, 'null']}}}}}}", openEnums: [], clearable: [])
    }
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
    try expect("{required: [b], properties: {a: {type: [string, 'null'], format: date-time, description: Or null.}, b: {type: string}}}",
               becomes: "{required: [b], properties: {a: {description: Or null., $ref: '#/components/schemas/Timestamp'}, b: {type: string}}}")
    let timestamp = "{components: {schemas: {Timestamp: {type: string, format: date-time}}}}"
    try expect(timestamp, becomes: timestamp)
  }
}
