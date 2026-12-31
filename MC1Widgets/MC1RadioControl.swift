import AppIntents
import SwiftUI
import WidgetKit

/// A Control Center / Action Button button that opens MeshContinuum. A control
/// runs in the widget process with no radio access, so this only foregrounds
/// the app; the live status glance and any send happen once the app is up.
struct MC1RadioControl: ControlWidget {
  static let kind = "io.github.hoejriis.mecon.app.RadioControl"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: OpenRadioStatusIntent()) {
        Label(LocalizedStringResource("intent.openApp.title", table: "MeconIdentity"), systemImage: "antenna.radiowaves.left.and.right")
      }
    }
    .displayName("MeshContinuum")
    .description(LocalizedStringResource("intent.openApp.title", table: "MeconIdentity"))
  }
}
