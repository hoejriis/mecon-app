#if DEBUG && targetEnvironment(simulator)
  @testable import MC1
  import Testing

  @Suite("Test Backend launch arguments")
  struct LaunchBackendTests {
    /// A throwaway self-signed certificate's DER in PEM armour; it signs nothing.
    private static let pem = """
    -----BEGIN CERTIFICATE-----
    MIIBXjCCAQSgAwIBAgIUN93oMVUXYzmHceytKy6UIwI4adcwCgYIKoZIzj0EAwIw
    FDESMBAGA1UEAwwJdW5pdCB0ZXN0MCAXDTI2MTIyOTIwNDgxN1oYDzIxMjYxMjA1
    MjA0ODE3WjAUMRIwEAYDVQQDDAl1bml0IHRlc3QwWTATBgcqhkjOPQIBBggqhkjO
    PQMBBwNCAAR91nYtjoWVRQVgBqLO+QSUoyFm0hlazy+oZM/FU9X0tpCo2/O45VBd
    UouAWFEDitvEpTd2s1x0zyZ6AKd9gY3AozIwMDAdBgNVHQ4EFgQUXj02JbixyzI8
    l4TRtFNkpSbwhnkwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiBp
    wjaGafg8T71LIUhEDiAcflBR7m7A7lDFuNotJVVv4wIhAKLQ7xvqmdAtxqCi8aQI
    nwHtw3t8yKwcXkaqqLxJUoki
    -----END CERTIFICATE-----
    """

    private func parse(_ url: String) -> LaunchBackend? {
      LaunchBackend.parse(
        arguments: ["MC1", "--mecon-backend", url, "--mecon-backend-ca", "/ca.pem"],
        readFile: { _ in Self.pem }
      )
    }

    @Test func `a loopback https URL with a certificate is taken`() {
      #expect(parse("https://127.0.0.1:8787/api/reader/v1") != nil)
      #expect(parse("https://localhost:8787/api/reader/v1") != nil)
    }

    @Test func `another host or plain http is refused`() {
      #expect(parse("https://mecon.cloud/api/reader/v1") == nil)
      #expect(parse("https://127.0.0.1.example.org/api/reader/v1") == nil)
      #expect(parse("http://127.0.0.1:8787/api/reader/v1") == nil)
    }

    @Test func `a missing argument or unreadable certificate is refused`() {
      #expect(LaunchBackend.parse(arguments: ["MC1"]) == nil)
      #expect(LaunchBackend.parse(
        arguments: ["MC1", "--mecon-backend", "https://127.0.0.1:1", "--mecon-backend-ca", "/ca.pem"],
        readFile: { _ in "not a certificate" }
      ) == nil)
    }
  }
#endif
