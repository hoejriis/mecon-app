import Foundation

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

  /// Why a request for `target` (a path, with its query if it has one) at `url` may not be sent. Both are judged: the target as it
  /// was written, and the path of the URL it became, so an origin cannot add to the path and a target cannot change the host.
  static func refusal(forTarget target: String, at url: URL) -> RouteRefusal? {
    refusal(forPath: path(ofTarget: target)) ?? refusal(forPath: url.path(percentEncoded: true))
  }

  /// `target` without its query and fragment.
  static func path(ofTarget target: String) -> String {
    String(target.prefix { $0 != "?" && $0 != "#" })
  }
}
