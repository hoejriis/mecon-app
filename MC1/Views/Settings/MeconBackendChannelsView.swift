import MECONReaderAPI
import SwiftUI

/// The Backend's channels of one identity: joining from the catalogue, by invite or by
/// name and key, leaving, and creating invites, all through the Backend to the identity's
/// Companion. Separate from the radio's own Channels. A channel key typed here is sent once
/// and never shown again.
struct MeconBackendChannelsView: View {
  private typealias Strings = L10n.Settings.MeconBackend.Channels

  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let identityID: String
  @State private var inviteText = ""
  @State private var nameText = ""
  @State private var keyText = ""
  /// The private channel whose visible Leave button was tapped, waiting for confirmation.
  @State private var leaving: MECONReaderAPI.Channel?

  private var channels: [MECONReaderAPI.Channel] {
    (model.snapshot?.channels ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  private var writable: Bool {
    model.canWrite(as: identityID)
  }

  var body: some View {
    List {
      MeconBackendReadOnlyNote(model: model, identityID: identityID)
      MeconBackendWritesSection(
        writes: model.writes(as: identityID).filter { $0.kind == .channelAdd || $0.kind == .channelLeave },
        checkAgain: { model.checkWriteAgain($0) }
      )
      if writable {
        catalogueSection
      }

      Section {
        if channels.isEmpty {
          Text(Strings.empty).foregroundStyle(.secondary)
            .meconIdentifier(.channelsEmpty)
        }
        ForEach(channels) { channel in
          channelRow(channel)
        }
      } header: {
        Text(L10n.Settings.MeconBackend.Writes.channels)
      } footer: {
        if model.offersWrites, channels.contains(where: { $0.canShare == true }) {
          Text(Strings.Invite.note)
        }
      }
      .themedRowBackground(theme)

      if writable {
        joinByInviteSection
        joinByKeySection
      }
    }
    .themedCanvas(theme)
    .confirmationDialog(
      leaving.map { L10n.Settings.MeconBackend.Writes.Kind.leaveChannel($0.name) } ?? "",
      isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
      titleVisibility: .visible,
      presenting: leaving
    ) { channel in
      Button(Strings.leave, role: .destructive) {
        model.leaveChannel(channel.id, title: channel.name, as: identityID)
      }
      .meconIdentifier(.channelsLeaveConfirm)
      Button(L10n.Localizable.Common.cancel, role: .cancel) {}
        .meconIdentifier(.channelsLeaveCancel)
    }
    .navigationTitle(L10n.Settings.MeconBackend.Writes.channels)
    .navigationBarTitleDisplayMode(.inline)
    .task {
      if model.offersWrites { await model.loadCatalogue() }
    }
  }

  private func channelRow(_ channel: MECONReaderAPI.Channel) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(channel.name)
          .meconIdentifier(.channelsName, item: channel.id)
        Spacer()
        Text(channel.visibility == .public ? Strings.public : Strings.private)
          .font(.caption)
          .foregroundStyle(.secondary)
          .meconIdentifier(.channelsVisibility, item: channel.id)
      }
      if model.offersWrites, channel.canShare == true {
        inviteControls(channel)
      }
      if Self.offersLeave(channel, writable: writable) {
        Button(Strings.leave, role: .destructive) {
          leaving = channel
        }
        .buttonStyle(.borderless)
        .meconIdentifier(.channelsLeave, item: channel.id)
      }
    }
    .swipeActions {
      if Self.offersLeave(channel, writable: writable) {
        Button(Strings.leave, role: .destructive) {
          model.leaveChannel(channel.id, title: channel.name, as: identityID)
        }
        .meconIdentifier(.channelsSwipeLeave, item: channel.id)
      }
    }
  }

  /// Only a private channel can be left, and only while this identity may write. The visible
  /// button (which asks for confirmation) and the swipe shortcut share this rule; public
  /// channels offer neither.
  nonisolated static func offersLeave(_ channel: MECONReaderAPI.Channel, writable: Bool) -> Bool {
    writable && channel.visibility == .private
  }

  @ViewBuilder
  private func inviteControls(_ channel: MECONReaderAPI.Channel) -> some View {
    let state = model.invites[channel.id]
    Button(Strings.Invite.create) {
      Task { await model.createInvite(channelID: channel.id) }
    }
    .buttonStyle(.borderless)
    .disabled(state == .creating)
    .meconIdentifier(.channelsInviteCreate, item: channel.id)
    switch state {
    case .creating?:
      inviteState(Text(Strings.Invite.creating).font(.caption).foregroundStyle(.secondary), channel.id)
    case let .created(invite)?:
      inviteState(
        Text(Strings.Invite.created(invite.expiresAt.date.formatted(date: .abbreviated, time: .shortened), invite.maxUses))
          .font(.caption)
          .foregroundStyle(.secondary),
        channel.id
      )
      Text(invite.invite)
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .meconIdentifier(.channelsInviteCode, item: channel.id)
      ShareLink(item: invite.invite) {
        Text(Strings.Invite.share)
      }
      .buttonStyle(.borderless)
      .meconIdentifier(.channelsInviteShare, item: channel.id)
    case let .refused(refusal)?:
      inviteState(Text(refusal.text).font(.caption).foregroundStyle(.red), channel.id)
    case .notConfirmed?:
      inviteState(Text(Strings.Invite.notConfirmed).font(.caption).foregroundStyle(.secondary), channel.id)
    case nil:
      EmptyView()
    }
  }

  private func inviteState(_ text: some View, _ channelID: String) -> some View {
    text
      .meconIdentifier(.channelsInviteState, item: channelID)
  }

  private func catalogueState(_ text: some View) -> some View {
    text
      .meconIdentifier(.channelsCatalogueState)
  }

  private var catalogueSection: some View {
    Section {
      switch model.catalogue {
      case .loading?, nil:
        catalogueState(Text(Strings.Join.loading).foregroundStyle(.secondary))
      case .failed?:
        catalogueState(Text(Strings.Join.failed).foregroundStyle(.secondary))
      case let .loaded(entries)?:
        let open = entries.filter { !$0.joined }
        if open.isEmpty {
          catalogueState(Text(Strings.Join.empty).foregroundStyle(.secondary))
        }
        ForEach(open, id: \.id) { entry in
          HStack {
            Text(entry.name)
              .meconIdentifier(.channelsCatalogueEntry, item: entry.id)
            Spacer()
            Button(Strings.Join.join) {
              model.joinChannel(.catalogue(channelID: entry.id), title: entry.name, as: identityID)
            }
            .buttonStyle(.borderless)
            .meconIdentifier(.channelsCatalogueJoin, item: entry.id)
          }
        }
      }
    } header: {
      Text(Strings.Join.header)
    }
    .themedRowBackground(theme)
  }

  private var joinByInviteSection: some View {
    Section {
      TextField(Strings.Join.invitePlaceholder, text: $inviteText)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .meconIdentifier(.channelsInvite)
      Button(Strings.Join.byInvite) {
        let invite = inviteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...512).contains(invite.count) else { return }
        model.joinChannel(.invite(invite), title: Strings.Join.inviteTitle, as: identityID)
        inviteText = ""
      }
      .disabled(!(1...512).contains(inviteText.trimmingCharacters(in: .whitespacesAndNewlines).count))
      .meconIdentifier(.channelsJoinByInvite)
    }
    .themedRowBackground(theme)
  }

  private var joinByKeySection: some View {
    Section {
      TextField(Strings.Join.namePlaceholder, text: $nameText)
        .meconIdentifier(.channelsJoinName)
      SecureField(Strings.Join.keyPlaceholder, text: $keyText)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .meconIdentifier(.channelsJoinKey)
      Button(Strings.Join.byKey) {
        guard let source = Self.keySource(name: nameText, key: keyText) else { return }
        model.joinChannel(source, title: nameText.trimmingCharacters(in: .whitespacesAndNewlines), as: identityID)
        nameText = ""
        keyText = ""
      }
      .disabled(Self.keySource(name: nameText, key: keyText) == nil)
      .meconIdentifier(.channelsJoinByKey)
    } footer: {
      Text(Strings.Join.keyFooter)
    }
    .themedRowBackground(theme)
  }

  /// A name of 1 to 32 UTF-8 bytes and a 16-byte key as 32 hex digits (any case).
  static func keySource(name: String, key: String) -> ChannelSource? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard (1...32).contains(name.utf8.count), key.utf8.count == 32,
          key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    return .key(name: name, key: key)
  }
}
