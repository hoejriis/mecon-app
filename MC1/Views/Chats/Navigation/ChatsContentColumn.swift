import MC1Services
import MECONReaderAPI
import SwiftUI

/// Conversation list for the Chats split. Search, filter, and sheet state live
/// here so they survive column collapse. Selection is `chatsSelectedRoute`.
struct ChatsContentColumn: View {
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var colorSchemeContrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let viewModel: ChatViewModel
  /// The MECON Backend account whose conversations are listed beside the radio's.
  var backendModel: MeconBackendModel = .shared

  @State private var searchText = ""
  @State private var selectedFilter: ChatFilter = .all
  @State private var showingNewChat = false
  @State private var showingChannelOptions = false
  @State private var showingDeviceSelection = false

  @State private var roomToAuthenticate: RemoteNodeSessionDTO?
  @State private var roomToDelete: RemoteNodeSessionDTO?
  @State private var showRoomDeleteAlert = false
  @State private var showChannelDeleteFailed = false
  @State private var channelDeleteFailure: ChatConversationActions.Failure?
  @State private var newChatContact: ContactDTO?
  @State private var newChannel: ChannelDTO?
  @State private var globalSearchState = GlobalChatSearchState()
  @State private var hitResolutionTask: Task<Void, Never>?

  private var filteredPinned: [Conversation] {
    viewModel.pinnedConversations.filtered(by: selectedFilter, searchText: searchText)
  }

  private var filteredOthers: [Conversation] {
    viewModel.unpinnedConversations.filtered(by: selectedFilter, searchText: searchText)
  }

  private var filteredBackend: [BackendChat] {
    backendModel.chats.filtered(by: selectedFilter, searchText: searchText)
  }

  /// A paired radio that is switched off or out of range, with nothing stored for it: the list
  /// says so instead of offering "start a conversation". A connection in progress is not this state.
  private var showsRadioNotConnected: Bool {
    appState.offlineDataStore != nil && appState.connectionState == .disconnected
  }

  private var emptyStateMessage: (title: String, description: String, systemImage: String) {
    switch selectedFilter {
    case .all where showsRadioNotConnected:
      (
        L10n.Chats.Chats.EmptyState.RadioNotConnected.title,
        L10n.Chats.Chats.EmptyState.RadioNotConnected.description,
        "antenna.radiowaves.left.and.right.slash"
      )
    case .all:
      (L10n.Chats.Chats.EmptyState.NoConversations.title, L10n.Chats.Chats.EmptyState.NoConversations.description, "message")
    case .unread:
      (L10n.Chats.Chats.EmptyState.NoUnread.title, L10n.Chats.Chats.EmptyState.NoUnread.description, "checkmark.circle")
    case .directMessages:
      (L10n.Chats.Chats.EmptyState.NoDirectMessages.title, L10n.Chats.Chats.EmptyState.NoDirectMessages.description, "person")
    case .channels:
      (L10n.Chats.Chats.EmptyState.NoChannels.title, L10n.Chats.Chats.EmptyState.NoChannels.description, "number")
    case .rooms:
      (L10n.Chats.Chats.EmptyState.NoRooms.title, L10n.Chats.Chats.EmptyState.NoRooms.description, "door.left.hand.open")
    }
  }

  /// No radio paired or connected and no Backend account signed in: nothing can fill the list.
  /// Waits for the launch's session restore, so a signed-in user never sees it flash.
  private var isNothingConnected: Bool {
    guard backendModel.hasRestored else { return false }
    guard appState.connectedDevice == nil, appState.connectionManager.lastConnectedDeviceID == nil else { return false }
    if case .signedIn = backendModel.state { return false }
    return true
  }

  private var actions: ChatListActions {
    ChatListActions(
      viewModel: viewModel,
      appState: appState,
      roomToDelete: $roomToDelete,
      showRoomDeleteAlert: $showRoomDeleteAlert,
      channelDeleteFailure: $channelDeleteFailure,
      showChannelDeleteFailed: $showChannelDeleteFailed,
      roomToAuthenticate: $roomToAuthenticate,
      clearNavigationIfActive: clearNavigationIfActive
    )
  }

  var body: some View {
    ChatsSplitSidebarContent(
      viewModel: viewModel,
      filteredPinned: filteredPinned,
      filteredOthers: filteredOthers,
      backendChats: filteredBackend,
      hasBackendChats: !backendModel.chats.isEmpty,
      backendOffline: backendModel.showsOfflineShell ? backendModel : nil,
      emptyStateMessage: emptyStateMessage,
      hasLoadedOnce: viewModel.hasLoadedOnce,
      selectedRoute: appState.navigation.chatsSelectedRoute,
      selectedFilter: $selectedFilter,
      searchText: $searchText,
      showingNewChat: $showingNewChat,
      showingChannelOptions: $showingChannelOptions,
      onSelect: { navigate(to: $0) },
      onDeleteConversation: actions.handleDeleteConversation,
      onAnnounceOfflineStateIfNeeded: actions.announceOfflineStateIfNeeded,
      isNothingConnected: isNothingConnected,
      onSignIn: { appState.navigation.navigateToSetting(.meconBackend) },
      onPairRadio: { showingDeviceSelection = true },
      globalSearchState: globalSearchState,
      onSelectMessageHit: handleSelectMessageHit
    )
    .task {
      globalSearchState.configure(
        dataStore: { appState.offlineDataStore },
        currentRadioID: { appState.currentRadioID }
      )
      if !searchText.isEmpty {
        globalSearchState.updateSearch(queryText: searchText, filter: selectedFilter)
      }
      if let route = appState.navigation.chatsSelectedRoute {
        prefetch(route)
      }
      actions.consumePendingRoomAuthentication()
    }
    .task {
      // Restores a configured Backend account and starts its sync; nothing without one.
      await backendModel.loadIfNeeded()
      // A returning network ends offline mode by itself; it does nothing while online.
      if backendModel === MeconBackendModel.shared { backendModel.startNetworkMonitoring() }
      // A Deployment joined in an earlier run follows its endpoints again.
      if backendModel === MeconBackendModel.shared { await DeploymentJoin.shared.resumeIfEnrolled() }
    }
    .onChange(of: backendModel.chats) { _, chats in
      appState.navigation.refreshBackendSelection(from: chats)
    }
    .onChange(of: searchText) { _, newValue in
      if !newValue.isEmpty, selectedFilter == .unread {
        selectedFilter = .all
      } else {
        globalSearchState.updateSearch(queryText: newValue, filter: selectedFilter)
      }
    }
    .onChange(of: selectedFilter) { _, newFilter in
      if !searchText.isEmpty {
        globalSearchState.updateSearch(queryText: searchText, filter: newFilter)
      }
    }
    .onChange(of: appState.navigation.pendingRoomAuthentication) { _, _ in
      actions.consumePendingRoomAuthentication()
    }
    .onChange(of: appState.navigation.chatsSelectedRoute) { _, newRoute in
      if let newRoute {
        let matchesPendingTarget = appState.navigation.pendingScrollTarget?.matches(
          kind: newRoute.kind,
          conversationID: newRoute.conversationID
        ) ?? false
        if !matchesPendingTarget {
          prefetch(newRoute)
        }
      }
    }
    .onChange(of: viewModel.snapshotGeneration) { _, _ in
      refreshOpenChat()
    }
    .onChange(of: viewModel.retainingDirectContactIDs) { _, _ in
      refreshOpenChat()
    }
    .onChange(of: appState.connectedDevice?.radioID) { _, _ in
      dismissStaleRoomAuthentication()
    }
    .onChange(of: appState.currentRadioID) { _, _ in
      dismissStaleRoomAuthentication()
      globalSearchState.handleRadioChanged()
    }
    .onDisappear {
      hitResolutionTask?.cancel()
      globalSearchState.cancel()
    }
    .sheet(isPresented: $showingDeviceSelection, onDismiss: {
      appState.handleDeviceSelectionSheetDismissed()
    }) {
      DeviceSelectionSheet()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    .modifier(ChatsConversationSheets(
      viewModel: viewModel,
      showingNewChat: $showingNewChat,
      showingChannelOptions: $showingChannelOptions,
      roomToAuthenticate: $roomToAuthenticate,
      roomToDelete: $roomToDelete,
      showRoomDeleteAlert: $showRoomDeleteAlert,
      channelDeleteFailure: $channelDeleteFailure,
      showChannelDeleteFailed: $showChannelDeleteFailed,
      newChatContact: $newChatContact,
      newChannel: $newChannel,
      navigate: { navigate(to: $0) },
      deleteChannelConversation: actions.deleteChannelConversation,
      deleteRoom: actions.deleteRoom
    ))
  }

  private func refreshOpenChat() {
    appState.navigation.refreshChatsSelection(
      from: viewModel.allConversations,
      retainingDirectContactIDs: viewModel.retainingDirectContactIDs
    )
  }

  private func navigate(to route: ChatRoute) {
    if case let .room(session) = route, !session.isConnected {
      appState.navigation.navigateToRoom(with: session)
      return
    }

    appState.navigation.selectChatsRoot(route)
  }

  private func prefetch(_ route: ChatRoute) {
    guard let conversation = route.chatConversationType else { return }
    appState.prefetchConversation(
      conversation,
      envInputs: appState.chatEnvInputs(
        for: conversation,
        themeID: theme.id,
        isDark: colorScheme == .dark,
        isHighContrast: colorSchemeContrast == .increased,
        contentSizeCategory: AppearanceToken.contentSizeCategoryToken(dynamicTypeSize)
      )
    )
  }

  private func clearNavigationIfActive(_ route: ChatRoute) {
    if appState.navigation.chatsSelectedRoute == route {
      appState.navigation.setChatsRoute(nil)
    }
  }

  private func dismissStaleRoomAuthentication() {
    guard let session = roomToAuthenticate else { return }
    guard ChatsRadioScopedSheets.shouldKeepRoomAuth(
      sessionRadioID: session.radioID,
      currentRadioID: appState.currentRadioID,
      hasConnectedDevice: appState.connectedDevice != nil
    ) else {
      roomToAuthenticate = nil
      return
    }
  }

  private func handleSelectMessageHit(_ hit: GlobalMessageSearchHit) {
    hitResolutionTask?.cancel()
    let tokens = globalSearchState.queryTokens
    let expectedRadioID = appState.currentRadioID

    if let conversation = GlobalSearchHitNavigation.cachedConversation(for: hit, in: viewModel) {
      GlobalSearchHitNavigation.navigate(
        to: conversation,
        hit: hit,
        tokens: tokens,
        navigation: appState.navigation
      )
      return
    }

    guard let expectedRadioID, let dataStore = appState.offlineDataStore else { return }
    hitResolutionTask = Task { @MainActor in
      let resolved = await GlobalSearchHitNavigation.fetchConversation(
        for: hit,
        radioID: expectedRadioID,
        dataStore: dataStore
      )
      guard !Task.isCancelled, appState.currentRadioID == expectedRadioID, let resolved else { return }
      GlobalSearchHitNavigation.navigate(
        to: resolved,
        hit: hit,
        tokens: tokens,
        navigation: appState.navigation
      )
    }
  }
}
