import MECONReaderAPI
import os
import UIKit

private let logger = Logger(subsystem: "com.mc1", category: "PushAppDelegate")

/// The remote-notification callbacks, which SwiftUI offers only through an app delegate.
/// It touches nothing at launch: `MC1App.init()` keeps its own order.
final class PushAppDelegate: NSObject, UIApplicationDelegate {
  /// Under the about 30 seconds the system allows for a background fetch.
  private static let refreshLimit: Duration = .seconds(25)

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    PushDeviceTokenHolder.shared.token = deviceToken
    MeconBackendModel.shared.nativePush.deviceTokenChanged()
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    logger.error("Remote notification registration failed: \(error.localizedDescription, privacy: .public)")
  }

  func application(
    _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    // Before first unlock the stored session cannot be read, and trying would spend this
    // launch's one restore.
    guard let conversationID = NativePush.conversationID(fromPushPayload: userInfo),
          application.isProtectedDataAvailable
    else {
      completionHandler(.noData)
      return
    }
    let inForeground = application.applicationState == .active
    Task {
      let outcome = await PushRefreshOutcome.bounded(Self.refreshLimit) {
        await MeconBackendModel.shared.refreshForPush(conversationID: conversationID, inForeground: inForeground)
      }
      switch outcome {
      case .refreshed: completionHandler(.newData)
      case .nothing: completionHandler(.noData)
      case .failed: completionHandler(.failed)
      }
    }
  }
}

extension NativePushRegistrar {
  /// The app's registrar: the token APNs gave this launch, asked for through `UIApplication`.
  static func live() -> NativePushRegistrar {
    NativePushRegistrar(
      deviceToken: { PushDeviceTokenHolder.shared.token },
      requestDeviceToken: { UIApplication.shared.registerForRemoteNotifications() }
    )
  }
}
