import MECONReaderAPI
import SwiftUI

/// One contact or channel change and its state, with the one follow-up that may help:
/// "Try Again" posts a change with no answer once more with the same key, "Check Again"
/// reads an accepted change still open. Nothing is sent again by itself.
struct MeconBackendWriteRow: View {
  let write: BackendWrite
  let checkAgain: @MainActor (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(write.titleText)
      HStack(spacing: 6) {
        if write.outcome == .sending {
          ProgressView().controlSize(.mini)
        }
        Text(write.statusText)
          .foregroundStyle(write.isDone ? Color.primary : Color.secondary)
          .meconIdentifier(.writesStatus, item: write.id)
        if write.canTryAgain {
          Button(L10n.Settings.MeconBackend.Writes.tryAgain) { checkAgain(write.id) }
            .buttonStyle(.borderless)
            .meconIdentifier(.writesTryAgain, item: write.id)
        } else if write.canCheckAgain {
          Button(L10n.Settings.MeconBackend.Writes.checkAgain) { checkAgain(write.id) }
            .buttonStyle(.borderless)
            .meconIdentifier(.writesCheckAgain, item: write.id)
        }
      }
      .font(.caption)
    }
    .accessibilityElement(children: .contain)
    .meconIdentifier(.writesRow, item: write.id)
  }
}

/// The changes of one kind made as one identity, newest first, at the top of a list so a
/// change's state is in view right after it is made.
struct MeconBackendWritesSection: View {
  @Environment(\.appTheme) private var theme
  let writes: [BackendWrite]
  let checkAgain: @MainActor (String) -> Void

  var body: some View {
    if !writes.isEmpty {
      Section {
        ForEach(writes.reversed()) { write in
          MeconBackendWriteRow(write: write, checkAgain: checkAgain)
        }
      } header: {
        Text(L10n.Settings.MeconBackend.Writes.Changes.header)
      } footer: {
        Text(L10n.Settings.MeconBackend.Writes.Changes.footer)
      }
      .themedRowBackground(theme)
    }
  }
}

/// Why the lists are read-only, when they are.
struct MeconBackendReadOnlyNote: View {
  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let identityID: String

  var body: some View {
    if !model.canWrite(as: identityID) {
      Section {
        Text(model.offersWrites ? L10n.Settings.MeconBackend.Writes.identityReadOnly : L10n.Settings.MeconBackend.Writes.notOffered)
          .foregroundStyle(.secondary)
          .meconIdentifier(.writesReadOnly)
      }
      .themedRowBackground(theme)
    }
  }
}
