import XCTest
import CoreVideo
import CoreGraphics
import UIKit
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

    func testAppOpenFallbackRoutesOnlyToSelectedPlatform() {
        let expected: [String: Set<String>] = [
            "Instagram": ["https", "instagram"],
            "Threads": ["https", "barcelona"],
            "TikTok": ["https", "snssdk1233", "snssdk1180"],
            "Facebook": ["https", "fb"],
            "WhatsApp": ["whatsapp"]
        ]
        for platform in NaiseSocialPolicy.platforms {
            let routes = NaiseSocialAppRoute.urls(for: platform)
            XCTAssertFalse(routes.isEmpty)
            XCTAssertEqual(Set(routes.compactMap(\.scheme)), expected[platform] ?? [])
            XCTAssertTrue(routes.allSatisfy { $0.user == nil && $0.password == nil })
        }
        XCTAssertTrue(NaiseSocialAppRoute.urls(for: "YouTube").isEmpty)
        XCTAssertTrue(NaiseSocialAppRoute.urls(for: "").isEmpty)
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

    func testInstagramStoryDirectShareProtectsOriginalVideo() {
        func eligible(_ width: Int = 1080, _ height: Int = 1920,
                      _ bytes: Int64 = 20_000_000, _ duration: Double = 15) -> Bool {
            NaiseInstagramStory.isEligible(width: width, height: height, bytes: bytes, duration: duration)
        }
        XCTAssertTrue(eligible())
        XCTAssertTrue(eligible(720, 1280, 49_999_999, 20))
        XCTAssertFalse(eligible(1080, 1920, 50_000_000))
        XCTAssertFalse(eligible(1080, 1920, 0))
        XCTAssertFalse(eligible(1080, 1920, 20_000_000, 20.01))
        XCTAssertFalse(eligible(1080, 1920, 20_000_000, 0))
        XCTAssertFalse(eligible(1080, 1920, 20_000_000, .nan))
        XCTAssertFalse(eligible(1080, 1920, 20_000_000, .infinity))
        XCTAssertFalse(eligible(1920, 1080))
        XCTAssertFalse(eligible(1440, 2560))
        XCTAssertFalse(eligible(1080, 1080))
        XCTAssertFalse(eligible(-1, 1920))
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

}
