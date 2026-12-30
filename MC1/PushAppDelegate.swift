import MECONReaderAPI
import UIKit

/// The remote-notification callbacks, which SwiftUI offers only through an app delegate.
/// It touches nothing at launch: `MC1App.init()` keeps its own order.
final class PushAppDelegate: NSObject, UIApplicationDelegate {
  /// Under the about 30 seconds the system allows for a background fetch.
  private static let refreshLimit: Duration = .seconds(25)

  /// The model a push refreshes, and whether the app is in front; tests give their own.
  var model: @MainActor () -> MeconBackendModel = { .shared }
  var isInForeground: @MainActor (UIApplication) -> Bool = { $0.applicationState == .active }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Self.logTokenReceived(deviceToken)
    PushDeviceTokenHolder.shared.token = deviceToken
    MeconBackendModel.shared.nativePush.deviceTokenChanged()
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    MeconLog.appDelegate.error("remote notification registration failed \(MeconLog.describe(error))")
  }

  /// The token by its first 8 characters, never more.
  static func logTokenReceived(_ deviceToken: Data) {
    MeconLog.appDelegate.info("push token received prefix=\(NativePush.hex(deviceToken).prefix(8))")
  }

  /// The refresh a push asks for, within the background budget, with its outcome logged.
  static func refresh(conversationID: String, inForeground: Bool, model: MeconBackendModel) async -> PushRefreshOutcome {
    let outcome = await PushRefreshOutcome.bounded(refreshLimit) {
      await model.refreshForPush(conversationID: conversationID, inForeground: inForeground)
    }
    MeconLog.appDelegate.info("push fetch result=\(outcome.logName) conversation=\(MeconLog.id(conversationID))")
    return outcome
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
      MeconLog.appDelegate.info("push ignored: no conversation id or protected data unavailable")
      completionHandler(.noData)
      return
    }
    let inForeground = isInForeground(application)
    let model = model()
    Task {
      let outcome = await Self.refresh(conversationID: conversationID, inForeground: inForeground,
                                       model: model)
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
