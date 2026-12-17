import MC1Services
import SwiftUI

struct ChatsSplitSidebarContent: View {
  let viewModel: ChatViewModel
  let filteredPinned: [Conversation]
  let filteredOthers: [Conversation]
  var backendChats: [BackendChat] = []
  var hasBackendChats = false
  var backendOffline: MeconBackendModel?
  let emptyStateMessage: (title: String, description: String, systemImage: String)
  let hasLoadedOnce: Bool
  let selectedRoute: ChatRoute?

  @Binding var selectedFilter: ChatFilter
  @Binding var searchText: String
  @Binding var showingNewChat: Bool
  @Binding var showingChannelOptions: Bool

  let onSelect: (ChatRoute) -> Void
  let onDeleteConversation: (Conversation) -> Void
  let onAnnounceOfflineStateIfNeeded: () -> Void
  var isNothingConnected = false
  var onSignIn: (() -> Void)?
  var onPairRadio: (() -> Void)?
  var globalSearchState: GlobalChatSearchState?
  var onSelectMessageHit: ((GlobalMessageSearchHit) -> Void)?

  var body: some View {
    ConversationListContent(
      viewModel: viewModel,
      pinnedConversations: filteredPinned,
      otherConversations: filteredOthers,
      backendChats: backendChats,
      hasBackendChats: hasBackendChats,
      backendOffline: backendOffline,
      selectedFilter: $selectedFilter,
      searchText: searchText,
      hasLoadedOnce: hasLoadedOnce,
      emptyStateMessage: emptyStateMessage,
      selectedRoute: selectedRoute,
      onSelect: onSelect,
      onDeleteConversation: onDeleteConversation,
      isNothingConnected: isNothingConnected,
      onSignIn: onSignIn,
      onPairRadio: onPairRadio,
      globalSearchState: globalSearchState,
      onSelectMessageHit: onSelectMessageHit
    )
    .modifier(ChatsListModifiers(
      viewModel: viewModel,
      searchText: $searchText,
      showingNewChat: $showingNewChat,
      showingChannelOptions: $showingChannelOptions,
      onAnnounceOfflineStateIfNeeded: onAnnounceOfflineStateIfNeeded
    ))
    .onChange(of: selectedRoute) { oldValue, _ in
      if oldValue != nil {
        viewModel.requestConversationReload()
      }
    }
  }
}
