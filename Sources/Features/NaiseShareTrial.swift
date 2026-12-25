import AVFoundation
import Photos
import Social
import UIKit
import UniformTypeIdentifiers

/// Routes that still need proof on a real iPhone. They are reached only from the share button's
/// long-press menu, so the normal buttons keep the confirmed behavior until a trial works.
enum NaiseShareTrial: String, CaseIterable, Identifiable {
    case storyPlainLink, storySDR, storyPhoto
    case whatsAppFile, directExtension
    case tikTokKit

    var id: String { rawValue }

    static func options(for platform: String) -> [Self] {
        switch platform {
        case "Facebook": return [.storyPlainLink, .storySDR, .storyPhoto]
        case "WhatsApp": return [.whatsAppFile, .directExtension]
        case "TikTok": return [.directExtension, .tikTokKit]
        case "Threads": return [.directExtension]
        default: return []
        }
    }

    var title: String {
        switch self {
        case .storyPlainLink: return "Test 1: Story, plain link"
        case .storySDR: return "Test 2: Story, H.264 SDR"
        case .storyPhoto: return "Test 3: Story, photo only"
        case .whatsAppFile: return "Test 1: WhatsApp file"
        case .directExtension: return "Direct test"
        case .tikTokKit: return "Share Kit test (saves to Photos)"
        }
    }
}

/// Remembers which share extension the user picked for a platform. The name comes from the
/// public completion handler of the iOS share menu, so nothing is guessed.
enum NaiseShareExtensionID {
    private static func key(_ platform: String) -> String { "naiseShareExtension.\(platform)" }

    static func belongs(_ identifier: String, to platform: String) -> Bool {
        let name = identifier.lowercased()
        switch platform {
        case "WhatsApp": return name.contains("whatsapp")
        case "Threads": return name.contains("barcelona") || name.contains("threads")
        case "TikTok": return name.contains("musically") || name.contains("tiktok")
        default: return false
        }
    }

    static func learn(_ identifier: String, platform: String, defaults: UserDefaults = .standard) {
        if belongs(identifier, to: platform) { defaults.set(identifier, forKey: key(platform)) }
    }

    static func stored(for platform: String, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(platform))
    }
}

@MainActor
enum NaiseShareTrialRunner {
    private static var documents: UIDocumentInteractionController?

    static func run(_ trial: NaiseShareTrial, file: NaiseLocalOutput, platform: String) async throws {
        NaiseShareReport.begin("\(platform) \(trial.title)", file: file)
        switch trial {
        case .storyPlainLink, .storySDR, .storyPhoto: try await story(trial, file: file)
        case .whatsAppFile: try await whatsAppFile(file)
        case .directExtension: try await directExtension(file, platform: platform)
        case .tikTokKit: try await tikTokKit(file)
        }
    }

    // MARK: Facebook Story

    private static func story(_ trial: NaiseShareTrial, file: NaiseLocalOutput) async throws {
        let seconds = try await NaiseShareDestination.duration(of: file.url)
        if trial != .storyPhoto, let problem = NaiseShareDestination.facebookStory.lengthProblem(duration: seconds) {
            throw failure(problem)
        }
        var item: [String: Any] = ["com.facebook.sharedSticker.appID": NaiseShareDestination.metaAppID]
        switch trial {
        case .storyPhoto:
            item["com.facebook.sharedSticker.backgroundImage"] = try await firstFrame(of: file.url)
        case .storySDR:
            let copy = try await sdrCopy(of: file.url)
            defer { try? FileManager.default.removeItem(at: copy) }
            item["com.facebook.sharedSticker.backgroundVideo"] = try Data(contentsOf: copy)
        default:
            guard let data = try await NaiseShareDestination.facebookStory.videoData(for: file) else {
                throw failure("This video cannot be prepared for the test.")
            }
            item["com.facebook.sharedSticker.backgroundVideo"] = data
        }
        try Task.checkCancellation()
        guard let url = URL(string: "facebook-stories://share"), UIApplication.shared.canOpenURL(url) else {
            throw failure("Facebook is not installed.")
        }
        UIPasteboard.general.setItems([item], options: [.expirationDate: Date().addingTimeInterval(300)])
        let opened = await UIApplication.shared.open(url)
        NaiseShareReport.add("Story test: app opened \(opened)")
    }

    private static func firstFrame(of url: URL) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        let frame = try await generator.image(at: .zero).image
        guard let data = UIImage(cgImage: frame).jpegData(compressionQuality: 0.95) else {
            throw failure("A photo could not be made from the video.")
        }
        return data
    }

    /// Temporary H.264 SDR 1080p copy. The master is only read.
    private static func sdrCopy(of source: URL) async throws -> URL {
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPreset1920x1080) else {
            throw failure("This iPhone cannot prepare the test copy.")
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("naise-share-\(UUID().uuidString).mp4")
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw session.error ?? failure("The test copy could not be created.")
        }
        return output
    }

    // MARK: WhatsApp file type

    /// WhatsApp documents the .wam type so that only WhatsApp is offered for the file.
    private static func whatsAppFile(_ file: NaiseLocalOutput) async throws {
        guard let presenter = await NaiseShareMenu.availablePresenter(), let view = presenter.view else {
            throw NaiseShareMenu.Problem.busy
        }
        let copy = try NaiseShareMenu.handOffCopy(of: file.url, pathExtension: "wam")
        let controller = UIDocumentInteractionController(url: copy)
        controller.uti = "net.whatsapp.movie"
        documents = controller
        let area = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 1, width: 1, height: 1)
        let shown = controller.presentOpenInMenu(from: area, in: view, animated: true)
        NaiseShareReport.add("WhatsApp file menu: shown \(shown)")
        if !shown { throw failure("iOS found no app for this WhatsApp file type.") }
    }

    // MARK: Direct extension

    /// Asks the public Social framework for one extension instead of showing the whole menu.
    private static func directExtension(_ file: NaiseLocalOutput, platform: String) async throws {
        let known = platform == "WhatsApp" ? "net.whatsapp.WhatsApp.ShareExtension" : nil
        guard let identifier = NaiseShareExtensionID.stored(for: platform) ?? known else {
            throw failure("Share to \(platform) once with the normal button first, then run this test.")
        }
        guard let composer = SLComposeViewController(forServiceType: identifier) else {
            NaiseShareReport.add("Direct extension \(identifier): not offered by iOS")
            throw failure("iOS did not open \(platform) directly.")
        }
        let copy = try NaiseShareMenu.handOffCopy(of: file.url)
        let attached = composer.add(copy)
        NaiseShareReport.add("Direct extension \(identifier): video attached \(attached)")
        guard attached else { throw failure("\(platform) did not accept the video directly.") }
        composer.completionHandler = { result in
            NaiseShareReport.add("Direct extension: \(result == .done ? "done" : "cancelled")")
        }
        guard let presenter = await NaiseShareMenu.availablePresenter() else { throw NaiseShareMenu.Problem.busy }
        presenter.present(composer, animated: true)
    }

    // MARK: TikTok

    private static func tikTokKit(_ file: NaiseLocalOutput) async throws {
        guard NaiseShareDestination.tikTokPost.isInstalled else { throw failure("TikTok is not installed.") }
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            throw failure("Allow Photos access to run this test.")
        }
        let url = file.url
        let created = NaiseCreatedAssetID()
        try await PHPhotoLibrary.shared().performChanges {
            created.value = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)?
                .placeholderForCreatedAsset?.localIdentifier
        }
        guard let identifier = created.value else { throw failure("The saved video could not be found.") }
        let sent = NaiseTikTokShare.open(localIdentifier: identifier)
        NaiseShareReport.add("TikTok Share Kit: sent \(sent), redirect set \(NaiseTikTokShare.isConfigured)")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "Naise+", code: 422, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Written once inside the Photos change block and read only after it finishes.
private final class NaiseCreatedAssetID: @unchecked Sendable { var value: String? }
