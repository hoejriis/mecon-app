import MC1Services
import SwiftUI

/// Uses a `LazyVStack` because `List` can fail its batch-consistency assertion
/// when the selected conversation is deleted.
struct ConversationListContent: View {
  @Environment(\.appTheme) private var theme
  @Environment(\.appState) private var appState
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var colorSchemeContrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.scenePhase) private var scenePhase

  private let viewModel: ChatViewModel
  private let pinnedConversations: [Conversation]
  private let otherConversations: [Conversation]
  /// The MECON Backend account's conversations, listed in their own section.
  private let backendChats: [BackendChat]
  /// Whether the Backend account has any conversation, filtered or not. With one, the
  /// list leaves its loading state even when no Companion ever loads the radio list.
  private let hasBackendChats: Bool
  /// The Backend account while it is offline with conversations kept on this device: the
  /// section then shows Offline and, until trusted unlock, only the account-independent shell.
  private let backendOffline: MeconBackendModel?
  private let selectedRoute: ChatRoute?
  private let onSelect: (ChatRoute) -> Void
  private let hasLoadedOnce: Bool
  private let searchText: String
  private let emptyStateMessage: (title: String, description: String, systemImage: String)
  private let onDeleteConversation: (Conversation) -> Void
  /// Neither a radio is paired nor a Backend account is signed in.
  private let isNothingConnected: Bool
  private let onSignIn: (() -> Void)?
  private let onPairRadio: (() -> Void)?
  private let globalSearchState: GlobalChatSearchState?
  private let onSelectMessageHit: ((GlobalMessageSearchHit) -> Void)?
  @Binding private var selectedFilter: ChatFilter

  /// Leading inset for the inter-row divider, aligning it under the row text past the avatar
  /// (row horizontal padding 16 + avatar 44 + avatar-to-text spacing 12).
  private static let rowSeparatorLeadingInset: CGFloat = 72
  private static let sectionHeaderHorizontalPadding: CGFloat = 16
  private static let sectionHeaderVerticalPadding: CGFloat = 12

  init(
    viewModel: ChatViewModel,
    pinnedConversations: [Conversation],
    otherConversations: [Conversation],
    backendChats: [BackendChat] = [],
    hasBackendChats: Bool = false,
    backendOffline: MeconBackendModel? = nil,
    selectedFilter: Binding<ChatFilter>,
    searchText: String,
    hasLoadedOnce: Bool,
    emptyStateMessage: (title: String, description: String, systemImage: String),
    selectedRoute: ChatRoute?,
    onSelect: @escaping (ChatRoute) -> Void,
    onDeleteConversation: @escaping (Conversation) -> Void,
    isNothingConnected: Bool = false,
    onSignIn: (() -> Void)? = nil,
    onPairRadio: (() -> Void)? = nil,
    globalSearchState: GlobalChatSearchState? = nil,
    onSelectMessageHit: ((GlobalMessageSearchHit) -> Void)? = nil
  ) {
    self.viewModel = viewModel
    #if DEBUG
      // Screenshot mode lists a few of the simulator's demo conversations, so the Chats list
      // rests at the top with the Backend section on screen on every device size.
      if ProcessInfo.processInfo.isScreenshotMode {
        let shown: Set = ["Alice Chen", "Bob Martinez", "Public", "Bay Area"]
        self.pinnedConversations = pinnedConversations.filter { shown.contains($0.displayName) }
        self.otherConversations = otherConversations.filter { shown.contains($0.displayName) }
      } else {
        self.pinnedConversations = pinnedConversations
        self.otherConversations = otherConversations
      }
    #else
      self.pinnedConversations = pinnedConversations
      self.otherConversations = otherConversations
    #endif
    self.backendChats = backendChats
    self.hasBackendChats = hasBackendChats
    self.backendOffline = backendOffline
    self.selectedRoute = selectedRoute
    self.onSelect = onSelect
    _selectedFilter = selectedFilter
    self.searchText = searchText
    self.hasLoadedOnce = hasLoadedOnce
    self.emptyStateMessage = emptyStateMessage
    self.onDeleteConversation = onDeleteConversation
    self.isNothingConnected = isNothingConnected
    self.onSignIn = onSignIn
    self.onPairRadio = onPairRadio
    self.globalSearchState = globalSearchState
    self.onSelectMessageHit = onSelectMessageHit
  }

  var body: some View {
    Group {
      // With no Companion the radio list never loads; the Backend's conversations still show.
      switch Self.phase(
        hasLoadedOnce: hasLoadedOnce,
        hasBackendChats: hasBackendChats,
        hasBackendOffline: backendOffline != nil,
        isNothingConnected: isNothingConnected
      ) {
      case .loading:
        loadingBody
      case .notConnected:
        notConnectedBody
      case .loaded:
        TimelineView(ForegroundMinuteSchedule(isPaused: scenePhase == .background)) { context in
          loadedBody(referenceDate: context.date)
        }
      }
    }
    // Warm the top registry-capacity conversations after load so open lands settled.
    // Keep warm work off LazyVStack rows: appear/disappear would start and cancel tasks while scrolling.
    .task(id: hasLoadedOnce && scenePhase == .active, priority: .utility) {
      guard hasLoadedOnce, scenePhase == .active else { return }
      await prewarmTopConversations()
    }
  }

  /// What the list shows: the spinner only while a radio or Backend may still deliver
  /// conversations; with neither paired nor signed in, nothing will arrive.
  enum Phase: Equatable {
    case loading
    case notConnected
    case loaded
  }

  static func phase(
    hasLoadedOnce: Bool,
    hasBackendChats: Bool,
    hasBackendOffline: Bool,
    isNothingConnected: Bool
  ) -> Phase {
    guard !hasLoadedOnce, !hasBackendChats, !hasBackendOffline else { return .loaded }
    return isNothingConnected ? .notConnected : .loading
  }

  private var notConnectedBody: some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        Section {} header: { filterHeader }
        ContentUnavailableView {
          Label(L10n.Chats.Chats.EmptyState.NotConnected.title, systemImage: "antenna.radiowaves.left.and.right.slash")
        } description: {
          Text(L10n.Chats.Chats.EmptyState.NotConnected.description)
        } actions: {
          if let onSignIn {
            Button(L10n.Chats.Chats.EmptyState.NotConnected.signIn, action: onSignIn)
          }
          if let onPairRadio {
            Button(L10n.Chats.Chats.EmptyState.NotConnected.pairRadio, action: onPairRadio)
          }
        }
        .containerRelativeFrame([.horizontal, .vertical])
      }
    }
  }

  private var loadingBody: some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        Section {} header: { filterHeader }
      }
    }
    .overlay { ProgressView() }
  }

  private func loadedBody(referenceDate: Date) -> some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        filterHeader
        if !searchText.isEmpty, let globalSearchState, let onSelectMessageHit {
          GlobalSearchResultsView(
            searchText: searchText,
            selectedFilter: selectedFilter,
            matchingConversations: pinnedConversations + otherConversations,
            allConversations: viewModel.allConversations,
            searchState: globalSearchState,
            referenceDate: referenceDate,
            conversationRow: { rowView($0, referenceDate: referenceDate) },
            onSelectMessageHit: onSelectMessageHit,
            onRetry: { globalSearchState.retry() },
            hasMatchesElsewhere: !backendChats.isEmpty
          )
        } else if hasNoConversations {
          emptyState
        } else if pinnedConversations.isEmpty {
          rows(otherConversations, referenceDate: referenceDate)
        } else {
          conversationSection(
            pinnedConversations,
            title: L10n.Chats.Chats.Row.pin,
            referenceDate: referenceDate
          )
          conversationSection(
            otherConversations,
            title: L10n.Chats.Chats.title,
            referenceDate: referenceDate
          )
        }
        backendSection(referenceDate: referenceDate)
      }
    }
    .swipeActionsContainerIfAvailable()
  }

  private var filterHeader: some View {
    ChatFilterPicker(selection: $selectedFilter, isSearching: !searchText.isEmpty)
      .frame(maxWidth: .infinity)
      .pinnedFilterHeaderBackground(theme)
  }

  private var hasNoConversations: Bool {
    pinnedConversations.isEmpty && otherConversations.isEmpty && backendChats.isEmpty && backendOffline == nil
  }

  private var emptyState: some View {
    Group {
      if !searchText.isEmpty {
        ContentUnavailableView.search(text: searchText)
      } else {
        ContentUnavailableView {
          Label(emptyStateMessage.title, systemImage: emptyStateMessage.systemImage)
        } description: {
          Text(emptyStateMessage.description)
        } actions: {
          if selectedFilter != .all {
            Button(L10n.Chats.Chats.Filter.clear) {
              selectedFilter = .all
            }
          }
        }
      }
    }
    .containerRelativeFrame([.horizontal, .vertical])
  }

  @ViewBuilder
  private func conversationSection(
    _ conversations: [Conversation],
    title: String,
    referenceDate: Date
  ) -> some View {
    if !conversations.isEmpty {
      Section {
        rows(conversations, referenceDate: referenceDate)
      } header: {
        Text(title)
          .font(.headline)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, Self.sectionHeaderHorizontalPadding)
          .padding(.vertical, Self.sectionHeaderVerticalPadding)
          .accessibilityAddTraits(.isHeader)
      }
    }
  }

  /// The Backend's conversations under their own header, after the radio's. A Backend
  /// conversation is never merged into a radio one (see `BackendChat`).
  @ViewBuilder
  private func backendSection(referenceDate: Date) -> some View {
    if !backendChats.isEmpty || backendOffline != nil {
      Section {
        if let backendOffline, !backendOffline.offlineRead.isUnlocked || backendChats.isEmpty {
          BackendOfflineShellRow(model: backendOffline)
            .padding(.horizontal, ConversationRowLayout.horizontalPadding)
            .padding(.vertical, ConversationRowLayout.verticalPadding)
        }
        ForEach(Array(backendChats.enumerated()), id: \.element.id) { index, chat in
          let route = ChatRoute.backend(chat)
          Button { onSelect(route) } label: {
            BackendChatRow(chat: chat, referenceDate: referenceDate)
              .padding(.horizontal, ConversationRowLayout.horizontalPadding)
              .padding(.vertical, ConversationRowLayout.verticalPadding)
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(selectedRoute == route ? .isSelected : [])
          .selectedRowHighlight(isSelected: selectedRoute == route)
          if index < backendChats.count - 1 {
            Divider().padding(.leading, Self.rowSeparatorLeadingInset)
          }
        }
      } header: {
        HStack(spacing: 8) {
          Text(L10n.Chats.Chats.Backend.section)
            .meconIdentifier(.chatsBackendHeader)
          if backendOffline != nil {
            Label(L10n.Chats.Chats.Backend.Offline.header, systemImage: "icloud.slash")
              .font(.subheadline)
              .meconIdentifier(.chatsOffline)
          }
        }
        .font(.headline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Self.sectionHeaderHorizontalPadding)
        .padding(.vertical, Self.sectionHeaderVerticalPadding)
        .accessibilityAddTraits(.isHeader)
      }
    }
  }

  private func rows(_ conversations: [Conversation], referenceDate: Date) -> some View {
    ForEach(Array(conversations.enumerated()), id: \.element.id) { index, conversation in
      rowView(conversation, referenceDate: referenceDate)
        .transition(.opacity)
      if index < conversations.count - 1 {
        Divider().padding(.leading, Self.rowSeparatorLeadingInset)
      }
    }
  }

  /// Primes the top conversations serially in two passes so slow network preview
  /// warming never head-of-line blocks local database and bake priming.
  private func prewarmTopConversations() async {
    let ordered = pinnedConversations + otherConversations
    var primedPrimers: [ChatTimelinePrimer] = []
    for conversation in ordered.prefix(ChatCoordinatorRegistry.defaultCapacity) {
      guard !Task.isCancelled else { return }
      if let primer = await warmLocally(conversation) {
        primedPrimers.append(primer)
      }
    }
    for primer in primedPrimers {
      guard !Task.isCancelled else { return }
      await primer.prewarmRecentPreviews()
    }
  }

  /// Runs local populate + bake priming for one conversation. Rooms have no
  /// coordinator; skipped.
  private func warmLocally(_ conversation: Conversation) async -> ChatTimelinePrimer? {
    guard let conversationType = ChatRoute(conversation: conversation).chatConversationType else { return nil }
    return await appState.primeConversation(
      conversationType,
      envInputs: appState.chatEnvInputs(
        for: conversationType,
        themeID: theme.id,
        isDark: colorScheme == .dark,
        isHighContrast: colorSchemeContrast == .increased,
        contentSizeCategory: AppearanceToken.contentSizeCategoryToken(dynamicTypeSize)
      ),
      includePreviewWarming: false
    )
  }

  @ViewBuilder
  private func rowView(_ conversation: Conversation, referenceDate: Date) -> some View {
    let route = ChatRoute(conversation: conversation)
    ConversationSelectionRow(
      conversation: conversation,
      viewModel: viewModel,
      referenceDate: referenceDate,
      isSelected: selectedRoute == route,
      onSelect: { onSelect(route) },
      onDelete: { onDeleteConversation(conversation) }
    )
  }
}

// MARK: - Row Layout

private enum ConversationRowLayout {
  static let horizontalPadding: CGFloat = 16
  static let verticalPadding: CGFloat = 6
}

private struct ConversationRowLabel: View {
  let conversation: Conversation
  let viewModel: ChatViewModel
  let referenceDate: Date

  var body: some View {
    Group {
      switch conversation {
      case let .direct(contact):
        ConversationRow(contact: contact, viewModel: viewModel, referenceDate: referenceDate)
      case let .channel(channel):
        ChannelConversationRow(channel: channel, viewModel: viewModel, referenceDate: referenceDate)
      case let .room(session):
        RoomConversationRow(session: session, viewModel: viewModel, referenceDate: referenceDate)
      }
    }
    .padding(.horizontal, ConversationRowLayout.horizontalPadding)
    .padding(.vertical, ConversationRowLayout.verticalPadding)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(.rect)
  }
}

// MARK: - Extracted Rows

private struct ConversationSelectionRow: View {
  let conversation: Conversation
  let viewModel: ChatViewModel
  let referenceDate: Date
  let isSelected: Bool
  let onSelect: () -> Void
  let onDelete: () -> Void

  private var isDeleting: Bool {
    viewModel.deletingIDs.contains(conversation.id)
  }

  var body: some View {
    Button(action: onSelect) {
      ConversationRowLabel(conversation: conversation, viewModel: viewModel, referenceDate: referenceDate)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .conversationContextMenu(conversation: conversation, viewModel: viewModel, onDelete: onDelete)
    .selectedRowHighlight(isSelected: isSelected)
    .deletingRowOverlay(isDeleting: isDeleting)
    .conversationSwipeActions(conversation: conversation, viewModel: viewModel, onDelete: onDelete)
  }
}
