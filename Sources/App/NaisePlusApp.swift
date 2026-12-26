import SwiftUI
import UIKit
import Combine

extension Notification.Name {
  static let naiseReplayWelcome = Self("naiseReplayWelcome")
}

/// Keeps the app portrait-only, except while the fullscreen result preview
/// asks for landscape (16:9). See NaiseOrientation in ContentView.swift.
final class NaiseAppDelegate: NSObject, UIApplicationDelegate {
  @MainActor static var orientationMask: UIInterfaceOrientationMask = .portrait

  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                   completionHandler: @escaping () -> Void) {
    guard identifier == NaiseBackgroundDownloads.identifier else { completionHandler(); return }
    Task { @MainActor in NaiseBackgroundDownloads.shared.attachCompletion(completionHandler) }
  }

  func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
    MainActor.assumeIsolated { NaiseAppDelegate.orientationMask }
  }
}

/// App entry point. Rename this struct to match your app if you like — the
/// `@main` attribute is what matters, not the name.
@main
struct NaisePlusApp: App {
  @UIApplicationDelegateAdaptor(NaiseAppDelegate.self) private var appDelegate
  @AppStorage(NaiseAppearance.storageKey) private var appearanceRaw = NaiseAppearance.system.rawValue

  // The full intro plays once, the first time the app runs after it is installed.
  // The flag is stored on the device, so Force Close and a phone restart open
  // straight into the app; only a reinstall (or Replay Intro in Settings) shows it again.
  @AppStorage("naiseIntroSeenV1") private var introSeen = false
  @State private var showLaunchWelcome = !UserDefaults.standard.bool(forKey: "naiseIntroSeenV1")

  var body: some Scene {
    WindowGroup {
      ZStack {
        ContentView()
          .allowsHitTesting(!showLaunchWelcome)
          .accessibilityHidden(showLaunchWelcome)
        if showLaunchWelcome {
          NaiseIntroView {
            introSeen = true
            withAnimation(.easeOut(duration: 0.22)) { showLaunchWelcome = false }
          }
          .zIndex(1)
          .transition(.opacity)
        }
      }
      .onOpenURL { NaiseShareReturn.handle($0) }
      .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
        if let url = activity.webpageURL { NaiseShareReturn.handle(url) }
      }
      .preferredColorScheme((NaiseAppearance(rawValue: appearanceRaw) ?? .system).colorScheme)
    }
  }
}
