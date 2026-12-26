import XCTest
import AVFoundation
import CoreVideo
import CoreGraphics
import UIKit
import UniformTypeIdentifiers
@testable import NaisePlus

final class NaisePlusTests: XCTestCase {
    @MainActor
    func testTextBackgroundFollowsContentAndWraps() async {
        let canvas = CGSize(width: 390, height: 844)
        let pointSize: CGFloat = 26
        let font = UIFont.systemFont(ofSize: pointSize, weight: .semibold)
        func layout(_ value: String) -> NaiseOverlayTextLayout {
            NaiseOverlayTextLayout.measure(NSAttributedString(string: value, attributes: [.font: font]),
                                           canvas: canvas, pointSize: pointSize)
        }
        let short = layout("Hai")
        let longer = layout("Selamat datang")
        let multi = layout(String(repeating: "NAISE+ video ", count: 12))
        XCTAssertLessThan(short.backgroundRect.width, canvas.width * 0.35)
        XCTAssertGreaterThan(longer.backgroundRect.width, short.backgroundRect.width)
        XCTAssertGreaterThan(multi.backgroundRect.height, short.backgroundRect.height)
        XCTAssertLessThanOrEqual(multi.backgroundRect.width, canvas.width * 0.88 + 0.001)
        XCTAssertEqual(short.backgroundRect.midX, 0, accuracy: 0.001)
        XCTAssertEqual(short.backgroundRect.midY, 0, accuracy: 0.001)
    }

    func testShareDestinationsBelongToTheSelectedPlatform() {
        XCTAssertEqual(NaiseShareDestination.options(for: "Instagram"), [.instagramReels, .instagramStory])
        XCTAssertEqual(NaiseShareDestination.options(for: "Facebook"), [.facebookReels, .facebookStory])
        XCTAssertEqual(NaiseShareDestination.options(for: "WhatsApp"), [.whatsAppStatus, .whatsAppChat])
        XCTAssertEqual(NaiseShareDestination.options(for: "TikTok"), [.tikTokPost])
        XCTAssertTrue(NaiseShareDestination.options(for: "Threads").isEmpty)
        XCTAssertTrue(NaiseShareDestination.options(for: "").isEmpty)
    }

    func testEveryShareSchemeIsDeclared() throws {
        let declared = Set(try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String]))
        for destination in NaiseShareDestination.allCases {
            for url in destination.installedChecks {
                XCTAssertTrue(declared.contains(url.scheme ?? ""), "\(url) is not declared")
            }
        }
    }

    func testShareLengthLimits() {
        XCTAssertNil(NaiseShareDestination.instagramReels.lengthProblem(duration: 26.65))
        XCTAssertNil(NaiseShareDestination.facebookReels.lengthProblem(duration: 60))
        XCTAssertNotNil(NaiseShareDestination.instagramReels.lengthProblem(duration: 61))
        XCTAssertNotNil(NaiseShareDestination.facebookReels.lengthProblem(duration: 2))
        XCTAssertNotNil(NaiseShareDestination.instagramStory.lengthProblem(duration: 26.65))
        XCTAssertNil(NaiseShareDestination.facebookStory.lengthProblem(duration: 20))
        XCTAssertNil(NaiseShareDestination.whatsAppStatus.lengthProblem(duration: 90))
        XCTAssertNotNil(NaiseShareDestination.tikTokPost.lengthProblem(duration: .nan))
    }

    func testShareSizeAndShapeLimits() {
        XCTAssertTrue(NaiseShareDestination.instagramReels.accepts(width: 1080, height: 1920, bytes: 60_000_000))
        XCTAssertTrue(NaiseShareDestination.instagramReels.accepts(width: 1440, height: 2560, bytes: 60_000_000))
        XCTAssertEqual(NaiseShareDestination.instagramReels.limits?.maxShortSide, 1080)
        XCTAssertNil(NaiseShareDestination.tikTokPost.limits?.maxShortSide)
        XCTAssertTrue(NaiseShareDestination.whatsAppStatus.accepts(width: 1080, height: 1920, bytes: 31_000_000))
        XCTAssertFalse(NaiseShareDestination.whatsAppStatus.accepts(width: 1080, height: 1920, bytes: 33_000_000))
        XCTAssertTrue(NaiseShareDestination.tikTokPost.accepts(width: 2160, height: 3840, bytes: 200_000_000))
        XCTAssertFalse(NaiseShareDestination.tikTokPost.accepts(width: 1000, height: 2500, bytes: 1_000_000))
        XCTAssertFalse(NaiseShareDestination.whatsAppChat.accepts(width: 1080, height: 1920, bytes: 1_000_000))
    }

    func testPasteboardPayloadsFollowPlatformFormats() throws {
        let video = Data([1, 2, 3])
        let reels = try XCTUnwrap(NaiseShareDestination.instagramReels.pasteboardItem(video: video, bundleID: "x"))
        XCTAssertEqual(reels["com.instagram.sharedSticker.backgroundVideo"] as? Data, video)
        XCTAssertEqual(reels["com.instagram.sharedSticker.appID"] as? String, "1179527731486793")
        let story = try XCTUnwrap(NaiseShareDestination.facebookStory.pasteboardItem(video: video, bundleID: "x"))
        XCTAssertEqual(Set(story.keys), ["com.facebook.sharedSticker.backgroundVideo", "com.facebook.sharedSticker.appID"])
        XCTAssertEqual(story["com.facebook.sharedSticker.appID"] as? String, "1179527731486793")
        XCTAssertEqual(story["com.facebook.sharedSticker.backgroundVideo"] as? Data, video)
        let status = try XCTUnwrap(NaiseShareDestination.whatsAppStatus.pasteboardItem(video: video, bundleID: "com.example.app"))
        let content = try XCTUnwrap(status["com.whatsapp.media-share-external.data"] as? [String: Any])
        XCTAssertEqual(content["bundle_id"] as? String, "com.example.app")
        XCTAssertEqual(content["background_media"] as? Data, video)
        XCTAssertEqual(content["background_media_type"] as? String, "mp4")
        XCTAssertNil(NaiseShareDestination.tikTokPost.pasteboardItem(video: video, bundleID: "x"))
    }

    // These routes were confirmed on a physical iPhone with IPA 187 and must not drift.
    func testDeviceVerifiedShareLinksStayTheSame() {
        XCTAssertEqual(NaiseShareDestination.instagramReels.pasteboardDestination?.absoluteString, "instagram-reels://share")
        XCTAssertEqual(NaiseShareDestination.instagramStory.pasteboardDestination?.absoluteString,
                       "instagram-stories://share?source_application=1179527731486793")
        XCTAssertEqual(NaiseShareDestination.facebookReels.pasteboardDestination?.absoluteString, "facebook-reels://share")
        XCTAssertEqual(NaiseShareDestination.whatsAppStatus.pasteboardDestination?.absoluteString,
                       "https://wa.me/media-share-external")
    }

    func testFacebookStorySendsTheAppIDAndTheReelsCopySize() {
        XCTAssertEqual(NaiseShareDestination.facebookStory.pasteboardDestination?.absoluteString,
                       "facebook-stories://share?source_application=1179527731486793")
        XCTAssertEqual(NaiseShareDestination.facebookStory.limits?.maxShortSide,
                       NaiseShareDestination.facebookReels.limits?.maxShortSide)
    }

    @MainActor
    func testShareMenuFileIsAVideoThatOutlivesTheOriginal() throws {
        let master = FileManager.default.temporaryDirectory.appendingPathComponent("naise-edited-\(UUID().uuidString).mp4")
        try Data([1, 2, 3]).write(to: master)
        let copy = try NaiseShareMenu.handOffCopy(of: master)
        defer { try? FileManager.default.removeItem(at: copy) }
        XCTAssertEqual(try Data(contentsOf: master), Data([1, 2, 3]))
        XCTAssertTrue(try XCTUnwrap(copy.resourceValues(forKeys: [.contentTypeKey]).contentType).conforms(to: .movie))
        XCTAssertTrue(NaiseTemporaryFiles.owns(copy))
        try FileManager.default.removeItem(at: master)
        XCTAssertEqual(try Data(contentsOf: copy), Data([1, 2, 3]))
    }

    func testShareTrialsNeverTouchInstagram() {
        XCTAssertTrue(NaiseShareTrial.options(for: "Instagram").isEmpty)
        XCTAssertEqual(NaiseShareTrial.options(for: "Threads"), [.directExtension])
        XCTAssertEqual(Set(NaiseShareTrial.allCases.map(\.title)).count, NaiseShareTrial.allCases.count)
    }

    func testOnlyTheMatchingShareExtensionIsRemembered() throws {
        let name = "naise-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        NaiseShareExtensionID.learn("ph.telegra.Telegraph.Share", platform: "WhatsApp", defaults: defaults)
        XCTAssertNil(NaiseShareExtensionID.stored(for: "WhatsApp", defaults: defaults))
        NaiseShareExtensionID.learn("net.whatsapp.WhatsApp.ShareExtension", platform: "WhatsApp", defaults: defaults)
        XCTAssertEqual(NaiseShareExtensionID.stored(for: "WhatsApp", defaults: defaults), "net.whatsapp.WhatsApp.ShareExtension")
        XCTAssertNil(NaiseShareExtensionID.stored(for: "Threads", defaults: defaults))
    }

    func testOtherAppsReturningAreNotTikTokReplies() throws {
        let facebook = try XCTUnwrap(URL(string: "fb1179527731486793://share"))
        let reply = try XCTUnwrap(URL(string: "https://example.com/tiktok?request_id=abc&error_code=0&share_state=20000"))
        XCTAssertFalse(NaiseTikTokShare.isReply(facebook, to: "abc"))
        XCTAssertFalse(NaiseTikTokShare.isReply(reply, to: "other"))
        XCTAssertFalse(NaiseTikTokShare.isReply(reply, to: nil))
        XCTAssertTrue(NaiseTikTokShare.isReply(reply, to: "abc"))
    }

    func testAppReturnsAreLoggedWithoutPrivateValues() throws {
        let url = try XCTUnwrap(URL(string: "fb1179527731486793://share?error_code=100&token=secret#error_message=nope"))
        let text = NaiseShareReturn.summary(of: url)
        XCTAssertTrue(text.contains("error_code=100"))
        XCTAssertTrue(text.contains("error_message=nope"))
        XCTAssertTrue(text.contains("token"))
        XCTAssertFalse(text.contains("secret"))
    }

    func testFacebookBridgeErrorIsReadable() throws {
        var link = URLComponents()
        link.scheme = "fb1179527731486793"
        link.host = "bridge"
        link.queryItems = [
            URLQueryItem(name: "bridge_args", value: #"{"action_id":"private-id","error":{"domain":"com.facebook","code":102,"user_info":{"error_reason":"not allowed","access_token":"secret"}}}"#),
            URLQueryItem(name: "method_args", value: "{}")
        ]
        let text = NaiseShareReturn.summary(of: try XCTUnwrap(link.url))
        XCTAssertTrue(text.contains("code 102"))
        XCTAssertTrue(text.contains("not allowed"))
        XCTAssertTrue(text.contains("method_args: empty"))
        XCTAssertFalse(text.contains("private-id"))
        XCTAssertFalse(text.contains("secret"))
    }

    func testOnlyAnImmediateFacebookReturnIsARefusal() {
        let start = Date()
        XCTAssertTrue(NaiseShareReturn.isRefusal(openedAt: start, now: start.addingTimeInterval(3)))
        XCTAssertFalse(NaiseShareReturn.isRefusal(openedAt: start, now: start.addingTimeInterval(60)))
        XCTAssertFalse(NaiseShareReturn.isRefusal(openedAt: nil, now: start))
    }

    func testTikTokRefusalsAreExplained() {
        XCTAssertNil(NaiseTikTokShare.problem(state: 20000, error: 0))
        XCTAssertNil(NaiseTikTokShare.problem(state: 20013, error: -2))
        XCTAssertNotNil(NaiseTikTokShare.problem(state: 20003, error: -4))
        XCTAssertNotNil(NaiseTikTokShare.problem(state: 20000, error: -3))
    }

    /// The exact shape TikTok returned to an iPhone, matched against the configured reply link.
    @MainActor
    func testRealTikTokReplyMatchesTheConfiguredLink() throws {
        let key = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "TikTokClientKey") as? String)
        XCTAssertTrue(key.hasPrefix("sb"), "This build must use the sandbox key")
        let reply = try XCTUnwrap(URL(string: "\(key)://response.bridge.bytedance.com?request_id=abc&error_code=-4&share_state=20003"))
        XCTAssertTrue(reply.absoluteString.hasPrefix(NaiseTikTokShare.redirectURI))
        XCTAssertTrue(NaiseTikTokShare.isReply(reply, to: "abc"))
    }

    @MainActor
    func testTikTokReplyLinkReachesThisApp() throws {
        XCTAssertTrue(NaiseTikTokShare.isValidRedirect("https://example.com/tiktok", clientKey: "key"))
        XCTAssertTrue(NaiseTikTokShare.isValidRedirect("key://tiktok-share", clientKey: "key"))
        XCTAssertFalse(NaiseTikTokShare.isValidRedirect("", clientKey: "key"))
        XCTAssertFalse(NaiseTikTokShare.isValidRedirect("other://share", clientKey: "key"))
        // The configured link must use a scheme that this app registers.
        XCTAssertTrue(NaiseTikTokShare.isConfigured)
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertTrue(schemes.contains(try XCTUnwrap(URL(string: NaiseTikTokShare.redirectURI)?.scheme)))
    }

    func testInstagramStoryDestinationOnlyForInstagram() throws {
        let url = try XCTUnwrap(NaiseInstagramStory.destination(for: "Instagram"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "instagram-stories")
        XCTAssertEqual(components.host, "share")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "source_application", value: "1179527731486793")])
        for platform in ["Facebook", "TikTok", "Threads", "WhatsApp", ""] {
            XCTAssertNil(NaiseInstagramStory.destination(for: platform))
        }
    }

    func testInstagramStoryUsesOnlyPublishedLimits() throws {
        let story = NaiseShareDestination.instagramStory
        XCTAssertNil(story.lengthProblem(duration: 15))
        XCTAssertNil(story.lengthProblem(duration: 20))
        for seconds in [20.2, 0, -1, .nan, .infinity] { XCTAssertNotNil(story.lengthProblem(duration: seconds)) }
        // Meta only recommends 50 MB and publishes no video shape, so neither blocks a share.
        XCTAssertTrue(story.accepts(width: 1080, height: 1920, bytes: 60_000_000))
        XCTAssertTrue(story.accepts(width: 1920, height: 1080, bytes: 20_000_000))
        XCTAssertFalse(story.accepts(width: 1080, height: 1920, bytes: 100_000_001))
        XCTAssertFalse(story.accepts(width: 1080, height: 1920, bytes: 0))
        XCTAssertFalse(story.accepts(width: -1, height: 1920, bytes: 1))
        let item = try XCTUnwrap(story.pasteboardItem(video: Data([1]), bundleID: "x"))
        XCTAssertEqual(Array(item.keys), [NaiseInstagramStory.videoKey])
        XCTAssertEqual(story.pasteboardDestination, NaiseInstagramStory.destination(for: "Instagram"))
    }

    func testCompatibleCopySizeKeepsShape() {
        XCTAssertEqual(NaiseCompatibleCopy.size(width: 1440, height: 2560, maxShortSide: 1080), CGSize(width: 1080, height: 1920))
        XCTAssertEqual(NaiseCompatibleCopy.size(width: 3840, height: 2160, maxShortSide: 1080), CGSize(width: 1920, height: 1080))
        XCTAssertNil(NaiseCompatibleCopy.size(width: 1080, height: 1920, maxShortSide: 1080))
        XCTAssertNil(NaiseCompatibleCopy.size(width: 720, height: 1280, maxShortSide: 1080))
    }

    func testCompatibleCopyLeavesTheMasterUntouched() async throws {
        let master = FileManager.default.temporaryDirectory.appendingPathComponent("master-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: master) }
        try await writeSampleVideo(to: master, width: 360, height: 640, frames: 30, rate: 30)
        let before = try Data(contentsOf: master)
        let copy = try await NaiseCompatibleCopy.make(from: master, frameRate: 30, maxShortSide: 180, maxBytes: 10_000_000)
        defer { try? FileManager.default.removeItem(at: copy) }
        let asset = AVURLAsset(url: copy)
        let loaded = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(loaded)
        let size = try await track.load(.naturalSize)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(size, CGSize(width: 180, height: 320))
        XCTAssertEqual(seconds, 1, accuracy: 0.1)
        XCTAssertNotEqual(copy, master)
        XCTAssertEqual(try Data(contentsOf: master), before)
    }

    private func writeSampleVideo(to url: URL, width: Int, height: Int, frames: Int, rate: Int32) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 8 % 255), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: rate)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testMeasuredAverageFrameRateUsesActualFrameCountAndDuration() {
        let measured = NaiseClipInfo.measuredFrameRate(frameCount: 720, duration: 12.008)
        XCTAssertNotNil(measured)
        XCTAssertEqual(
            measured ?? .nan,
            59.96002664890073,
            accuracy: 0.000001
        )
        XCTAssertNil(NaiseClipInfo.measuredFrameRate(frameCount: 0, duration: 12))
        XCTAssertNil(NaiseClipInfo.measuredFrameRate(frameCount: 720, duration: 0))
        XCTAssertNil(NaiseClipInfo.measuredFrameRate(frameCount: 720, duration: .infinity))
    }

    func testOriginalFPSRemainsSeparateFromExportChoice() {
        var clip = NaiseClipInfo()
        clip.fps = 59.90
        XCTAssertEqual(clip.fps, 59.90)
        XCTAssertEqual(clip.fpsLabel, 59.90.formatted(.number.precision(.fractionLength(2))) + " FPS")
        clip.fps = 59.96
        XCTAssertEqual(clip.fpsLabel, 59.96.formatted(.number.precision(.fractionLength(2))) + " FPS")
        XCTAssertTrue(NaiseSocialPolicy.matchesFrameRate(60, selected: 60))
        XCTAssertFalse(NaiseSocialPolicy.matchesFrameRate(clip.fps, selected: 60))
    }

    private func file(_ variant: NaiseVariant, job: String = "job") -> NaiseLocalOutput {
        let master = variant == .master
        return NaiseLocalOutput(jobID: job, variant: variant,
            url: URL(fileURLWithPath: "/fixture/\(job)-\(variant.rawValue).mp4"),
            width: master ? 2160 : 1080, height: master ? 3840 : 1920,
            frameRate: master ? 60 : 59.94, bytes: master ? 21_000_000 : 9_100_000,
            color: master ? "10-bit HLG HDR ✓" : "SDR")
    }

    func testSelectedFileDeterminesMetadataAndActionURL() {
        let master = file(.master), copy = file(.whatsapp)
        var results = NaiseResultFiles(jobID: "job", preferred: .whatsapp)
        results.accept(master)
        results.accept(copy)
        XCTAssertEqual(results.selected?.url, copy.url)
        XCTAssertEqual(results.selected?.dimensions, "1080 × 1920")
        XCTAssertEqual(results.selected?.frameRate, 59.94)
        XCTAssertEqual(results.selected?.color, "SDR")
        XCTAssertEqual(results.selected?.bytes, 9_100_000)
        results.select(.master)
        XCTAssertEqual(results.selected?.url, master.url)
        XCTAssertEqual(results.selected?.dimensions, "2160 × 3840")
        XCTAssertEqual(results.selected?.rateLabel, "60 FPS")
        XCTAssertEqual(results.selected?.color, "10-bit HLG HDR ✓")
        XCTAssertEqual(results.selected?.bytes, 21_000_000)
    }

    func testChoosingMasterBeforeDerivativeArrivesPreservesSelectionAndSavedState() {
        var results = NaiseResultFiles(jobID: "job", preferred: .whatsapp)
        let master = file(.master), copy = file(.whatsapp)
        results.accept(master)
        results.select(.master)
        results.saved.insert(master.url)
        results.accept(copy)
        XCTAssertEqual(results.selected?.url, master.url)
        results.select(.whatsapp)
        XCTAssertFalse(results.saved.contains(copy.url))
        results.select(.master)
        XCTAssertTrue(results.saved.contains(master.url))
    }

    func testDerivativeFailureAndStaleCompletion() {
        var results = NaiseResultFiles(jobID: "job", preferred: .whatsapp)
        results.accept(file(.master))
        results.failed(.whatsapp, message: "Timeout")
        results.accept(file(.whatsapp, job: "prior"))
        results.select(.whatsapp)
        XCTAssertEqual(results.selected?.variant, .master)
        XCTAssertNil(results.files[.whatsapp])
        XCTAssertEqual(results.errors[.whatsapp], "Timeout")
    }

    func testHDRRequiresConsistentMetadataInEveryDescription() {
        let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let bt709 = kCVImageBufferTransferFunction_ITU_R_709_2 as String
        let primaries = kCVImageBufferColorPrimaries_ITU_R_2020 as String
        let matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
        func sample(_ transfer: String?, _ bits: Int?, _ p: String?, _ m: String?,
                    _ config: Data? = nil) -> NaiseLocalOutput.ColorEvidence {
            .init(transfer: transfer, primaries: p, matrix: m, componentDepth: bits, hevcConfig: config)
        }
        let good = sample(hlg, 10, primaries, matrix)
        XCTAssertEqual(NaiseLocalOutput.colorLabel([good, good]), "10-bit HLG HDR ✓")
        XCTAssertEqual(NaiseLocalOutput.colorLabel([sample(pq, 10, primaries, matrix)]), "10-bit PQ HDR ✓")
        for partial in [sample(hlg, nil, primaries, matrix), sample(hlg, 8, primaries, matrix),
                        sample(hlg, 10, nil, matrix), sample(hlg, 10, primaries, "wrong"),
                        sample(nil, nil, nil, nil), sample(bt709, 10, primaries, matrix),
                        sample(pq, 10, primaries, matrix)] {
            XCTAssertEqual(NaiseLocalOutput.colorLabel([good, partial]), "HDR unverified")
        }
        XCTAssertEqual(NaiseLocalOutput.colorLabel([sample(hlg, nil, nil, nil)]), "HDR unverified")
        XCTAssertEqual(NaiseLocalOutput.colorLabel([sample(bt709, 8, nil, nil)]), "SDR")
        XCTAssertEqual(NaiseLocalOutput.colorLabel([]), "Color info unavailable")
        XCTAssertEqual(NaiseLocalOutput.colorLabel([sample(nil, 10, primaries, matrix)]), "Color info unavailable")

        var config = Data(repeating: 0, count: 23)
        config[0] = 1
        config[17] = 0xFA
        config[18] = 0xFA
        XCTAssertTrue(sample(hlg, nil, primaries, matrix, config).confirmsTenBits)
        XCTAssertFalse(sample(hlg, 8, primaries, matrix, config).confirmsTenBits)
        config[18] = 0xF8
        XCTAssertFalse(sample(hlg, 10, primaries, matrix, config).confirmsTenBits)
        XCTAssertFalse(sample(hlg, 10, primaries, matrix, Data()).confirmsTenBits)
    }

    func testActionRechecksReadabilityAfterRemovalAndOnRetry() throws {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(NaiseLocalOutput.isReadableVideoFile(directory))
        XCTAssertFalse(NaiseLocalOutput.isReadableVideoFile(url))
        try Data([1]).write(to: url)
        XCTAssertTrue(NaiseLocalOutput.isReadableVideoFile(url))
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(NaiseLocalOutput.isReadableVideoFile(url))
        try Data().write(to: url)
        XCTAssertFalse(NaiseLocalOutput.isReadableVideoFile(url))
        try Data([2]).write(to: url)
        XCTAssertTrue(NaiseLocalOutput.isReadableVideoFile(url))
    }

    func testEarlyMasterAndLegacyStatusDecoding() throws {
        func decode(_ text: String) throws -> NaiseJobStatus {
            try JSONDecoder().decode(NaiseJobStatus.self, from: Data(text.utf8))
        }
        let early = try decode(#"{"state":"processing","progress":99,"master_state":"ready","whatsapp_state":"processing"}"#)
        XCTAssertTrue(early.isReady(.master))
        XCTAssertFalse(early.isReady(.whatsapp))
        let partial = try decode(#"{"state":"ready","progress":100,"master_state":"ready","whatsapp_state":"failed"}"#)
        XCTAssertTrue(partial.isReady(.master))
        XCTAssertFalse(partial.isReady(.whatsapp))
        let legacy = try decode(#"{"state":"ready","progress":100}"#)
        XCTAssertTrue(legacy.isReady(.master))
        XCTAssertTrue(legacy.isReady(.whatsapp))
    }

    func testPortraitRotationAndNonWidescreenDimensions() {
        let portrait = NaiseLocalOutput.displayBounds(
            size: CGSize(width: 3840, height: 2160),
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 2160, ty: 0))
        XCTAssertEqual(portrait.size, CGSize(width: 2160, height: 3840))
        let fourByThree = CGSize(width: 1440, height: 1080)
        XCTAssertEqual(NaiseLocalOutput.displayBounds(size: fourByThree, transform: .identity).size, fourByThree)
    }

    func testMissingLocalFileCannotBecomeAnOutput() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await NaiseLocalOutput.inspect(missing, job: "job", variant: .master)
            XCTFail("Missing file accepted")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        }
    }

    func testBackgroundDownloadRejectsTruncatedOrPartialBody() {
        let complete = NaiseBackgroundDownloads.completeBody(status:contentRange:contentLength:size:)
        XCTAssertTrue(complete(200, nil, "100", 100))
        XCTAssertTrue(complete(200, nil, nil, 100))
        XCTAssertFalse(complete(200, nil, "100", 10))
        XCTAssertFalse(complete(200, nil, nil, 0))
        XCTAssertTrue(complete(206, "bytes 20-99/100", "80", 100))
        XCTAssertFalse(complete(206, "bytes 20-99/100", "80", 80))
        XCTAssertFalse(complete(206, "bytes 100-101/100", nil, 100))
        XCTAssertFalse(complete(206, "bytes 20-80/100", "61", 100))
        XCTAssertFalse(complete(206, "bytes 20-99/100", "79", 100))
        XCTAssertTrue(complete(206, "bytes 0-99/100", nil, 100))
        XCTAssertFalse(complete(401, nil, nil, 100))
    }

    func testPlatformCapsAndExactFPS() {
        let expected: [String: Int64] = ["WhatsApp": 32_000_000, "Instagram": 100_000_000,
            "Facebook": 100_000_000, "TikTok": 300_000_000, "Threads": 100_000_000]
        XCTAssertEqual(NaiseSocialPolicy.maxBytes, expected)
        XCTAssertEqual(Set(NaiseSocialPolicy.platforms), Set(expected.keys))
        for (platform, limit) in expected {
            XCTAssertTrue(NaiseLocalOutput.exportSizeAllowed(limit, platform: platform, variant: .master))
            XCTAssertFalse(NaiseLocalOutput.exportSizeAllowed(limit + 1, platform: platform, variant: .master))
            XCTAssertFalse(NaiseLocalOutput.exportSizeAllowed(0, platform: platform, variant: .master))
        }
        XCTAssertFalse(NaiseLocalOutput.exportSizeAllowed(1, platform: "YouTube", variant: .master))
        XCTAssertTrue(NaiseSocialPolicy.matchesFrameRate(60, selected: 60))
        XCTAssertTrue(NaiseSocialPolicy.matchesFrameRate(30, selected: 30))
        for rate in [59.90, 59.94, 59.96, 59.0, 30.0, Double.nan] {
            XCTAssertFalse(NaiseSocialPolicy.matchesFrameRate(rate, selected: 60))
        }
        XCTAssertFalse(NaiseSocialPolicy.matchesFrameRate(29.97, selected: 30))
    }

    func testTemporaryOwnershipRejectsUserFilesAndUnrelatedCache() {
        let directory = FileManager.default.temporaryDirectory
        XCTAssertTrue(NaiseTemporaryFiles.owns(directory.appendingPathComponent("NaiseBG-example.mp4")))
        XCTAssertTrue(NaiseTemporaryFiles.owns(directory.appendingPathComponent("NaisePicker_example.mov")))
        XCTAssertFalse(NaiseTemporaryFiles.owns(directory.appendingPathComponent("unrelated.mov")))
        XCTAssertFalse(NaiseTemporaryFiles.owns(URL(fileURLWithPath: "/private/example/NaiseBG-example.mp4")))
    }

    func testShareTitleFollowsSelectedPlatform() {
        for platform in NaiseSocialPolicy.platforms {
            XCTAssertEqual(NaiseSocialPolicy.shareTitle(for: platform), "Share to \(platform)")
        }
        XCTAssertEqual(NaiseSocialPolicy.shareTitle(for: ""), "Share Video")
    }

    func testFullCacheCleanupRemovesOwnedMediaAndNestedCacheOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let temporary = root.appendingPathComponent("tmp", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let nested = caches.appendingPathComponent("nested", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        for folder in [temporary, nested, documents] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let userFile = documents.appendingPathComponent("original.mp4")
        let unrelated = temporary.appendingPathComponent("unrelated.mov")
        try Data([1, 2, 3]).write(to: userFile)
        try Data([4]).write(to: unrelated)
        let owned = ["NaiseOriginal_a.mov", "NaisePicker_b.mov", "NaiseBG-c.mp4",
                     "naise-edited-d.mp4", "naise-mixed-e.m4a", "naise-song-f.m4a"]
        for name in owned {
            try Data([1, 2]).write(to: temporary.appendingPathComponent(name))
        }
        try Data([1, 2, 3]).write(to: nested.appendingPathComponent(".hidden-cache"))
        try fm.createSymbolicLink(at: caches.appendingPathComponent("external-link"), withDestinationURL: documents)

        let report = NaiseTemporaryFiles.clearAll(temporaryDirectory: temporary, cacheDirectory: caches)
        XCTAssertEqual(report.bytes, 15)
        XCTAssertEqual(report.failed, 0)
        XCTAssertTrue(fm.fileExists(atPath: userFile.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: temporary.path), ["unrelated.mov"])
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: caches.path).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: caches.path))
        let second = NaiseTemporaryFiles.clearAll(temporaryDirectory: temporary, cacheDirectory: caches)
        XCTAssertEqual(second.bytes, 0)
        XCTAssertEqual(second.failed, 0)
    }

    func testFullCacheCleanupRefusesRedirectedCacheRoot() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let temporary = root.appendingPathComponent("tmp", isDirectory: true)
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let cacheLink = root.appendingPathComponent("Caches")
        defer { try? fm.removeItem(at: root) }
        for folder in [temporary, documents] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let original = documents.appendingPathComponent("original.mov")
        try Data([1]).write(to: original)
        try fm.createSymbolicLink(at: cacheLink, withDestinationURL: documents)
        let report = NaiseTemporaryFiles.clearAll(temporaryDirectory: temporary, cacheDirectory: cacheLink)
        XCTAssertGreaterThan(report.failed, 0)
        XCTAssertTrue(fm.fileExists(atPath: original.path))
    }

    func testResultTracksOriginalAndEditedURLsForScopedCleanup() {
        var results = NaiseResultFiles(jobID: "job", preferred: .master)
        let master = file(.master)
        results.accept(master)
        results.accept(file(.whatsapp))
        let edited = NaiseLocalOutput(jobID: "job", variant: .master,
                                     url: URL(fileURLWithPath: "/fixture/edit.mp4"), width: 2160, height: 3840,
                                     frameRate: 60, bytes: 123, color: "SDR")
        XCTAssertTrue(results.acceptEdited(edited, replacing: master))
        XCTAssertEqual(results.localURLs, Set([master.url, file(.whatsapp).url, edited.url]))
        XCTAssertEqual(results.selected?.url, edited.url)
        results.selectOriginal(.master)
        XCTAssertEqual(results.selected?.url, master.url)
    }

    func testFullscreenEditDeliveryTracksCurrentCopyAndPreservesOriginal() {
        var results = NaiseResultFiles(jobID: "job", preferred: .master)
        let original = file(.master)
        results.accept(original)
        func edited(_ name: String) -> NaiseLocalOutput {
            NaiseLocalOutput(jobID: "job", variant: .master,
                             url: URL(fileURLWithPath: "/fixture/\(name).mp4"),
                             width: original.width, height: original.height,
                             frameRate: original.frameRate, bytes: 123, color: original.color)
        }
        let first = edited("preview-edited-1")
        let second = edited("preview-edited-2")
        XCTAssertTrue(results.acceptEdited(first, replacing: original))
        results.saved.insert(first.url)
        XCTAssertEqual(results.selected?.url, first.url)
        XCTAssertTrue(results.acceptEdited(second, replacing: first))
        XCTAssertEqual(results.selected?.url, second.url)
        XCTAssertFalse(results.saved.contains(second.url))
        XCTAssertFalse(results.acceptEdited(first, replacing: original))
        XCTAssertEqual(results.selected?.url, second.url)
        results.selectOriginal(.master)
        XCTAssertEqual(results.selected?.url, original.url)
        results.selectEdited(.master)
        XCTAssertEqual(results.selected?.url, second.url)
        XCTAssertEqual(results.localURLs, Set([original.url, second.url]))
    }

    func testLocationIsBlankedWithoutChangingTheRestOfTheVideo() throws {
        func number(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        func atom(_ type: [UInt8], _ body: [UInt8]) -> [UInt8] { number(body.count + 8) + type + body }
        func text(_ value: String) -> [UInt8] { Array(value.utf8) }
        func item(_ index: Int, _ value: String) -> [UInt8] {
            atom(number(index), atom(text("data"), number(1) + number(0) + text(value)))
        }
        let keys = atom(text("keys"), number(0) + number(2)
            + atom(text("mdta"), text("com.apple.quicktime.make"))
            + atom(text("mdta"), text("com.apple.quicktime.location.ISO6709")))
        let place = "+03.1390+101.6869/"
        let meta = atom(text("meta"), atom(text("hdlr"), number(0)) + keys + atom(text("ilst"), item(1, "Apple") + item(2, place)))
        let oldPlace = atom([0xA9] + text("xyz"), [0, 18, 0x15, 0xC7] + text(place))
        let picture = atom(text("mdat"), text("picture " + place))
        let original = atom(text("ftyp"), text("qt  ")) + picture + atom(text("moov"), meta + atom(text("udta"), oldPlace))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("naise-location-\(UUID().uuidString).mov")
        try Data(original).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try NaiseLocationMetadata.remove(from: url), 2)

        let cleaned = [UInt8](try Data(contentsOf: url))
        XCTAssertEqual(cleaned.count, original.count)
        let untouched = 12 + picture.count
        XCTAssertEqual(Array(cleaned.prefix(untouched)), Array(original.prefix(untouched)))
        let moov = Data(cleaned.dropFirst(untouched))
        XCTAssertNil(moov.range(of: Data(place.utf8)))
        XCTAssertNotNil(moov.range(of: Data("Apple".utf8)))
        XCTAssertEqual(try NaiseLocationMetadata.remove(from: url), 0)
    }

    func testDamagedVideoIsLeftAlone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("naise-location-\(UUID().uuidString).mov")
        let broken = Data([0, 0, 0, 40]) + Data("moov".utf8) + Data([0, 0, 0, 200]) + Data("udta".utf8) + Data(count: 4)
        try broken.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try NaiseLocationMetadata.remove(from: url), 0)
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }

    func testPrivacyManifestIsInsideTheApp() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifest = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: Any])
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
    }

    func testIntroLineSweepsThenRestsPastMalaysia() {
        XCTAssertEqual(NaiseIntroMotion.line(at: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(NaiseIntroMotion.line(at: 5.4), 1, accuracy: 0.0001)
        var previous = NaiseIntroMotion.line(at: 0)
        for frame in 1...720 {
            let next = NaiseIntroMotion.line(at: Double(frame) / 60)
            XCTAssertTrue((0...1).contains(next))
            XCTAssertLessThan(abs(next - previous), 0.05, "The line jumped at frame \(frame)")
            previous = next
        }
        XCTAssertEqual(NaiseIntroMotion.line(at: NaiseIntroMotion.end), 0.87, accuracy: 0.03)
    }

    func testIntroFilmIsInsideTheAppAndSilent() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "NaiseIntroGlass", withExtension: "mp4"))
        let film = AVURLAsset(url: url)
        let length = try await film.load(.duration).seconds
        XCTAssertGreaterThan(length, NaiseIntroMotion.filmEnd)
        let sound = try await film.loadTracks(withMediaType: .audio)
        XCTAssertTrue(sound.isEmpty)
        for name in ["NaiseIntroBefore", "NaiseIntroAfter", "NaiseIntroLogo"] {
            XCTAssertNotNil(UIImage(named: name), name)
        }
    }
}
