import UIKit

/// The iOS share menu: the documented way to give a video file to WhatsApp chats, and the
/// fallback for apps without a direct route. The receiving app gets the file itself, not a link.
@MainActor
enum NaiseShareMenu {
    enum Problem: LocalizedError {
        case busy
        var errorDescription: String? { "The share menu could not open. Try again." }
    }

    private static var handedOff: [(url: URL, date: Date)] = []

    /// Presented with UIKit after any closing dialog is gone. iOS drops a menu that is opened
    /// while the destination dialog is still being dismissed.
    /// With a platform, system actions are hidden so the chosen app is easier to find. iOS has no
    /// public way to choose an app in this menu for the user.
    static func present(_ video: URL, platform: String? = nil) async throws {
        guard let presenter = await availablePresenter() else {
            NaiseShareReport.add("Share menu: no free screen")
            throw Problem.busy
        }
        let file = try handOffCopy(of: video)
        let menu = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        var hidden: [UIActivity.ActivityType] = [.assignToContact, .addToReadingList, .print, .openInIBooks]
        if platform != nil {
            hidden += [.airDrop, .message, .mail, .copyToPasteboard, .saveToCameraRoll, .markupAsPDF,
                       .sharePlay, .collaborationInviteWithLink, .collaborationCopyLink, .addToHomeScreen]
        }
        menu.excludedActivityTypes = hidden
        menu.completionWithItemsHandler = { activity, completed, _, error in
            let name = activity?.rawValue ?? "none"
            if let platform { NaiseShareExtensionID.learn(name, platform: platform) }
            NaiseShareReport.add("Share menu: \(name), completed \(completed)" + (error.map { ", \($0.localizedDescription)" } ?? ""))
        }
        if let popover = menu.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.maxY, width: 1, height: 1)
        }
        presenter.present(menu, animated: true)
        guard presenter.presentedViewController === menu else {
            NaiseShareReport.add("Share menu: iOS refused to open it")
            throw Problem.busy
        }
        NaiseShareReport.add("Share menu: opened")
    }

    /// A second name for the same file (no extra space), so replacing or clearing the
    /// original cannot interrupt an app that is still reading it.
    static func handOffCopy(of video: URL, pathExtension: String? = nil) throws -> URL {
        let files = FileManager.default
        handedOff.removeAll { item in
            guard Date().timeIntervalSince(item.date) > 1800 else { return false }
            try? files.removeItem(at: item.url)
            return true
        }
        let ext = pathExtension ?? (video.pathExtension.isEmpty ? "mp4" : video.pathExtension.lowercased())
        let copy = files.temporaryDirectory
            .appendingPathComponent("naise-share-\(UUID().uuidString.prefix(8)).\(ext)")
        do { try files.linkItem(at: video, to: copy) }
        catch { try files.copyItem(at: video, to: copy) }
        handedOff.append((copy, Date()))
        return copy
    }

    static func availablePresenter() async -> UIViewController? {
        for _ in 0..<60 {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.first { $0.activationState == .foregroundActive }?.windows.first { $0.isKeyWindow }
            if var top = window?.rootViewController {
                while let next = top.presentedViewController { top = next }
                if !(top is UIAlertController), !top.isBeingDismissed, !top.isBeingPresented,
                   top.transitionCoordinator == nil { return top }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        return nil
    }
}

/// What happened on the last share. Kept in memory only, and copied by the user from the
/// share button's long-press menu. Another app opening is not proof that it took the video.
@MainActor
enum NaiseShareReport {
    private(set) static var lines: [String] = []

    static func begin(_ route: String, file: NaiseLocalOutput) {
        let size = ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file)
        lines = ["Route: \(route)",
                 "Video: \(file.width)x\(file.height), \(Int(file.frameRate.rounded())) FPS, \(size), \(file.url.pathExtension)"]
    }

    static func add(_ line: String) { lines.append(line) }

    static var text: String {
        let info = Bundle.main.infoDictionary
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return (["NAISE+ share report, build \(build), iOS \(UIDevice.current.systemVersion)",
                 "Bundle ID: \(Bundle.main.bundleIdentifier ?? "?")"]
                + (lines.isEmpty ? ["Nothing shared yet."] : lines)).joined(separator: "\n")
    }
}
