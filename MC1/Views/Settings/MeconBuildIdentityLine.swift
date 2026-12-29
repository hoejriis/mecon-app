import SwiftUI
import UIKit

/// The build identity line under the version and build in the Settings footer.
struct MeconBuildIdentityLine: View {
  var model: MeconBackendModel = .shared

  var body: some View {
    let line = BuildIdentity.current(model: model).line
    Text(line)
      .multilineTextAlignment(.center)
      .textSelection(.enabled)
      .contextMenu {
        Button {
          UIPasteboard.general.string = line
        } label: {
          Label(L10n.Settings.PublicKey.copy, systemImage: "doc.on.doc")
        }
      }
      .accessibilityIdentifier("mecon.buildIdentity")
      // The host is known only once the stored session has been restored.
      .task { await model.loadIfNeeded() }
  }
}
