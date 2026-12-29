import SwiftUI

/// The in-app camera scanner for a Deployment invitation QR code. It reuses the app's VisionKit QR scanner and hands the code's
/// text, unread, to `onScan`; the invitation parser decides what it is. The camera is the one the app already asks for (its usage
/// text is in Info.plist).
struct InvitationScannerView: View {
  let onScan: (String) -> Void
  let onCancel: () -> Void
  @State private var cameraDenied = false

  var body: some View {
    NavigationStack {
      Group {
        if cameraDenied {
          ContentUnavailableView(
            L10n.Settings.MeconBackend.Join.Scanner.title, systemImage: "camera",
            description: Text(L10n.Settings.MeconBackend.Join.Scanner.denied)
          )
          .meconIdentifier(.scannerDenied)
        } else if QRDataScannerView.isSupported, QRDataScannerView.isAvailable {
          QRDataScannerView { payload in
            onScan(payload)
          } onPermissionDenied: {
            cameraDenied = true
          }
          .ignoresSafeArea()
          .meconIdentifier(.scannerCamera)
        } else {
          ContentUnavailableView(
            L10n.Settings.MeconBackend.Join.Scanner.title, systemImage: "qrcode.viewfinder",
            description: Text(L10n.Settings.MeconBackend.Join.Scanner.unavailable)
          )
          .meconIdentifier(.scannerUnavailable)
        }
      }
      .navigationTitle(L10n.Settings.MeconBackend.Join.Scanner.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.Settings.MeconBackend.Join.Scanner.cancel, action: onCancel)
            .meconIdentifier(.scannerCancel)
        }
      }
    }
  }
}
