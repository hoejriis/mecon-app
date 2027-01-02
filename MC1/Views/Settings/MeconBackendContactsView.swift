import MECONReaderAPI
import SwiftUI

/// The Backend's contacts of one identity, with adding and removing them on the identity's
/// Companion through the Backend. Separate from the radio's own Contacts: nothing here
/// goes over Bluetooth, and a radio edit never becomes a Backend change.
struct MeconBackendContactsView: View {
  private typealias Strings = L10n.Settings.MeconBackend.Contacts

  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let identityID: String
  @State private var keyText = ""
  @State private var nameText = ""
  @State private var linkText = ""

  private var contacts: [MECONReaderAPI.Contact] {
    (model.snapshot?.contacts ?? []).sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
  }

  private var state: ListReadState {
    model.snapshot?.contactsState ?? .loaded
  }

  private var writable: Bool {
    model.canWrite(as: identityID)
  }

  var body: some View {
    List {
      MeconBackendReadOnlyNote(model: model, identityID: identityID)
      MeconBackendWritesSection(
        writes: model.writes(as: identityID).filter { $0.kind == .contactAdd || $0.kind == .contactRemove },
        checkAgain: { model.checkWriteAgain($0) }
      )

      Section {
        if contacts.isEmpty, state == .loaded {
          Text(Strings.empty).foregroundStyle(.secondary)
            .meconIdentifier(.contactsEmpty)
        }
        ForEach(contacts) { contact in
          NavigationLink {
            MeconBackendContactView(model: model, identityID: identityID, contactID: contact.id)
          } label: {
            MeconBackendContactRow(contact: contact, starIsRowValue: true)
          }
          .meconIdentifier(.contactsRow, item: contact.id)
          // The row merges its children, and the star has no text.
          .meconValue(contact.favourite == true ? .favourite : nil)
          .swipeActions {
            if writable {
              Button(Strings.Companion.remove, role: .destructive) {
                model.removeContact(contact.id, title: contact.displayName, as: identityID)
              }
              .meconIdentifier(.contactsSwipeRemove, item: contact.id)
            }
          }
        }
        // The list is not whole yet, so what is missing from it is not known.
        switch state {
        case .loading:
          Text(Strings.loading).foregroundStyle(.secondary)
            .meconIdentifier(.contactsLoading)
        case .failed:
          Text(Strings.failed).foregroundStyle(.secondary)
            .meconIdentifier(.contactsFailed)
          Button(L10n.Settings.MeconBackend.Sync.retry) {
            Task { await model.loadContacts() }
          }
          .meconIdentifier(.contactsRetry)
        case .loaded:
          EmptyView()
        }
      } header: {
        Text(L10n.Settings.MeconBackend.Writes.contacts)
      }
      .themedRowBackground(theme)

      if writable {
        addSection
      }
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.MeconBackend.Writes.contacts)
    .navigationBarTitleDisplayMode(.inline)
  }

  private var addSection: some View {
    Section {
      TextField(Strings.Add.keyPlaceholder, text: $keyText)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.body.monospaced())
        .meconIdentifier(.contactsKey)
      TextField(Strings.Add.namePlaceholder, text: $nameText)
        .meconIdentifier(.contactsName)
      Button(Strings.Add.byKey) {
        guard let source = Self.keySource(key: keyText, name: nameText) else { return }
        model.addContact(source, title: nameText.trimmingCharacters(in: .whitespacesAndNewlines), as: identityID)
        keyText = ""
        nameText = ""
      }
      .disabled(Self.keySource(key: keyText, name: nameText) == nil)
      .meconIdentifier(.contactsAddByKey)
      TextField(Strings.Add.linkPlaceholder, text: $linkText)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .meconIdentifier(.contactsLink)
      Button(Strings.Add.byLink) {
        let link = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...512).contains(link.count) else { return }
        model.addContact(.link(link), title: Strings.Add.linkTitle, as: identityID)
        linkText = ""
      }
      .disabled(!(1...512).contains(linkText.trimmingCharacters(in: .whitespacesAndNewlines).count))
      .meconIdentifier(.contactsAddByLink)
    } header: {
      Text(Strings.Add.header)
    }
    .themedRowBackground(theme)
  }

  /// A full public key (64 hex digits, any case) and a name of 1 to 32 UTF-8 bytes.
  static func keySource(key: String, name: String) -> ContactSource? {
    let key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          (1...32).contains(name.utf8.count)
    else { return nil }
    return .publicKey(key, name: name)
  }
}

/// A contact's name, the user's own label and the favourite mark.
struct MeconBackendContactRow: View {
  let contact: MECONReaderAPI.Contact
  /// The list row says it as its value, so the mark is not read a second time.
  var starIsRowValue = false

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Text(contact.displayName)
        if contact.favourite == true {
          Image(systemName: "star.fill")
            .foregroundStyle(.yellow)
            .accessibilityLabel(L10n.Settings.MeconBackend.Contacts.favourite)
            .meconIdentifier(.contactsFavourite)
            .accessibilityHidden(starIsRowValue)
        }
      }
      if let label = contact.label {
        Text(label)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}

/// One Backend contact: the user's own label and favourite, and adding it to or removing
/// it from the identity's Companion.
struct MeconBackendContactView: View {
  private typealias Strings = L10n.Settings.MeconBackend.Contacts

  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let identityID: String
  let contactID: String
  @State private var labelText = ""

  private var contact: MECONReaderAPI.Contact? {
    model.snapshot?.contacts.first { $0.id == contactID }
  }

  var body: some View {
    List {
      MeconBackendReadOnlyNote(model: model, identityID: identityID)
      MeconBackendWritesSection(
        writes: model.writes(as: identityID).filter { $0.targetID == contactID && ($0.kind == .contactAdd || $0.kind == .contactRemove) },
        checkAgain: { model.checkWriteAgain($0) }
      )
      if let contact {
        Section {
          MeconBackendContactRow(contact: contact)
          LabeledContent(Strings.keyPrefix, value: contact.publicKeyPrefix)
            .font(.caption.monospaced())
            .meconIdentifier(.contactKeyPrefix)
          if let edit = model.contactEdits[contactID] {
            editState(edit)
          }
          if model.offersWrites {
            labelControls(contact)
          }
        } header: {
          Text(Strings.Label.header)
        }
        .themedRowBackground(theme)

        if model.canWrite(as: identityID) {
          Section {
            Button(Strings.Companion.add) {
              model.addContact(.contact(id: contact.id), title: contact.displayName, as: identityID)
            }
            .meconIdentifier(.contactAdd)
            Button(Strings.Companion.remove, role: .destructive) {
              model.removeContact(contact.id, title: contact.displayName, as: identityID)
            }
            .meconIdentifier(.contactRemove)
          } header: {
            Text(Strings.Companion.header)
          }
          .themedRowBackground(theme)
        }
      }
    }
    .themedCanvas(theme)
    .navigationTitle(contact?.displayName ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { labelText = contact?.label ?? "" }
  }

  @ViewBuilder
  private func labelControls(_ contact: MECONReaderAPI.Contact) -> some View {
    let saving = model.contactEdits[contactID] == .saving
    TextField(Strings.Label.placeholder, text: $labelText)
      .meconIdentifier(.contactLabel)
    Button(Strings.Label.save) {
      let text = labelText.trimmingCharacters(in: .whitespacesAndNewlines)
      Task { await model.editContact(contactID, label: .set(text), favourite: nil) }
    }
    .disabled(saving || !Self.isValidLabel(labelText) || labelText.trimmingCharacters(in: .whitespacesAndNewlines) == contact.label)
    .meconIdentifier(.contactLabelSave)
    if contact.label != nil {
      Button(Strings.Label.clear) {
        labelText = ""
        Task { await model.editContact(contactID, label: .clear, favourite: nil) }
      }
      .disabled(saving)
      .meconIdentifier(.contactLabelClear)
    }
    Button(contact.favourite == true ? Strings.Label.unmarkFavourite : Strings.Label.markFavourite) {
      Task { await model.editContact(contactID, label: nil, favourite: contact.favourite != true) }
    }
    .disabled(saving)
    .meconIdentifier(.contactFavouriteToggle)
  }

  @ViewBuilder
  private func editState(_ edit: BackendContactEdit) -> some View {
    switch edit {
    case .saving:
      editText(Text(Strings.Label.saving).foregroundStyle(.secondary))
    case .saved:
      editText(Text(Strings.Label.saved).foregroundStyle(.secondary))
    case let .refused(refusal):
      editText(Text(refusal.text).foregroundStyle(.red))
      if refusal == .revisionConflict {
        reloadButton
      }
    case .notConfirmed:
      editText(Text(Strings.Label.notConfirmed).foregroundStyle(.secondary))
      reloadButton
    }
  }

  private func editText(_ text: some View) -> some View {
    text
      .meconIdentifier(.contactEditState)
  }

  private var reloadButton: some View {
    Button(Strings.Label.reload) {
      Task {
        await model.reloadContact(contactID)
        labelText = contact?.label ?? ""
      }
    }
    .meconIdentifier(.contactReload)
  }

  /// Not empty after trimming, at most 64 UTF-8 bytes.
  static func isValidLabel(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty && trimmed.utf8.count <= 64
  }
}
