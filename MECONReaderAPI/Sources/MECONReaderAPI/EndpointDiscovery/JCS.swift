import Foundation

/// RFC 8785 (JSON Canonicalization Scheme) for `JSONValue`: members sorted by UTF-16 code units, no whitespace, the shortest
/// ECMAScript number text, strings escaped as little as the RFC allows (`\b \t \n \f \r \" \\`, other controls as lower-case `\u00xx`).
/// A non-finite double has no JSON form and is written as `null`; a decoded document can never hold one.
public enum JCS {
  public static func canonicalize(_ value: JSONValue) -> String {
    var out = ""
    append(value, to: &out)
    return out
  }

  public static func canonicalBytes(_ value: JSONValue) -> [UInt8] {
    Array(canonicalize(value).utf8)
  }

  private static func append(_ value: JSONValue, to out: inout String) {
    switch value {
    case .null: out += "null"
    case let .bool(v): out += v ? "true" : "false"
    case let .int(v): out += String(v)
    case let .double(v): out += number(v) ?? "null"
    case let .string(v): appendQuoted(v, to: &out)
    case let .array(items):
      out += "["
      for (i, item) in items.enumerated() {
        if i > 0 { out += "," }
        append(item, to: &out)
      }
      out += "]"
    case let .object(members):
      out += "{"
      let keys = members.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
      for (i, key) in keys.enumerated() {
        if i > 0 { out += "," }
        appendQuoted(key, to: &out)
        out += ":"
        if let member = members[key] { append(member, to: &out) }
      }
      out += "}"
    }
  }

  static func appendQuoted(_ s: String, to out: inout String) {
    out += "\""
    for u in s.unicodeScalars {
      switch u {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default:
        if u.value < 0x20 {
          let hex = String(u.value, radix: 16)
          out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        } else {
          out.unicodeScalars.append(u)
        }
      }
    }
    out += "\""
  }

  /// ECMAScript `Number::toString` for a finite double (RFC 8785 section 3.2.2.3); nil for NaN and infinities.
  public static func number(_ d: Double) -> String? {
    guard d.isFinite else { return nil }
    if d == 0 { return "0" }
    let (digits, n) = shortestDigits(abs(d))
    let k = digits.count
    var out = d < 0 ? "-" : ""
    if k <= n, n <= 21 {
      out += digits + String(repeating: "0", count: n - k)
    } else if n > 0, n <= 21 {
      out += digits.prefix(n) + "." + digits.dropFirst(n)
    } else if n > -6, n <= 0 {
      out += "0." + String(repeating: "0", count: -n) + digits
    } else {
      let e = n - 1
      let sign = e < 0 ? "-" : "+"
      out += k == 1 ? digits : digits.prefix(1) + "." + digits.dropFirst()
      out += "e" + sign + String(abs(e))
    }
    return out
  }

  /// The shortest digit string that reads back as `x` and the decimal exponent `n` with `x = 0.digits * 10^n`.
  private static func shortestDigits(_ x: Double) -> (String, Int) {
    // Swift prints the shortest round-tripping text, as `1.2345e-07`, `123.456` or `5e-324`.
    let text = "\(x)"
    var mantissa = text
    var exp = 0
    if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
      mantissa = String(text[..<e])
      exp = Int(text[text.index(after: e)...].replacingOccurrences(of: "+", with: "")) ?? 0
    }
    var intPart = mantissa
    var frac = ""
    if let dot = mantissa.firstIndex(of: ".") {
      intPart = String(mantissa[..<dot])
      frac = String(mantissa[mantissa.index(after: dot)...])
    }
    var digits = intPart + frac
    var n = intPart.count + exp
    while digits.hasPrefix("0") {
      digits.removeFirst()
      n -= 1
    }
    while digits.hasSuffix("0") {
      digits.removeLast()
    }
    return (digits, n)
  }
}
