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

  @AppStorage("naiseOnboardingCompletedV1") private var onboardingCompleted = false
  @State private var showLaunchWelcome = true

  var body: some Scene {
    WindowGroup {
      Group {
        if onboardingCompleted {
          ZStack {
            ContentView()
              .allowsHitTesting(!showLaunchWelcome)
              .accessibilityHidden(showLaunchWelcome)
            if showLaunchWelcome {
              NaiseLaunchWelcome { showLaunchWelcome = false }
                .zIndex(1)
                .transition(.opacity)
            }
          }
          .onReceive(NotificationCenter.default.publisher(for: .naiseReplayWelcome)) { _ in
            showLaunchWelcome = true
          }
        } else {
          NaiseOnboardingView {
            showLaunchWelcome = false
            onboardingCompleted = true
          }
        }
      }
      .onOpenURL { NaiseTikTokShare.handle($0) }
      .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
        if let url = activity.webpageURL { NaiseTikTokShare.handle(url) }
      }
      .preferredColorScheme((NaiseAppearance(rawValue: appearanceRaw) ?? .system).colorScheme)
    }
  }
}
