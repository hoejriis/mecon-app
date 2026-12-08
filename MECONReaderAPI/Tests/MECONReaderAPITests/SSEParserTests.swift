import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct SSEParserTests {
  private func parse(_ text: String) -> [ServerSentEvent] {
    var parser = ServerSentEventParser()
    return parser.feed(Data(text.utf8))
  }

  @Test func `single frame with ID and event`() {
    let events = parse("id: 7\nevent: message\ndata: {\"a\":1}\n\n")
    expectEqual(events, [ServerSentEvent(event: "message", data: "{\"a\":1}", id: "7", retryMilliseconds: nil)])
  }

  @Test func `multi line data is joined with newline`() {
    expectEqual(parse("data: one\ndata: two\ndata:\ndata: four\n\n").map(\.data), ["one\ntwo\n\nfour"])
  }

  @Test func `line endings LFCRLF and CR`() {
    expectEqual(parse("data: a\n\n").map(\.data), ["a"])
    expectEqual(parse("data: a\r\n\r\n").map(\.data), ["a"])
    expectEqual(parse("data: a\r\r").map(\.data), ["a"])
    expectEqual(parse("data: a\r\ndata: b\n\r\n").map(\.data), ["a\nb"])
  }

  @Test func `comments and heartbeats dispatch nothing`() {
    expectEqual(parse(": heartbeat\n\n: heartbeat\n"), [])
    expectEqual(parse(": heartbeat\ndata: x\n\n").map(\.data), ["x"])
  }

  @Test func `field without colon and optional space`() {
    expectEqual(parse("data\n\n").map(\.data), [""])
    expectEqual(parse("data:x\n\n").map(\.data), ["x"])
    expectEqual(parse("data:  x\n\n").map(\.data), [" x"])
  }

  @Test func `frame without data is not dispatched but ID persists`() {
    var parser = ServerSentEventParser()
    expectEqual(parser.feed(Data("id: 5\n\n".utf8)), [])
    expectEqual(parser.currentLastEventID, "5")
    let events = parser.feed(Data("data: x\n\n".utf8))
    expectEqual(events.first?.id, "5")
  }

  @Test func `retry field`() {
    expectEqual(parse("retry: 1500\ndata: x\n\n").first?.retryMilliseconds, 1500)
    expectNil(parse("retry: soon\ndata: x\n\n").first?.retryMilliseconds)
  }

  @Test func `ID containing NUL is ignored`() {
    expectNil(parse("id: a\u{0}b\ndata: x\n\n").first?.id)
  }

  @Test func `unknown fields are ignored and BOM is skipped`() {
    expectEqual(parse("\u{FEFF}foo: bar\ndata: x\n\n").map(\.data), ["x"])
  }

  @Test func `incomplete frame is held until terminated`() {
    expectEqual(parse("data: x\n"), [])
    expectEqual(parse("data: x"), [])
  }

  @Test func `chunks split at every possible position`() {
    let text = ": hb\r\nid: 1\r\nevent: message\r\ndata: first\r\ndata: line\r\n\r\nid: 2\ndata: second\n\n\u{e2}\u{82}\u{ac}"
    let whole = parse(text)
    expectEqual(whole.map(\.data), ["first\nline", "second"])
    let bytes = Array(text.utf8)
    for split in 0...bytes.count {
      var parser = ServerSentEventParser()
      let out = parser.feed(Data(bytes[..<split])) + parser.feed(Data(bytes[split...]))
      expectEqual(out, whole, "split at \(split)")
    }
    // One byte at a time, including inside the CRLF pairs and multi-byte characters.
    var parser = ServerSentEventParser()
    var out = [ServerSentEvent]()
    for byte in bytes {
      out += parser.feed(Data([byte]))
    }
    expectEqual(out, whole)
  }

  @Test func `multi byte character split across chunks`() {
    let bytes = Array("data: h\u{e9}llo \u{1F600}\n\n".utf8)
    for split in 0...bytes.count {
      var parser = ServerSentEventParser()
      let out = parser.feed(Data(bytes[..<split])) + parser.feed(Data(bytes[split...]))
      expectEqual(out.map(\.data), ["h\u{e9}llo \u{1F600}"], "split at \(split)")
    }
  }
}
