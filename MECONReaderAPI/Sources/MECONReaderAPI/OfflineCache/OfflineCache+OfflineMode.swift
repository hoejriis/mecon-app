import Foundation

// Offline mode on the cache (Issue 51, slice 3): the namespace's remembered account, drafts,
// and the offline gate applied to the scope's held lease at trusted time.

public extension OfflineCache {
  /// The Keychain item naming the namespace's account. It has the form of a store name, so
  /// purging the namespace removes it with the stores.
  nonisolated func accountMarkerName(_ namespace: String) -> String {
    OfflineCacheNaming.accountMarkerName(namespace, digest: cipher.digest)
  }

  /// The account last activated in the namespace, to read offline when no session can be read.
  /// Nil when none is remembered (never signed in here, signed out, or purged), or when it was
  /// revoked and its purge is still owed.
  func rememberedAccount(namespace: String) throws -> OfflineCacheScope? {
    try isPurgePending(namespace: namespace) ? nil : storedAccount(namespace: namespace)
  }

  /// The namespace's account item as stored, a revoked account included: for a purge, never to
  /// read its store.
  func storedAccount(namespace: String) throws -> OfflineCacheScope? {
    guard let data = try keys.read(name: accountMarkerName(namespace)),
          let scope = try? JSONDecoder().decode(OfflineCacheScope.self, from: data),
          scope.namespace == namespace
    else { return nil }
    return scope
  }

  /// The scope's drafts, newest first. Online, signed in, this needs no prompt: drafts are the
  /// user's own unsent text, restored to the composer.
  func drafts(for scope: OfflineCacheScope) throws -> [CachedDraft] {
    try load(scope)?.drafts ?? []
  }

  /// Whether the scope was unlocked for offline use and not locked or purged since.
  func isUnlocked(_ scope: OfflineCacheScope) -> Bool {
    unlockedScopes.contains(scope)
  }

  /// The contents of a scope unlocked for offline use, read again with no new prompt (after an
  /// offline send), with retention applied at trusted time. Nil when the scope is not unlocked.
  func unlockedContents(_ scope: OfflineCacheScope) throws -> OfflineCacheContents? {
    guard unlockedScopes.contains(scope), var contents = try load(scope) else { return nil }
    let trusted = trustedNow(contents)
    contents.history = OfflineCacheRetention.prune(contents.history, now: trusted, limits: limits)
    contents.conversations = OfflineCacheRetention.prune(contents.conversations, now: trusted, limits: limits)
    return contents
  }

  /// Ends offline use of every scope: back online, or the app asks for unlock again.
  func lockOffline() {
    unlockedScopes.removeAll()
  }

  /// Checks `action` against the scope's held lease and keys at trusted time, moving the
  /// stored high-water mark forward. Nil when no lease is held (or nothing is stored).
  func authorizeOffline(_ action: LeaseAction, for scope: OfflineCacheScope) throws -> LeaseAuthorization? {
    guard let held = try load(scope), let lease = held.lease else { return nil }
    let deviceNow = now()
    var clock = LeaseClock(deviceNow: deviceNow, highWaterMark: held.highWaterMark)
    try mutate(scope, create: false) { contents in
      clock = LeaseClock(deviceNow: deviceNow, highWaterMark: contents.highWaterMark)
      contents.highWaterMark = clock.nextHighWaterMark
    }
    return verifier.authorize(action, token: lease.token, keys: held.leaseKeys, userID: scope.userID, clock: clock)
  }

  /// Whether `operation` in the conversation may go through the connected Companion now. Only
  /// for a scope unlocked for offline use.
  func decideOffline(_ operation: OfflineOperation, conversationID: String, companionPublicKey: Data?,
                     for scope: OfflineCacheScope) throws -> OfflineDecision {
    guard unlockedScopes.contains(scope), let contents = try load(scope) else { return .blocked(.locked) }
    var failure: Error?
    let decision = OfflineGate.decide(
      operation, conversation: contents.conversations.first { $0.id == conversationID },
      identities: contents.identities ?? [], companionPublicKey: companionPublicKey
    ) { action in
      do {
        return try authorizeOffline(action, for: scope)
      } catch {
        failure = error
        return nil
      }
    }
    if let failure { throw failure }
    return decision
  }

  /// Sends `text` once through the connected Companion, when the gate permits it now. The
  /// attempt is recorded as `sending` before `transmit` is called and with its outcome after,
  /// so an attempt cut off by the app ending shows as not confirmed. Nothing is sent again by
  /// itself: an attempt id already recorded is never transmitted again.
  func sendOffline(text: String, conversationID: String, attemptID: String, companionPublicKey: Data?,
                   for scope: OfflineCacheScope,
                   transmit: @Sendable (String) async -> OfflineTransmitOutcome) async throws -> OfflineSendResult {
    if try load(scope)?.attempts.contains(where: { $0.clientAttemptID == attemptID }) == true {
      return .alreadyAttempted
    }
    let decision = try decideOffline(.send, conversationID: conversationID, companionPublicKey: companionPublicKey,
                                     for: scope)
    if case let .blocked(block) = decision { return .blocked(block) }
    var attempt = CachedAttempt(clientAttemptID: attemptID, conversationID: conversationID, createdAt: now(),
                                state: OfflineAttemptState.sending.rawValue, text: text)
    try recordAttempt(attempt, for: scope)
    let outcome = await transmit(text)
    attempt.state = outcome.attemptState.rawValue
    // Purged while the Companion was sending: nothing is written back.
    try mutate(scope, create: false) { contents in
      contents.attempts.removeAll { $0.clientAttemptID == attemptID }
      contents.attempts.append(attempt)
    }
    return .attempted(outcome.attemptState)
  }
}

public extension LocalMapping {
  /// Maps a kept conversation's target onto the connected device's tables, from the Backend's
  /// contacts and channels as last kept: the same rules as `map(_:contacts:channels:…)`.
  static func map(_ conversation: CachedConversation, contacts: [CachedContact], channels: [CachedChannel],
                  deviceContactKeys: [Data], deviceChannels: [DeviceChannelSlot]) -> LocalMapping {
    switch conversation.targetKind {
    case .contact:
      guard let contact = contacts.first(where: { $0.id == conversation.targetID }) else { return .refused(.targetUnknown) }
      return map(contactPrefix: contact.publicKeyPrefix, deviceContactKeys: deviceContactKeys)
    case .channel:
      guard let channel = channels.first(where: { $0.id == conversation.targetID }) else { return .refused(.targetUnknown) }
      return map(channelName: channel.name, hash: channel.hash, deviceChannels: deviceChannels)
    }
  }
}

extension OfflineCacheNaming {
  /// The second half of every pending-purge mark's name: the same in every namespace, so the
  /// marks can be found without knowing one, and never a scope's own.
  static func pendingPurgeTag(digest: ([UInt8]) -> [UInt8]) -> String {
    String(DiscoveryEncoding.hex(digest(Array("MECON-OFFLINE-PURGE-1".utf8))).prefix(scopeTagLength))
  }

  /// `<namespace tag>-<marker tag>`: the shape of a store name, never a scope's own.
  static func accountMarkerName(_ namespace: String, digest: ([UInt8]) -> [UInt8]) -> String {
    let marker = Data("MECON-OFFLINE-ACCOUNT-1".utf8) + Data([0]) + Data(namespace.utf8)
    return namespacePrefix(namespace, digest: digest) + "-"
      + String(DiscoveryEncoding.hex(digest(Array(marker))).prefix(scopeTagLength))
  }
}
