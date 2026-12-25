import AVFoundation
import CoreMedia
import UIKit
import TikTokOpenSDKCore
import TikTokOpenShareSDK

/// Places a finished video can be handed to. Every route opens the platform's own
/// editor or composer; the user always reviews and posts there. Nothing is posted here.
enum NaiseShareDestination: String, CaseIterable, Identifiable {
    case instagramReels, instagramStory
    case facebookReels, facebookStory
    case whatsAppStatus, whatsAppChat
    case tikTokPost

    /// Meta App ID. Public by design: it is neither an access token nor a client secret.
    static let metaAppID = "1179527731486793"

    var id: String { rawValue }

    /// Threads has no documented video hand-off, so it uses the iOS share sheet.
    static func options(for platform: String) -> [Self] {
        switch platform {
        case "Instagram": return [.instagramReels, .instagramStory]
        case "Facebook": return [.facebookReels, .facebookStory]
        case "WhatsApp": return [.whatsAppStatus, .whatsAppChat]
        case "TikTok": return [.tikTokPost]
        default: return []
        }
    }

    var title: String {
        switch self {
        case .instagramReels, .facebookReels: return "Reels"
        case .instagramStory, .facebookStory: return "Story"
        case .whatsAppStatus: return "Status"
        case .whatsAppChat: return "Chat"
        case .tikTokPost: return "TikTok Post"
        }
    }

    /// Checked with canOpenURL; each scheme is listed in LSApplicationQueriesSchemes.
    var installedChecks: [URL] {
        let values: [String]
        switch self {
        case .instagramReels: values = ["instagram-reels://share"]
        case .instagramStory: values = ["instagram-stories://share"]
        case .facebookReels: values = ["facebook-reels://share"]
        case .facebookStory: values = ["facebook-stories://share"]
        case .whatsAppStatus: values = ["whatsapp://"]
        case .tikTokPost: values = ["snssdk1233://", "snssdk1180://"]
        case .whatsAppChat: values = []
        }
        return values.compactMap { URL(string: $0) }
    }

    /// Opened after the video is on the pasteboard. TikTok reads from Photos instead.
    var pasteboardDestination: URL? {
        switch self {
        case .instagramReels, .facebookReels: return installedChecks.first
        // The app ID goes in the pasteboard, as Meta documents, and in the link like Instagram Story.
        case .facebookStory: return URL(string: "facebook-stories://share?source_application=\(Self.metaAppID)")
        case .instagramStory: return NaiseInstagramStory.destination(for: "Instagram")
        case .whatsAppStatus: return URL(string: "https://wa.me/media-share-external")
        case .whatsAppChat, .tikTokPost: return nil
        }
    }

    struct Limits: Equatable {
        var seconds: ClosedRange<Double>
        var maxBytes: Int64
        /// Larger videos are shared as a temporary copy. Nil when the platform publishes no maximum.
        var maxShortSide: Int?
    }

    /// Lengths and resolutions published by Meta and TikTok: Stories up to 20 seconds, Reels
    /// 3 to 60 seconds, both at 1080p. Meta only recommends a file size, so sizes use this
    /// app's own export limit for the platform instead of a stricter one.
    var limits: Limits? {
        func size(_ platform: String) -> Int64 { NaiseSocialPolicy.maxBytes[platform] ?? 0 }
        switch self {
        case .instagramReels:
            return Limits(seconds: 3...60, maxBytes: size("Instagram"), maxShortSide: 1080)
        case .facebookReels:
            return Limits(seconds: 3...60, maxBytes: size("Facebook"), maxShortSide: 1080)
        case .instagramStory:
            return Limits(seconds: 0...20, maxBytes: size("Instagram"), maxShortSide: 1080)
        case .facebookStory:
            // Same 1080p copy as Facebook Reels, which is the version proven on a device.
            return Limits(seconds: 0...20, maxBytes: size("Facebook"), maxShortSide: 1080)
        case .whatsAppStatus:
            return Limits(seconds: 0...Double.greatestFiniteMagnitude, maxBytes: size("WhatsApp"), maxShortSide: nil)
        case .tikTokPost:
            return Limits(seconds: 3...600, maxBytes: size("TikTok"), maxShortSide: nil)
        case .whatsAppChat:
            return nil
        }
    }

    /// Explains a length the platform does not accept, so the user can pick another route or trim.
    func lengthProblem(duration: Double) -> String? {
        guard let limits else { return nil }
        guard duration.isFinite, duration > 0 else { return "The video length could not be read." }
        // Encoders round the last frame, so allow a few hundredths of a second.
        if duration > limits.seconds.upperBound + 0.05 {
            let other = title == "Story" ? " Choose Reels, or shorten it with Cut." : " Shorten it with Cut."
            return "\(title) accepts up to \(Int(limits.seconds.upperBound)) seconds." + other
        }
        if duration < limits.seconds.lowerBound - 0.05 {
            return "\(title) needs at least \(Int(limits.seconds.lowerBound)) seconds."
        }
        return nil
    }

    /// False sends the untouched file through the iOS share sheet instead of re-encoding it.
    func accepts(width: Int, height: Int, bytes: Int64) -> Bool {
        guard let limits, width > 0, height > 0, bytes > 0,
              bytes <= limits.maxBytes else { return false }
        if self == .tikTokPost {
            let ratio = Double(width) / Double(height)
            return ratio >= 1 / 2.2 && ratio <= 2.2
        }
        return true
    }

    /// Pasteboard payload in the format documented by Meta and WhatsApp.
    func pasteboardItem(video: Data, bundleID: String) -> [String: Any]? {
        switch self {
        case .instagramReels:
            return ["com.instagram.sharedSticker.backgroundVideo": video,
                    "com.instagram.sharedSticker.appID": Self.metaAppID]
        case .instagramStory:
            // The app ID travels in the URL for Stories.
            return [NaiseInstagramStory.videoKey: video]
        case .facebookReels, .facebookStory:
            return ["com.facebook.sharedSticker.backgroundVideo": video,
                    "com.facebook.sharedSticker.appID": Self.metaAppID]
        case .whatsAppStatus:
            let content: [String: Any] = ["bundle_id": bundleID, "background_media": video, "background_media_type": "mp4"]
            return ["com.whatsapp.media-share-external.data": content]
        case .whatsAppChat, .tikTokPost:
            return nil
        }
    }

    @MainActor var isInstalled: Bool {
        installedChecks.contains { UIApplication.shared.canOpenURL($0) }
    }

    static func duration(of url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    /// Reads the finished file for the pasteboard, or nil when the format is not accepted.
    /// A master above the platform's published resolution is shared as a temporary copy.
    func videoData(for file: NaiseLocalOutput) async throws -> Data? {
        let ext = file.url.pathExtension.lowercased()
        let allowed = self == .whatsAppStatus ? ["mp4", "m4v"] : ["mp4", "m4v", "mov"]
        guard let limits, file.url.isFileURL, allowed.contains(ext),
              accepts(width: file.width, height: file.height, bytes: file.bytes) else { return nil }
        guard let track = try await AVURLAsset(url: file.url).loadTracks(withMediaType: .video).first else { return nil }
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({
            let codec = CMFormatDescriptionGetMediaSubType($0)
            return codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
        }) else { return nil }

        var url = file.url
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        if let side = limits.maxShortSide, min(file.width, file.height) > side {
            let copy = try await NaiseCompatibleCopy.make(from: file.url, frameRate: file.frameRate,
                                                          maxShortSide: side, maxBytes: limits.maxBytes)
            temporary = copy
            url = copy
        }
        let readable = url
        let maxBytes = limits.maxBytes
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let data = try? Data(contentsOf: readable), !data.isEmpty, Int64(data.count) <= maxBytes else { return nil }
            return data
        }.value
    }
}

/// TikTok Share Kit. TikTok reads the video from Photos by its identifier, so it must be saved first.
@MainActor
enum NaiseTikTokShare {
    /// The SDK drops a request that nobody holds.
    private static var pending: TikTokShareRequest?

    static var redirectURI: String { value("NaiseTikTokRedirectURI") }

    /// Needs the client key and somewhere for TikTok to send its reply.
    static var isConfigured: Bool {
        let key = value("TikTokClientKey")
        return !key.isEmpty && isValidRedirect(redirectURI, clientKey: key)
    }

    /// TikTok documents an https universal link, which needs a paid Apple membership. The SDK also
    /// matches the client-key URL scheme that its setup registers, which works with any signing.
    nonisolated static func isValidRedirect(_ text: String, clientKey: String) -> Bool {
        guard let url = URL(string: text), let host = url.host, !host.isEmpty else { return false }
        return url.scheme == "https" || (!clientKey.isEmpty && url.scheme == clientKey)
    }

    static func open(localIdentifier: String, redirect: String? = nil) -> Bool {
        let request = TikTokShareRequest(localIdentifiers: [localIdentifier], mediaType: .video,
                                         redirectURI: redirect ?? redirectURI)
        pending = request
        return request.send { response in
            let share = response as? TikTokShareResponse
            let result = "TikTok reply (not proof of the editor): error \(share?.errorCode.rawValue ?? -1), state \(share?.shareState.rawValue ?? -1)"
            Task { @MainActor in
                NaiseShareReport.add(result)
                pending = nil
                if let share, let problem = problem(state: share.shareState.rawValue, error: share.errorCode.rawValue) {
                    NotificationCenter.default.post(name: NaiseShareReturn.tikTokFailed, object: problem)
                }
            }
        }
    }

    /// Explains a refusal in plain words. Nil for success and for a share the user cancelled.
    nonisolated static func problem(state: Int, error: Int) -> String? {
        if [20013, 20015].contains(state) || error == -2 { return nil }
        if state == 20000 && error == 0 { return nil }
        switch state {
        case 20003: return "TikTok did not allow this app to share yet. The video is saved in Photos."
        case 20004: return "Log in to TikTok, then share again."
        case 20005: return "Allow TikTok to use Photos in iPhone Settings, then share again."
        case 20006: return "TikTok has no internet connection. Try again."
        case 20007: return "TikTok did not accept the video length."
        default: return "TikTok did not accept the video (code \(state)). It is saved in Photos."
        }
    }

    /// The SDK reports success for any link that lacks TikTok's own fields, so another app
    /// returning here must not be read as a TikTok reply.
    nonisolated static func isReply(_ url: URL, to requestID: String?) -> Bool {
        guard let requestID else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.contains { $0.name == "request_id" && $0.value == requestID }
            && items.contains { ["share_state", "error_code", "errCode"].contains($0.name) }
    }

    static func handle(_ url: URL) {
        if isReply(url, to: pending?.requestID) { _ = TikTokURLHandler.handleOpenURL(url) }
    }

    private static func value(_ key: String) -> String {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "").trimmingCharacters(in: .whitespaces)
    }
}
