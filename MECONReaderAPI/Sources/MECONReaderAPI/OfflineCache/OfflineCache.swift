import Foundation

/// Why a scope's store was purged.
public enum OfflineCachePurgeReason: Sendable, Equatable {
  /// The user signed out, removed the endpoint or left the Deployment.
  case signedOut
  /// Another user signed in on the same Deployment or host.
  case accountChanged
  /// The Backend confirmed the session or credential was revoked.
  case sessionRevoked
  /// After a fresh `GET /leases/keys`, no served key verifies the held lease: its key was revoked.
  case leaseKeyRevoked
}

/// What `OfflineCache.refreshLease` came to. Only `renewed` and `current` leave a usable lease;
/// a lease already held stays until its own expiry in every case but `purged`.
public enum LeaseRefreshOutcome: Sendable, Equatable {
  /// A new lease verified and was stored.
  case renewed(expiresAt: Date)
  /// The held lease verified against the fresh keys and is not due for renewal.
  case current(expiresAt: Date)
  /// The Backend refused to issue within the last `OfflineCache.renewalBackoff`; not asked again yet.
  case deferred
  /// 404: the Backend does not offer leases.
  case notOffered
  /// 503 `lease_signing_unavailable`.
  case signingUnavailable
  /// The issued lease did not verify, so it was not stored.
  case rejected(LeaseFailure)
  /// The store and its key were deleted.
  case purged(OfflineCachePurgeReason)
  /// A request failed (offline, a 5xx, a plain 401); nothing changed.
  case failed(ReaderAPIError)
}

/// The encrypted offline cache of every MECON account on this device: one sealed file and one
/// key per scope (`OfflineCacheScope`, a user on a Deployment or host).
///
/// - Each scope's contents are sealed with AES-256-GCM under a random 256-bit key of its own,
///   kept in the key store (the Keychain in the app: this device only, while unlocked, never in
///   a backup), and authenticated with the scope's namespace and user id. A key or file of one
///   scope never opens another's.
/// - Online use (recording history, the lease and its keys) needs no prompt. Reading the cache
///   for offline use (`readForOffline`) first asks for trusted local unlock.
/// - The clock high-water mark is stored in the sealed file and moved forward on every lease
///   verification, never back.
/// - History is kept for at most 30 days and within a storage limit, oldest evicted first;
///   drafts and attempts are bounded separately.
/// - `purge` deletes a scope's file and key together; `activate` purges the other users of the
///   same namespace (an account change).
public actor OfflineCache {
  /// After the Backend refuses to issue (404 or 503 `lease_signing_unavailable`), no new
  /// `POST /leases` for this long. There is no retry loop: renewal runs only when the app calls
  /// `refreshLease` (at sign-in, when a session starts, and on the account page's refresh).
  public static let renewalBackoff: TimeInterval = 6 * 3600
  /// 401 error codes that confirm a revocation (a plain `unauthenticated` does not).
  public static let revocationCodes: Set<String> = ["session_revoked", "credential_revoked"]

  let keys: any OfflineCacheKeyStore
  private let files: any OfflineCacheFileStorage
  let cipher: any OfflineCacheCipher
  private let unlocker: any OfflineCacheUnlocker
  let verifier: LeaseVerifier
  let limits: OfflineCacheLimits
  let now: @Sendable () -> Date
  /// Scopes unlocked for offline use (`readForOffline`) since the last `lockOffline`. Offline
  /// sends are decided only for these; a purge removes its scopes at once.
  var unlockedScopes: Set<OfflineCacheScope> = []

  public init(keys: any OfflineCacheKeyStore, files: any OfflineCacheFileStorage, cipher: any OfflineCacheCipher,
              unlocker: any OfflineCacheUnlocker = RefusingUnlocker(), verifier: LeaseVerifier,
              limits: OfflineCacheLimits = .standard, now: @escaping @Sendable () -> Date = { Date() }) {
    self.keys = keys
    self.files = files
    self.cipher = cipher
    self.unlocker = unlocker
    self.verifier = verifier
    self.limits = limits
    self.now = now
  }

  #if canImport(CryptoKit) && canImport(Security) && canImport(LocalAuthentication)
    /// The app's cache: sealed files in Application Support, keys in the Keychain under
    /// `service`, LocalAuthentication for offline reading, Ed25519 lease verification.
    public static func live(keychainService: String) throws -> OfflineCache {
      try OfflineCache(
        keys: KeychainOfflineCacheKeyStore(service: keychainService),
        files: DirectoryOfflineCacheStorage(directory: DirectoryOfflineCacheStorage.defaultDirectory()),
        cipher: AESGCMOfflineCacheCipher(), unlocker: DeviceOwnerUnlocker(), verifier: LeaseVerifier()
      )
    }
  #endif

  /// The name the scope's file and key go by.
  public nonisolated func storageName(for scope: OfflineCacheScope) -> String {
    OfflineCacheNaming.name(for: scope, digest: cipher.digest)
  }

  // MARK: Account lifecycle

  /// Starts using `scope` for a signed-in account. A purge still owed to the namespace runs first
  /// (`markRevoked`); if it fails, nothing is activated. Any other user's store in the same
  /// namespace is purged next: that is an account change. Then the scope is remembered as the
  /// namespace's account (`rememberedAccount`), so it can be read offline with no session.
  /// Returns the purged names.
  @discardableResult
  public func activate(_ scope: OfflineCacheScope) throws -> [String] {
    if try isPurgePending(namespace: scope.namespace) { try purgeNamespace(scope.namespace) }
    let current = storageName(for: scope)
    let marker = accountMarkerName(scope.namespace)
    let prefix = OfflineCacheNaming.namespacePrefix(scope.namespace, digest: cipher.digest) + "-"
    let others = try Set(files.names() + keys.names()).filter { $0.hasPrefix(prefix) && $0 != current && $0 != marker }
    unlockedScopes = unlockedScopes.filter { $0.namespace != scope.namespace || $0 == scope }
    for name in others.sorted() {
      try remove(name)
    }
    try keys.write(JSONEncoder().encode(scope), name: marker)
    return others.sorted()
  }

  /// Deletes the scope's file and key, and forgets it as its namespace's account.
  public func purge(_ scope: OfflineCacheScope) throws {
    unlockedScopes.remove(scope)
    if try storedAccount(namespace: scope.namespace) == scope {
      try keys.remove(name: accountMarkerName(scope.namespace))
    }
    try remove(storageName(for: scope))
  }

  /// Deletes every store of the namespace (sign-out, endpoint removed, Deployment left, a
  /// revocation). Every store is attempted. The remembered account and a pending-purge mark go
  /// only once all of them are deleted; the first failure is reported.
  public func purgeNamespace(_ namespace: String) throws {
    unlockedScopes = unlockedScopes.filter { $0.namespace != namespace }
    try purgeStores(prefix: OfflineCacheNaming.namespacePrefix(namespace, digest: cipher.digest),
                    account: accountMarkerName(namespace))
  }

  // MARK: Revocation

  /// Records that the namespace's account was revoked, before anything else is done about it.
  /// The mark is kept until a purge of the namespace succeeds, so a purge that is lost (the app
  /// ended) or fails runs later: at `runPendingPurges` or the next `activate`. Until then the
  /// account is not remembered and its store is not read offline.
  public func markRevoked(namespace: String) throws {
    try keys.write(Data([1]), name: pendingPurgeName(namespace))
    unlockedScopes = unlockedScopes.filter { $0.namespace != namespace }
  }

  /// Marks the namespace revoked and purges it. Without a mark (it could not be written) the
  /// purge is still tried. Throws when the purge failed.
  public func purgeRevoked(namespace: String) throws {
    try? markRevoked(namespace: namespace)
    try purgeNamespace(namespace)
  }

  /// Purges a revoked account: its whole namespace, or only its own store when it is not the
  /// namespace's account (another user has signed in meanwhile).
  public func purgeRevoked(_ scope: OfflineCacheScope) throws {
    if try storedAccount(namespace: scope.namespace) == scope {
      try purgeRevoked(namespace: scope.namespace)
    } else {
      try purge(scope)
    }
  }

  /// Runs every purge a revocation left behind (at launch). One that fails stays marked. Returns
  /// the accounts that were remembered in the namespaces purged.
  @discardableResult
  public func runPendingPurges() -> [OfflineCacheScope] {
    let suffix = "-" + OfflineCacheNaming.pendingPurgeTag(digest: cipher.digest)
    var purged: [OfflineCacheScope] = []
    for mark in ((try? keys.names()) ?? []).filter({ $0.hasSuffix(suffix) }) {
      let prefix = String(mark.dropLast(suffix.count))
      unlockedScopes = unlockedScopes.filter { OfflineCacheNaming.namespacePrefix($0.namespace, digest: cipher.digest) != prefix }
      // The namespace is known only by its tag; its account's item names it.
      let account = ((try? keys.names()) ?? []).filter { $0.hasPrefix(prefix + "-") }.lazy.compactMap { [self] name in
        (try? keys.read(name: name)).flatMap { try? JSONDecoder().decode(OfflineCacheScope.self, from: $0) }
          .flatMap { accountMarkerName($0.namespace) == name ? (name: name, scope: $0) : nil }
      }.first
      guard (try? purgeStores(prefix: prefix, account: account?.name)) != nil else { continue }
      if let account { purged.append(account.scope) }
    }
    return purged
  }

  /// Whether a revocation of the namespace's account still waits for its purge.
  public func isPurgePending(namespace: String) throws -> Bool {
    try keys.read(name: pendingPurgeName(namespace)) != nil
  }

  /// The Keychain item that marks the namespace's purge as owed.
  nonisolated func pendingPurgeName(_ namespace: String) -> String {
    OfflineCacheNaming.namespacePrefix(namespace, digest: cipher.digest) + "-"
      + OfflineCacheNaming.pendingPurgeTag(digest: cipher.digest)
  }

  /// Deletes every store under the prefix, then the account item, then the pending-purge mark.
  private func purgeStores(prefix: String, account: String?) throws {
    let mark = prefix + "-" + OfflineCacheNaming.pendingPurgeTag(digest: cipher.digest)
    var failure: Error?
    for name in try Set(files.names() + keys.names()).filter({ $0.hasPrefix(prefix + "-") }).sorted()
      where name != account && name != mark {
      do { try remove(name) } catch { failure = failure ?? error }
    }
    if let failure { throw failure }
    if let account { try remove(account) }
    try remove(mark)
  }

  /// Purges the scope when `error` confirms a revocation. Returns whether it did. A purge that
  /// fails stays marked and runs later.
  @discardableResult
  public func handle(_ error: Error, for scope: OfflineCacheScope) -> Bool {
    guard Self.isConfirmedRevocation(error) else { return false }
    try? purgeRevoked(scope)
    return true
  }

  /// A 401 whose code says the session or credential was revoked. A plain 401
  /// (`unauthenticated`, for example an expired session) is not a revocation.
  public static func isConfirmedRevocation(_ error: Error) -> Bool {
    guard case let ReaderAPIError.unauthenticated(body) = error, let code = body?.code else { return false }
    return revocationCodes.contains(code)
  }

  // MARK: Online writes

  /// Keeps the snapshot's conversations and messages. Messages already cached stay until the
  /// retention or size bound removes them.
  public func recordSnapshot(_ snapshot: ReadSnapshot, as scope: OfflineCacheScope) throws {
    guard snapshot.scope.userID == scope.userID else { throw OfflineCacheError.scopeMismatch }
    try mutate(scope) { contents in
      contents.conversations = snapshot.conversations.map(CachedConversation.init)
      contents.identities = snapshot.identities.map(CachedIdentity.init)
      // A part of the contacts does not replace those kept.
      if snapshot.contactsState == .loaded { contents.contacts = snapshot.contacts.map(CachedContact.init) }
      contents.channels = snapshot.channels.map(CachedChannel.init)
      var byID = Dictionary(contents.history.map { (Self.key($0), $0) }) { _, latest in latest }
      for messages in snapshot.messages.values {
        for message in messages {
          let cached = CachedMessage(message)
          byID[Self.key(cached)] = cached
        }
      }
      contents.history = Array(byID.values)
    }
  }

  /// Keeps a draft, or drops it when `text` is empty.
  public func setDraft(_ text: String, conversationID: String, for scope: OfflineCacheScope) throws {
    let at = now()
    try mutate(scope) { contents in
      contents.drafts.removeAll { $0.conversationID == conversationID }
      if !text.isEmpty { contents.drafts.append(CachedDraft(conversationID: conversationID, text: text, updatedAt: at)) }
    }
  }

  /// Keeps or replaces an attempt to reconcile.
  public func recordAttempt(_ attempt: CachedAttempt, for scope: OfflineCacheScope) throws {
    try mutate(scope) { contents in
      contents.attempts.removeAll { $0.clientAttemptID == attempt.clientAttemptID }
      contents.attempts.append(attempt)
    }
  }

  // MARK: Lease

  /// Whether a lease should be renewed: none held, or past half its lifetime (the contract's
  /// rule for `POST /leases`; for a 7-day lease that is 3.5 days before expiry).
  public static func needsRenewal(_ lease: StoredLease?, now: Date) -> Bool {
    guard let lease else { return true }
    let half = lease.expiresAt.timeIntervalSince(lease.issuedAt) / 2
    return now >= lease.issuedAt.addingTimeInterval(half)
  }

  /// The trusted clock for the scope; its high-water mark moves forward and is stored.
  public func trustedClock(for scope: OfflineCacheScope) throws -> LeaseClock {
    let deviceNow = now()
    var clock = LeaseClock(deviceNow: deviceNow, highWaterMark: nil)
    try mutate(scope) { contents in
      clock = LeaseClock(deviceNow: deviceNow, highWaterMark: contents.highWaterMark)
      contents.highWaterMark = clock.nextHighWaterMark
    }
    return clock
  }

  /// Verifies the held lease against the held keys at trusted time, storing the moved
  /// high-water mark. Nil when no lease is held.
  public func verifyHeldLease(for scope: OfflineCacheScope) throws -> Result<VerifiedLease, LeaseFailure>? {
    let clock = try trustedClock(for: scope)
    guard let contents = try load(scope), let lease = contents.lease else { return nil }
    return verifier.verify(lease.token, keys: contents.leaseKeys, userID: scope.userID, clock: clock)
  }

  /// Online, signed in: reads the key set, checks the held lease against it, and renews the
  /// lease when it is missing or past half its lifetime. A held lease no served key verifies
  /// was signed by a revoked key: the scope is purged. A 401 confirming revocation purges too.
  /// Nothing is retried here; see `renewalBackoff`.
  public func refreshLease(for scope: OfflineCacheScope, client: ReaderAPIClient) async -> LeaseRefreshOutcome {
    do {
      let served: [LeaseKey]
      switch try await client.leaseKeys() {
      case let .keys(list): served = list.keys
      case .notOffered:
        try mutate(scope, create: false) { $0.leaseRenewal = .notOffered(at: self.now()) }
        return .notOffered
      }

      var clock = LeaseClock(deviceNow: now(), highWaterMark: nil)
      var due = true
      var revoked = false
      try mutate(scope) { contents in
        clock = LeaseClock(deviceNow: clock.deviceNow, highWaterMark: contents.highWaterMark)
        contents.leaseKeys = served
        contents.highWaterMark = clock.nextHighWaterMark
        guard let held = contents.lease else { return }
        switch self.verifier.verify(held.token, keys: served, userID: scope.userID, clock: clock) {
        case let .success(verified):
          contents.lease = StoredLease(verified)
        case .failure(.noVerifyingKey):
          revoked = true
        case .failure:
          // Expired, not yet valid, or the clock went back: unusable, so renew.
          contents.lease = nil
        }
        due = Self.needsRenewal(contents.lease, now: clock.deviceNow)
      }
      if revoked {
        try purge(scope)
        return .purged(.leaseKeyRevoked)
      }
      let held = try load(scope)
      if !due, let lease = held?.lease { return .current(expiresAt: lease.expiresAt) }
      if let refused = held?.leaseRenewal.refusedAt, clock.deviceNow < refused.addingTimeInterval(Self.renewalBackoff) {
        return .deferred
      }

      let issued = try await client.createLease()
      // The scope may have been purged while the request was out: never recreate it then.
      let at = now()
      // The lease was issued after the clock above was read: check it at the time it arrived,
      // against the mark stored now (another call may have moved it while the request was out).
      // Nothing is awaited between this reading and the write below.
      let stored = try load(scope)?.highWaterMark
      let mark = max(stored ?? clock.nextHighWaterMark, clock.nextHighWaterMark)
      let arrived = LeaseClock(deviceNow: at, highWaterMark: mark)
      switch issued {
      case let .issued(lease):
        switch verifier.verify(lease.lease, keys: served, userID: scope.userID, clock: arrived) {
        case let .success(verified):
          try mutate(scope, create: false) {
            $0.lease = StoredLease(verified)
            $0.leaseRenewal = .current(at: at)
            // Never back: the stored mark is at most `mark`, and this is at least that.
            $0.highWaterMark = max($0.highWaterMark ?? arrived.nextHighWaterMark, arrived.nextHighWaterMark)
          }
          return .renewed(expiresAt: verified.payload.expiresAt.date)
        case let .failure(failure):
          try mutate(scope, create: false) { $0.leaseRenewal = .rejected(at: at, reason: String(describing: failure)) }
          return .rejected(failure)
        }
      case .signingUnavailable:
        try mutate(scope, create: false) { $0.leaseRenewal = .signingUnavailable(at: at) }
        return .signingUnavailable
      case .notOffered:
        try mutate(scope, create: false) { $0.leaseRenewal = .notOffered(at: at) }
        return .notOffered
      }
    } catch {
      if handle(error, for: scope) { return .purged(.sessionRevoked) }
      return .failed(error as? ReaderAPIError ?? .transport(String(describing: error)))
    }
  }

  // MARK: Offline read

  /// The scope's contents for reading with no trusted Backend, after trusted local unlock.
  /// Retention is applied at trusted time (the later of the clock and the high-water mark), so
  /// a clock set back never brings expired history back. Nil when nothing is cached. Throws
  /// `unlockRefused` without reading anything when unlock fails.
  public func readForOffline(_ scope: OfflineCacheScope, reason: String) async throws -> OfflineCacheContents? {
    guard await unlocker.unlock(reason: reason) else { throw OfflineCacheError.unlockRefused }
    guard try !isPurgePending(namespace: scope.namespace) else { return nil }
    guard var contents = try load(scope) else { return nil }
    unlockedScopes.insert(scope)
    let trusted = trustedNow(contents)
    contents.history = OfflineCacheRetention.prune(contents.history, now: trusted, limits: limits)
    contents.conversations = OfflineCacheRetention.prune(contents.conversations, now: trusted, limits: limits)
    return contents
  }

  // MARK: Storage

  /// The scope's contents, or nil when it holds none. Throws when the file does not open under
  /// the scope's key, or names another scope.
  func load(_ scope: OfflineCacheScope) throws -> OfflineCacheContents? {
    let name = storageName(for: scope)
    guard let key = try keys.read(name: name), let sealed = try files.read(name: name) else { return nil }
    let plain = try cipher.open(sealed, key: key, associatedData: scope.associatedData)
    let contents: OfflineCacheContents
    do {
      contents = try JSONDecoder().decode(OfflineCacheContents.self, from: plain)
    } catch {
      throw OfflineCacheError.unreadable
    }
    guard contents.format == OfflineCacheContents.currentFormat else { throw OfflineCacheError.unknownFormat(contents.format) }
    guard contents.scope == scope else { throw OfflineCacheError.scopeMismatch }
    return contents
  }

  /// Loads, changes and seals the scope's contents within the bounds. A store that does not open
  /// is discarded and started again. With `create` false nothing is written for a scope that has
  /// no key (it was purged).
  func mutate(_ scope: OfflineCacheScope, create: Bool = true, _ body: (inout OfflineCacheContents) -> Void) throws {
    let name = storageName(for: scope)
    var key = try keys.read(name: name)
    if key == nil, !create { return }
    var contents: OfflineCacheContents
    do {
      contents = try load(scope) ?? OfflineCacheContents(scope: scope)
    } catch {
      try remove(name)
      key = nil
      contents = OfflineCacheContents(scope: scope)
    }
    if key == nil {
      // A file left without its key (for example restored onto another device) cannot open.
      try files.remove(name: name)
      let fresh = cipher.newKey()
      try keys.write(fresh, name: name)
      key = fresh
    }
    body(&contents)
    let trusted = trustedNow(contents)
    contents.history = OfflineCacheRetention.prune(contents.history, now: trusted, limits: limits)
    contents.conversations = OfflineCacheRetention.prune(contents.conversations, now: trusted, limits: limits)
    contents.drafts = OfflineCacheRetention.bound(contents.drafts, limits: limits)
    contents.attempts = OfflineCacheRetention.bound(contents.attempts, limits: limits)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let sealed = try cipher.seal(encoder.encode(contents), key: key ?? Data(), associatedData: scope.associatedData)
    try files.write(sealed, name: name)
  }

  /// The later of the device clock and the stored high-water mark.
  func trustedNow(_ contents: OfflineCacheContents) -> Date {
    max(now(), contents.highWaterMark ?? .distantPast)
  }

  /// Deletes a file and its key; both are attempted, the first failure is reported.
  private func remove(_ name: String) throws {
    var failure: Error?
    do { try files.remove(name: name) } catch { failure = error }
    do { try keys.remove(name: name) } catch { failure = failure ?? error }
    if let failure { throw failure }
  }

  private static func key(_ message: CachedMessage) -> String {
    message.conversationID + "\u{0}" + message.messageID
  }
}
