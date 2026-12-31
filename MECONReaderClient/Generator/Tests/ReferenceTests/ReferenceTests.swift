import Reference
import Testing

struct ReferenceTests {
  @Test func `an operation and the schemas it uses`() throws {
    let contract = """
    info: {version: 1.2.3}
    tags: [{name: mail, description: Sending.}]
    paths:
      /mail/{id}:
        put:
          operationId: sendMail
          tags: [mail]
          summary: Send one
          parameters: [{$ref: '#/components/parameters/Key'}, {name: dry, in: query}]
          requestBody: {content: {application/json: {schema: {$ref: '#/components/schemas/Mail'}}}}
          responses:
            '201': {content: {application/json: {schema: {$ref: '#/components/schemas/Mail'}}}}
            '204': {description: Nothing}
            '409': {$ref: '#/components/responses/Bad'}
            '401': {$ref: '#/components/responses/Bad'}
    components:
      parameters: {Key: {name: X-Key, in: header, required: true}}
      responses: {Bad: {content: {application/json: {schema: {$ref: '#/components/schemas/Error'}}}}}
      schemas:
        Id: {type: string, pattern: '^a|b$', minLength: 1, maxLength: 8}
        Error: {type: object}
        Page: {type: object, required: [as_of], properties: {as_of: {type: string, format: date-time}}}
        Mail:
          description: |
            One mail,
            on two lines.

            More about it.
          allOf:
            - $ref: '#/components/schemas/Page'
            - type: object
              required: [id, to]
              properties:
                id: {$ref: '#/components/schemas/Id'}
                to: {type: array, minItems: 1, items: {type: string}}
                size: {type: [integer, 'null'], minimum: 0}
                kind: {type: [string, 'null'], enum: [short, null]}
                seen: {oneOf: [{$ref: '#/components/schemas/Id'}, {type: 'null'}]}
                body: {type: object, required: [text], properties: {text: {const: hi}}}
    """
    let text = try reference(contract)
    #expect(text.contains("version `1.2.3`"))
    #expect(text.hasSuffix(#"""
    ## Operations

    ### mail operations

    Sending.

    | Operation | Request | Parameters | Body | Answers |
    | --- | --- | --- | --- | --- |
    | `sendMail`: Send one | `PUT /mail/{id}` | `X-Key`, `dry` (optional) | [Mail](#mail) | 201 [Mail](#mail); 204; [Error](#error) 401, 409 |

    ## Schemas

    ### Id

    string (pattern `^a|b$`, 1 to 8 characters).

    ### Error

    object.

    ### Page

    | Member | Type | Required |
    | --- | --- | --- |
    | `as_of` | string (date-time) | yes |

    ### Mail

    One mail,
    on two lines.

    | Member | Type | Required |
    | --- | --- | --- |
    | the members of [Page](#page) |  |  |
    | `id` | [Id](#id) | yes |
    | `to` | array of string (at least 1 items) | yes |
    | `size` | integer or null (at least 0) | no |
    | `kind` | one of `short`, `null` | no |
    | `seen` | [Id](#id) or null | no |
    | `body` | object | no |
    | `body.text` | `hi` | yes |

    """#), "\(text)")
  }

  @Test func `a document with no version is refused`() {
    #expect(throws: ReferenceError.notAContract) { try reference("{info: {title: x}}") }
  }

  @Test(arguments: [
    ("get: {tags: [mail]}", "GET /mail"),
    ("get: {operationId: getMail}", "GET /mail"),
    ("get: {operationId: getMail, tags: [post]}", "GET /mail"),
    ("parameters: [{name: id, in: path}]", "PARAMETERS /mail")
  ])
  func `an operation the reference cannot place is refused`(item: String, named: String) {
    let contract = "{info: {version: 1}, tags: [{name: mail}], paths: {/mail: {\(item)}}}"
    #expect(throws: ReferenceError.noPlace(operation: named)) { try reference(contract) }
  }

  @Test func `two headings with one anchor are refused`() {
    let contract = "{info: {version: 1}, components: {schemas: {Mail: {type: object}, mail: {type: object}}}}"
    #expect(throws: ReferenceError.duplicateAnchor("mail")) { try reference(contract) }
  }

  @Test func `a link to a schema that is not there is refused`() {
    let contract = "{info: {version: 1}, components: {schemas: {Mail: {$ref: '#/components/schemas/Page'}}}}"
    #expect(throws: ReferenceError.missingAnchor("page")) { try reference(contract) }
  }
}
