import Testing

// Thin assertion helpers over Swift Testing, so each test reads as a plain
// statement of what it expects and behaves the same on every platform.

func expectEqual<T: Equatable>(
    _ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        let (x, y) = (try a(), try b())
        if x != y { Issue.record("not equal: \(x) vs \(y) \(message())", sourceLocation: sourceLocation) }
    } catch { Issue.record("threw \(error) \(message())", sourceLocation: sourceLocation) }
}

func expectTrue(_ a: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    do { if !(try a()) { Issue.record("expected true \(message())", sourceLocation: sourceLocation) } }
    catch { Issue.record("threw \(error) \(message())", sourceLocation: sourceLocation) }
}

func expectFalse(_ a: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    expectTrue(!((try? a()) ?? true), message(), sourceLocation: sourceLocation)
}

func expectNil(_ a: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    do { if let v = try a() { Issue.record("expected nil, got \(v) \(message())", sourceLocation: sourceLocation) } }
    catch { Issue.record("threw \(error) \(message())", sourceLocation: sourceLocation) }
}

func expectNotNil(_ a: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    do { if try a() == nil { Issue.record("expected a value \(message())", sourceLocation: sourceLocation) } }
    catch { Issue.record("threw \(error) \(message())", sourceLocation: sourceLocation) }
}

func expectGreater<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, sourceLocation: SourceLocation = #_sourceLocation) {
    do { let (x, y) = (try a(), try b()); if !(x > y) { Issue.record("\(x) is not greater than \(y)", sourceLocation: sourceLocation) } }
    catch { Issue.record("threw \(error)", sourceLocation: sourceLocation) }
}

func expectNoThrow<T>(_ a: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    do { _ = try a() } catch { Issue.record("threw \(error) \(message())", sourceLocation: sourceLocation) }
}

func expectThrows<T>(_ a: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    do { _ = try a(); Issue.record("expected a throw \(message())", sourceLocation: sourceLocation) } catch {}
}

func failTest(_ message: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
}

struct UnwrapFailure: Error {}

func unwrap<T>(_ a: @autoclosure () throws -> T?, sourceLocation: SourceLocation = #_sourceLocation) throws -> T {
    guard let value = try a() else {
        Issue.record("unexpected nil", sourceLocation: sourceLocation)
        throw UnwrapFailure()
    }
    return value
}
