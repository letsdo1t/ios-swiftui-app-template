import SwiftUI

/// App entry point. Rename this struct to match your app if you like — the
/// `@main` attribute is what matters, not the name.
@main
struct NaisePlusApp: App {
  @AppStorage(NaiseAppearance.storageKey) private var appearanceRaw = NaiseAppearance.system.rawValue

  var body: some Scene {
    WindowGroup {
      ContentView()
        .preferredColorScheme((NaiseAppearance(rawValue: appearanceRaw) ?? .system).colorScheme)
    }
  }
}
