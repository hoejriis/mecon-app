@testable import MC1
import SwiftUI
import Testing

@MainActor
@Suite("AppTheme environment")
struct AppThemeEnvironmentTests {
  @Test
  func `the default appTheme environment value is Theme.meshContinuum`() {
    let values = EnvironmentValues()
    #expect(values.appTheme.id == Theme.meshContinuum.id)
  }
}
