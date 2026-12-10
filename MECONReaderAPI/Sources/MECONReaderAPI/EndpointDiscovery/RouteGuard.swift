/// Why a request path is never sent.
public enum RouteRefusal: String, Sendable, Equatable {
  case pathNotNormal = "path_not_normal"
  case routeNotAllowed = "route_not_allowed"
}

/// The route prefixes a client may ever request. Anything else, an internal route included, is never requested.
public enum RouteGuard {
  public static let allowedPrefixes = ["/api/reader/v1/", "/api/observations/v1/authorized/", "/api/endpoints/v1/", "/.well-known/mecon/endpoints/v1/"]

  public static func refusal(forPath path: String) -> RouteRefusal? {
    guard path.hasPrefix("/"), !path.hasPrefix("//") else { return .pathNotNormal }
    if path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) { return .pathNotNormal }
    let lower = path.lowercased()
    if lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c") || path.contains("\\") { return .pathNotNormal }
    return allowedPrefixes.contains(where: { path.hasPrefix($0) }) ? nil : .routeNotAllowed
  }
}
