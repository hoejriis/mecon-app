#if DEBUG && targetEnvironment(simulator)
  import Foundation
  import MECONReaderAPI
  import Security

  /// `--mecon-backend <api url> --mecon-backend-ca <pem file>`: a Debug simulator build talks to
  /// a test Backend on this machine (`scripts/observe.sh`). Only a loopback URL is accepted, the
  /// one certificate given is the only one trusted, and the endpoint and session are kept in
  /// memory, so nothing of the run is left for a later launch.
  struct LaunchBackend {
    let url: URL
    let anchor: SecCertificate

    static func parse(
      arguments: [String],
      readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> LaunchBackend? {
      func value(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
      }
      guard let url = value(after: "--mecon-backend").flatMap(URL.init(string:)),
            url.scheme == "https", let host = url.host, ["127.0.0.1", "localhost"].contains(host),
            let pem = value(after: "--mecon-backend-ca").flatMap(readFile) else { return nil }
      let base64 = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
      guard let der = Data(base64Encoded: base64),
            let anchor = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
      return LaunchBackend(url: url, anchor: anchor)
    }

    @MainActor
    func makeModel() -> MeconBackendModel {
      let cookies = InMemorySessionCookieStore()
      let trust = LaunchBackendTrust(anchor: anchor)
      let account = ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies },
        makeClient: { baseURL, cookies in
          let configuration = URLSessionConfiguration.ephemeral
          configuration.httpCookieAcceptPolicy = .always
          configuration.httpShouldSetCookies = true
          configuration.urlCache = nil
          let session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
          return ReaderAPIClient(baseURL: baseURL, transport: URLSessionTransport(cookieStore: cookies, session: session))
        }
      )
      return MeconBackendModel(account: account)
    }
  }

  /// Accepts a server whose chain ends in the one given certificate.
  private final class LaunchBackendTrust: NSObject, URLSessionDelegate, Sendable {
    let anchor: SecCertificate

    init(anchor: SecCertificate) {
      self.anchor = anchor
    }

    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
      guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust
      else { return (.performDefaultHandling, nil) }
      SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
      SecTrustSetAnchorCertificatesOnly(trust, true)
      guard SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
      return (.useCredential, URLCredential(trust: trust))
    }
  }
#endif
