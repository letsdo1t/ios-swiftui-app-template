import UIKit
import SwiftUI
import Combine
import PhotosUI
import Photos
import AVKit
import UniformTypeIdentifiers
import Security
import CoreMedia
import CoreVideo

// Naise+ v10 UI (iOS 17+). Uses the existing FastAPI job API:
// POST /process -> 202 {job_id}; GET /jobs/{id}; GET /jobs/{id}/download.
// This is an app UI + client integration, not an implementation of RIFE/NVENC.

private struct NaiseVideoPicker: UIViewControllerRepresentable {
    let onPick: (PHPickerResult?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .videos
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (PHPickerResult?) -> Void

        init(onPick: @escaping (PHPickerResult?) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true) {
                self.onPick(results.first)
            }
        }
    }
}
private struct NaisePickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("NaisePicker_\(UUID().uuidString)").appendingPathExtension(ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return NaisePickedVideo(url: dest)
        }
    }
}

private struct NaiseJobCreated: Decodable { let job_id: String }
struct NaiseJobStatus: Decodable {
    let master_state: String?
    let whatsapp_state: String?
    let whatsapp_hdr: Bool?
    let whatsapp_fallback: Bool?
    let state: String
    let progress: Int
    let stage: String?
    let error: String?
    let engine: String?

    func isReady(_ variant: NaiseVariant) -> Bool {
        let phase = variant == .master ? master_state : whatsapp_state
        return phase.map { $0 == "ready" } ?? (state == "ready")
    }
}
enum NaiseVariant: String, CaseIterable {
    case master = "Optimized Video"
    case whatsapp = "Compatibility Video"
}

enum NaiseSocialPolicy {
    static let platforms = ["Instagram", "Threads", "TikTok", "Facebook", "WhatsApp"]
    static func shareTitle(for platform: String) -> String {
        platforms.contains(platform) ? "Share to \(platform)" : "Share Video"
    }
    static let maxBytes: [String: Int64] = [
        "Instagram": 100_000_000, "Threads": 100_000_000, "TikTok": 300_000_000,
        "Facebook": 100_000_000, "WhatsApp": 32_000_000
    ]

    static func matchesFrameRate(_ measured: Double, selected: Int) -> Bool {
        [30, 60].contains(selected) && measured.isFinite && abs(measured - Double(selected)) < 0.0005
    }
}

// App-opening fallback only; these URLs never attach or post video.
// HTTPS candidates are opened with universalLinksOnly so Safari is never
// substituted for the chosen native app. Scheme candidates are best effort
// because external app versions may change their registered routes.
enum NaiseSocialAppRoute {
    static func urls(for platform: String) -> [URL] {
        let candidates: [String]
        switch platform {
        case "Instagram": candidates = ["https://www.instagram.com/", "instagram://app"]
        case "Threads": candidates = ["https://www.threads.com/intent/post", "barcelona://create"]
        case "TikTok": candidates = ["https://www.tiktok.com/", "snssdk1233://", "snssdk1180://"]
        case "Facebook": candidates = ["https://www.facebook.com/", "fb://"]
        case "WhatsApp": candidates = ["whatsapp://"]
        default: candidates = []
        }
        return candidates.compactMap { URL(string: $0) }
    }
}

// Instagram's documented native Story handoff. The public Meta App ID is
// not an access token or a client secret. Never transcode a selected result
// merely to fit this handoff; use the existing system share menu instead.
enum NaiseInstagramStory {
    static let maxBytes: Int64 = 50_000_000
    static let maxDuration: Double = 20
    static let videoKey = "com.instagram.sharedSticker.backgroundVideo"
    static let scheme = "instagram-stories"

    static func destination(for platform: String) -> URL? {
        guard platform == "Instagram" else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "share"
        components.queryItems = [URLQueryItem(name: "source_application", value: "1179527731486793")]
        return components.url
    }

    static func isEligible(width: Int, height: Int, bytes: Int64, duration: Double) -> Bool {
        // Conservative portrait Story limits: do not crop landscape, downscale,
        // trim, or send a large pasteboard payload. The full file stays available.
        guard (720...1080).contains(width), (1280...1920).contains(height),
              bytes > 0, bytes < maxBytes, duration.isFinite,
              duration > 0, duration <= maxDuration else { return false }
        return width * 16 == height * 9
    }

    static func videoData(for file: NaiseLocalOutput) async -> Data? {
        guard file.url.isFileURL,
              ["mp4", "mov", "m4v"].contains(file.url.pathExtension.lowercased()),
              isEligible(width: file.width, height: file.height, bytes: file.bytes, duration: maxDuration)
        else { return nil }
        do {
            let asset = AVURLAsset(url: file.url)
            let duration = (try await asset.load(.duration)).seconds
            guard isEligible(width: file.width, height: file.height, bytes: file.bytes, duration: duration),
                  let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty, formats.allSatisfy({
                let codec = CMFormatDescriptionGetMediaSubType($0)
                return codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
            }) else { return nil }

            // Bound memory usage even if the file size changes during preparation.
            let url = file.url
            let expectedBytes = file.bytes
            return await Task.detached(priority: .userInitiated) { () -> Data? in
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    guard let data = try handle.read(upToCount: Int(NaiseInstagramStory.maxBytes)),
                          Int64(data.count) == expectedBytes,
                          !data.isEmpty else { return nil }
                    return data
                } catch { return nil }
            }.value
        } catch { return nil }
    }
}

struct NaiseLocalOutput {
    let jobID: String
    let variant: NaiseVariant
    let url: URL
    let width: Int
    let height: Int
    let frameRate: Double
    let bytes: Int64
    let color: String

    var dimensions: String { "\(width) × \(height)" }
    var rateLabel: String {
        guard frameRate.isFinite, frameRate > 0 else { return "Unavailable" }
        return frameRate.formatted(.number.precision(.fractionLength(0...3))) + " FPS"
    }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    struct ColorEvidence {
        let transfer: String?
        let primaries: String?
        let matrix: String?
        let componentDepth: Int?
        let hevcConfig: Data?

        var confirmsTenBits: Bool {
            // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord, bitDepth{Luma,Chroma}Minus8.
            // Main10 profile alone only describes decoder capability.
            if let data = hevcConfig {
                let header = [UInt8](data.prefix(23))
                guard header.count == 23, header[0] == 1, header[17] == 0xFA,
                      header[18] == 0xFA else { return false }
                return componentDepth == nil || componentDepth == 10
            }
            return componentDepth == 10
        }

        init(transfer: String?, primaries: String?, matrix: String?, componentDepth: Int?, hevcConfig: Data?) {
            self.transfer = transfer
            self.primaries = primaries
            self.matrix = matrix
            self.componentDepth = componentDepth
            self.hevcConfig = hevcConfig
        }

        init(_ description: CMFormatDescription) {
            func value(_ key: CFString) -> Any? {
                CMFormatDescriptionGetExtension(description, extensionKey: key)
            }
            let atoms = value(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
            self.init(transfer: value(kCMFormatDescriptionExtension_TransferFunction) as? String,
                      primaries: value(kCMFormatDescriptionExtension_ColorPrimaries) as? String,
                      matrix: value(kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
                      componentDepth: (value(kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue,
                      hevcConfig: atoms?["hvcC"] as? Data)
        }
    }

    static func colorLabel(_ evidence: [ColorEvidence]) -> String {
        let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        if let hdr = evidence.first(where: { $0.transfer == hlg || $0.transfer == pq }) {
            let verified = evidence.allSatisfy {
                $0.transfer == hdr.transfer && $0.confirmsTenBits &&
                $0.primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String &&
                $0.matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
            }
            if verified { return hdr.transfer == hlg ? "10-bit HLG HDR ✓" : "10-bit PQ HDR ✓" }
            return "HDR unverified"
        }
        guard let first = evidence.first?.transfer,
              evidence.allSatisfy({ $0.transfer == first }) else { return "Color info unavailable" }
        let rec709 = kCVImageBufferTransferFunction_ITU_R_709_2 as String
        let sRGB = kCVImageBufferTransferFunction_sRGB as String
        if first == rec709 || first == sRGB { return "SDR" }
        return "Color info unavailable"
    }

    // Open and read from the actual URL at the moment of the tap (including protected files).
    static func isReadableVideoFile(_ url: URL) -> Bool {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let stream = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? stream.close() }
        do { return try stream.read(upToCount: 1)?.isEmpty == false }
        catch { return false }
    }

    static func displayBounds(size: CGSize, transform: CGAffineTransform) -> CGRect {
        CGRect(origin: .zero, size: size).applying(transform).standardized
    }

    static func exportSizeAllowed(_ bytes: Int64, platform: String, variant: NaiseVariant) -> Bool {
        guard bytes > 0 else { return false }
        if variant == .whatsapp { return bytes <= 32_000_000 }
        guard let limit = NaiseSocialPolicy.maxBytes[platform] else { return false }
        return bytes <= limit
    }

    static func inspect(_ url: URL, job: String, variant: NaiseVariant) async throws -> Self {
        let asset = AVURLAsset(url: url)
        let invalid = NSError(domain: "Naise+", code: 422,
                              userInfo: [NSLocalizedDescriptionKey: "Downloaded video is invalid."])
        guard isReadableVideoFile(url), let track = try await asset.loadTracks(withMediaType: .video).first else { throw invalid }
        let duration = try await asset.load(.duration)
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let display = displayBounds(size: natural, transform: transform)
        let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard duration.seconds.isFinite, duration.seconds > 0,
              display.width.isFinite, display.height.isFinite,
              display.width >= 1, display.height >= 1, display.width <= 16384, display.height <= 16384,
              let bytes, bytes.int64Value > 0 else { throw invalid }
        let descriptions = try? await track.load(.formatDescriptions)
        let evidence = descriptions?.map { ColorEvidence($0) } ?? []
        let rate = try await track.load(.nominalFrameRate)
        guard rate.isFinite, rate > 0 else { throw invalid }
        return Self(jobID: job, variant: variant, url: url, width: Int(display.width.rounded()),
                    height: Int(display.height.rounded()), frameRate: Double(rate),
                    bytes: bytes.int64Value, color: colorLabel(evidence))
    }
}

// A single selection drives the file row, all metadata and all three file actions.
enum NaiseTemporaryFiles {
    private static let prefixes = ["NaiseOriginal_", "NaisePicker_", "NaiseBG-", "naise-edited-", "naise-mixed-", "naise-song-"]

    static func owns(_ url: URL, directory: URL = FileManager.default.temporaryDirectory) -> Bool {
        guard url.isFileURL else { return false }
        let checked = url.standardizedFileURL
        return checked.deletingLastPathComponent().path == directory.standardizedFileURL.path &&
            prefixes.contains { checked.lastPathComponent.hasPrefix($0) }
    }

    @discardableResult static func remove(_ url: URL) -> Int64 {
        guard owns(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return 0 }
        let bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        do { try FileManager.default.removeItem(at: url); return bytes }
        catch { return 0 }
    }

    struct CacheReport: Sendable {
        var bytes: Int64 = 0
        var removed: Int = 0
        var failed: Int = 0

        var message: String {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            if failed > 0 {
                return "Device cache partially cleared: \(size) removed. \(failed) items could not be cleared."
            }
            return "Device cache cleared: \(size) removed."
        }
    }

    // Only app-owned media in tmp, plus the contents of the app's Caches directory.
    // Never traverse symlinks, clear Documents, Photos, preferences or Keychain.
    static func clearAll(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        cacheDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    ) -> CacheReport {
        let fm = FileManager.default
        var report = CacheReport()

        func clearItem(_ url: URL) {
            do {
                let attributes = try fm.attributesOfItem(atPath: url.path)
                let type = attributes[.type] as? FileAttributeType
                if type == .typeDirectory {
                    let failedBefore = report.failed
                    for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                        clearItem(child)
                    }
                    // Do not recursively remove a directory with a failed child.
                    guard report.failed == failedBefore else { return }
                    guard try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).isEmpty else {
                        report.failed += 1
                        return
                    }
                }
                let bytes = type == .typeRegular ? ((attributes[.size] as? NSNumber)?.int64Value ?? 0) : 0
                try fm.removeItem(at: url)
                report.bytes += bytes
                report.removed += 1
            } catch {
                report.failed += 1
            }
        }

        func clearDirectory(_ directory: URL, filter: (URL) -> Bool) {
            // A missing cache directory is already clear. A symlink root is not safe.
            do {
                let attributes = try fm.attributesOfItem(atPath: directory.path)
                guard (attributes[.type] as? FileAttributeType) == .typeDirectory else {
                    report.failed += 1
                    return
                }
                for child in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where filter(child) {
                    clearItem(child)
                }
            } catch {
                let nsError = error as NSError
                if nsError.domain != NSCocoaErrorDomain ||
                    ![NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(nsError.code) {
                    report.failed += 1
                }
            }
        }

        clearDirectory(temporaryDirectory) { owns($0, directory: temporaryDirectory) }
        if let cacheDirectory {
            clearDirectory(cacheDirectory) { _ in true }
        } else {
            report.failed += 1
        }
        return report
    }
}

struct NaiseResultFiles {
    let jobID: String
    private(set) var preferred: NaiseVariant
    private(set) var files: [NaiseVariant: NaiseLocalOutput] = [:]
    private(set) var errors: [NaiseVariant: String] = [:]
    var saved: Set<URL> = []
    private(set) var editedFiles: [NaiseVariant: NaiseLocalOutput] = [:]
    private(set) var editedSelection: Set<NaiseVariant> = []

    init(jobID: String = "", preferred: NaiseVariant = .master) {
        self.jobID = jobID
        self.preferred = preferred
    }

    var localURLs: Set<URL> { Set(files.values.map(\.url) + editedFiles.values.map(\.url)) }

    var selected: NaiseLocalOutput? {
        guard let original = files[preferred] ?? files[.master] ?? files[.whatsapp] else { return nil }
        if editedSelection.contains(original.variant), let edited = editedFiles[original.variant] { return edited }
        return original
    }

    func isEdited(_ file: NaiseLocalOutput) -> Bool { editedFiles[file.variant]?.url == file.url }

    mutating func selectOriginal(_ variant: NaiseVariant) {
        select(variant)
        editedSelection.remove(variant)
    }

    mutating func selectEdited(_ variant: NaiseVariant) {
        guard editedFiles[variant] != nil else { return }
        select(variant)
        editedSelection.insert(variant)
    }

    mutating func acceptEdited(_ file: NaiseLocalOutput, replacing source: NaiseLocalOutput) -> Bool {
        guard file.jobID == jobID, source.jobID == jobID,
              file.variant == source.variant, selected?.url == source.url else { return false }
        editedFiles[file.variant] = file
        selectEdited(file.variant)
        return true
    }

    mutating func select(_ variant: NaiseVariant) {
        if files[variant] != nil { preferred = variant }
    }

    mutating func accept(_ file: NaiseLocalOutput) {
        guard file.jobID == jobID else { return }
        files[file.variant] = file
        errors.removeValue(forKey: file.variant)
    }

    mutating func failed(_ variant: NaiseVariant, message: String) {
        if files[variant] == nil { errors[variant] = message }
    }
}

struct NaiseClipInfo {
    var fileName = "Unavailable"
    var deviceModel = "Unavailable"
    var codec = "Unavailable"
    var cameraDetails = "Unavailable"
    var color = "Unavailable"
    var width = 0
    var height = 0
    var fps: Double = 0
    var duration: Double = 0
    var originalBytes: Int64 = 0
    var aspectRatio: CGFloat { width > 0 && height > 0 ? CGFloat(width) / CGFloat(height) : 16.0 / 9.0 }
    var originalSizeLabel: String {
        guard originalBytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: originalBytes, countStyle: .file)
    }
    var fpsLabel: String {
        guard fps.isFinite, fps > 0 else { return "Unavailable" }
        let precision = fps.rounded() == fps ? 0 : 2
        return fps.formatted(.number.precision(.fractionLength(precision))) + " FPS"
    }
    var label: String { "\(width)×\(height) · \(fpsLabel) · \(Int(duration.rounded()))s" }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff)
        ]
        let value = String(bytes: bytes, encoding: .macOSRoman)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "Unavailable" : value
    }

    static func metadataValue(_ items: [AVMetadataItem], matching tokens: [String]) -> String? {
        for item in items {
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            let key = item.key as? String ?? ""
            let common = item.commonKey?.rawValue.lowercased() ?? ""
            let searchable = identifier + " " + key.lowercased() + " " + common
            guard tokens.contains(where: { searchable.contains($0) }),
                  let rawValue = item.stringValue ?? item.numberValue?.stringValue else {
                continue
            }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            return value
        }
        return nil
    }

    static func readMetadata(asset: AVAsset, track: AVAssetTrack) async throws
        -> (device: String, codec: String, camera: String, color: String) {
        let items = try await asset.load(.metadata)
        let descriptions = try await track.load(.formatDescriptions)
        let evidence = descriptions.map { NaiseLocalOutput.ColorEvidence($0) }
        let rawCodec = descriptions.first.map {
            fourCC(CMFormatDescriptionGetMediaSubType($0)).lowercased()
        } ?? ""
        let codec: String
        switch rawCodec {
        case "hvc1", "hev1", "dvh1", "dvhe": codec = "HEVC"
        case "avc1": codec = "H.264"
        case "apcn", "apch", "apcs", "apco": codec = "Apple ProRes"
        default: codec = rawCodec.isEmpty ? "Unavailable" : rawCodec.uppercased()
        }

        let device = metadataValue(items, matching: ["com.apple.quicktime.model"])
            ?? "Unavailable"

        let focal = metadataValue(items, matching: ["focallength", "focal-length", "focal length"])
        let aperture = metadataValue(items, matching: ["fnumber", "f-number", "aperture"])
        let lens = metadataValue(items, matching: ["lensmodel", "lens-model", "lens model"])
        let cameraParts = [lens, focal, aperture].compactMap { $0 }
        let camera = cameraParts.isEmpty ? "Unavailable" : cameraParts.joined(separator: " · ")
        let hasDolbyVision = rawCodec == "dvh1" || rawCodec == "dvhe" ||
            metadataValue(items, matching: ["dolby vision", "dolbyvision"]) != nil
        let color = hasDolbyVision ? "Dolby Vision" : NaiseLocalOutput.colorLabel(evidence)

        return (device, codec, camera, color)
    }

    // Average FPS is the actual number of decoded video samples divided by
    // the asset duration. nominalFrameRate/minFrameDuration can misreport VFR.
    static func measuredFrameRate(frameCount: Int64, duration: Double) -> Double? {
        guard frameCount > 0, duration.isFinite, duration > 0 else { return nil }
        let value = Double(frameCount) / duration
        return value.isFinite && value > 0 ? value : nil
    }

    static func readAverageFrameRate(from url: URL, duration: Double) async throws -> Double? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        return try await Task.detached(priority: .utility) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw NSError(domain: "Naise+", code: 422, userInfo: [
                    NSLocalizedDescriptionKey: "Unable to inspect original video frame samples."
                ])
            }
            reader.add(output)
            guard reader.startReading() else {
                throw reader.error ?? NSError(domain: "Naise+", code: 422, userInfo: [
                    NSLocalizedDescriptionKey: "Unable to start original video metadata inspection."
                ])
            }
            var frameCount: Int64 = 0
            while let sample = output.copyNextSampleBuffer() {
                frameCount += Int64(CMSampleBufferGetNumSamples(sample))
            }
            guard reader.status == .completed,
                  let measured = measuredFrameRate(frameCount: frameCount, duration: duration) else {
                if reader.status == .failed {
                    throw reader.error ?? NSError(domain: "Naise+", code: 422, userInfo: [
                        NSLocalizedDescriptionKey: "Original video frame-rate inspection failed."
                    ])
                }
                return nil
            }
            return measured
        }.value
    }
}
struct NaiseShareItem: Identifiable { let id = UUID(); let url: URL }
struct NaiseShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}


private enum NaiseKeychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "NaisePlus",
            kSecAttrAccount as String: "naiseServerToken"
        ]
    }

    static func read() -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?

        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return ""
        }

        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) -> Bool {
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }

        let data = Data(value.utf8)

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String:
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let status = SecItemUpdate(
            query as CFDictionary,
            attributes as CFDictionary
        )

        if status == errSecSuccess {
            return true
        }

        guard status == errSecItemNotFound else {
            return false
        }

        var item = query
        for (key, value) in attributes {
            item[key] = value
        }

        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func loadAndMigrate() -> String {
        let existing = read()

        if !existing.isEmpty {
            UserDefaults.standard.removeObject(forKey: "naiseServerToken")
            return existing
        }

        let legacy = UserDefaults.standard.string(
            forKey: "naiseServerToken"
        ) ?? ""

        if !legacy.isEmpty && save(legacy) {
            UserDefaults.standard.removeObject(forKey: "naiseServerToken")
        }

        return legacy
    }
}

private final class NaiseNetworkDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class NaiseUploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    let onProgress: (Int64, Int64) -> Void

    init(onProgress: @escaping (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(totalBytesSent, totalBytesExpectedToSend)
    }
}

private enum NaiseAPI {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1800
        config.timeoutIntervalForResource = 3600
        config.urlCache = nil
        config.httpCookieStorage = nil

        return URLSession(
            configuration: config,
            delegate: NaiseNetworkDelegate(),
            delegateQueue: nil
        )
    }()

    static func request(_ path: String, base: String, token: String, method: String = "GET") throws -> URLRequest {
        guard let url = URL(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil else {
            throw NSError(domain: "Naise+", code: 1, userInfo: [NSLocalizedDescriptionKey: "Set your current HTTPS tunnel URL in Settings."])
        }
        var req = URLRequest(url: url.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 120
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw NSError(
                domain: "Naise+",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Enter your API key in Settings."]
            )
        }
        req.setValue(cleanToken, forHTTPHeaderField: "X-API-Key")
        return req
    }
    static func validated(_ response: URLResponse, data: Data, expected: Int) throws {
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "Naise+", code: 2, userInfo: [NSLocalizedDescriptionKey: "No HTTP response"])
        }
        guard http.statusCode == expected else {
            let detail = String(data: data.prefix(260), encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "Naise+", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Server \(http.statusCode): \(detail)"])
        }
    }
    static func transient(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .resourceUnavailable].contains(urlError.code)
        }
        let ns = error as NSError
        return ns.domain == "Naise+" && [408, 429, 500, 502, 503, 504, 520, 521, 522, 523, 524].contains(ns.code)
    }

    static func retryTransient<T>(attempts: Int = 4, _ work: () async throws -> T) async throws -> T {
        for attempt in 0..<max(1, attempts) {
            try Task.checkCancellation()
            do { return try await work() }
            catch {
                try Task.checkCancellation()
                guard attempt + 1 < attempts, transient(error) else { throw error }
                try await Task.sleep(for: .seconds(1 << attempt))
            }
        }
        throw URLError(.unknown)
    }

    static func upload(video: URL, uploadID: String, resolution: String, fps: Int, hdrMode: String, vividMode: String, denoiseMode: String, sharpenMode: String, platform: String, base: String, token: String, onProgress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: video.path)
        guard let size = attributes[.size] as? NSNumber,
              size.int64Value > 0,
              size.int64Value <= 300 * 1024 * 1024 else {
            throw NSError(domain: "Naise+", code: 413,
                          userInfo: [NSLocalizedDescriptionKey: "Video must be between 1 byte and 300 MiB."])
        }
        let totalBytes = size.int64Value
        let chunkBytes = 8 * 1024 * 1024
        // Manual choices and scoped background downloads require the updated server.
        var healthRequest = try request("health", base: base, token: token)
        healthRequest.timeoutInterval = 15
        let healthData = try await retryTransient {
            let (data, response) = try await session.data(for: healthRequest)
            try validated(response, data: data, expected: 200)
            return data
        }
        let capabilities = try JSONSerialization.jsonObject(with: healthData) as? [String: Any]
        guard capabilities?["manual_export_v1"] as? Bool == true,
              capabilities?["background_download_v1"] as? Bool == true else {
            throw NSError(domain: "Naise+", code: 409,
                          userInfo: [NSLocalizedDescriptionKey: "Install and restart the Manual Control backend update first."])
        }
        guard capabilities?["social_optimization_v2"] as? Bool == true,
              let limits = capabilities?["social_max_bytes"] as? [String: NSNumber],
              limits.count == NaiseSocialPolicy.maxBytes.count,
              NaiseSocialPolicy.maxBytes.allSatisfy({ limits[$0.key]?.int64Value == $0.value }) else {
            throw NSError(domain: "Naise+", code: 409,
                          userInfo: [NSLocalizedDescriptionKey: "Install and restart the Social Optimization backend update first."])
        }
        if capabilities?["authentication"] as? Bool == false {
            throw NSError(domain: "Naise+", code: 503,
                          userInfo: [NSLocalizedDescriptionKey: "Backend API authentication is not configured."])
        }
        if capabilities?["gpu_recovery_required"] as? Bool == true || capabilities?["ai"] as? Bool == false {
            throw NSError(domain: "Naise+", code: 503,
                          userInfo: [NSLocalizedDescriptionKey: "The backend GPU or video engine is not ready. No video was uploaded."])
        }
        let safeFinalizeRetry = capabilities?["idempotent_upload_v1"] as? Bool == true
        try await retryTransient(attempts: safeFinalizeRetry ? 4 : 1) {
            try await reserveUpload(id: uploadID, totalBytes: totalBytes, base: base, token: token)
        }
        let input = try FileHandle(forReadingFrom: video)
        defer { try? input.close() }
        var sentBefore: Int64 = 0
        var chunkIndex = 0
        while true {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: chunkBytes), !chunk.isEmpty else { break }
            var chunkRequest = try request("uploads/\(uploadID)/chunks/\(chunkIndex)", base: base, token: token, method: "PUT")
            chunkRequest.timeoutInterval = 180
            chunkRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let sentAtChunkStart = sentBefore
            let progressDelegate = NaiseUploadProgressDelegate { sent, _ in
                onProgress(min(totalBytes, sentAtChunkStart + sent), totalBytes)
            }
            try await retryTransient {
                // Server accepts an identical retransmission of the same chunk index.
                let (chunkResponse, chunkHTTP) = try await session.upload(for: chunkRequest, from: chunk, delegate: progressDelegate)
                try validated(chunkHTTP, data: chunkResponse, expected: 200)
            }
            sentBefore += Int64(chunk.count)
            onProgress(sentBefore, totalBytes)
            chunkIndex += 1
        }
        guard sentBefore == totalBytes else {
            throw NSError(domain: "Naise+", code: 422,
                          userInfo: [NSLocalizedDescriptionKey: "Upload ended before all video bytes were sent."])
        }
        try Task.checkCancellation()

        let boundary = "Naise-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("resolution", resolution)
        field("fps", String(fps))
        field("hdr_mode", hdrMode)
        field("vivid_mode", vividMode)
        field("denoise_mode", denoiseMode)
        field("sharpen_mode", sharpenMode)
        // Always let the backend decide whether interpolation is needed.
        field("interframe_mode", "auto")
        field("platform", platform)
        field("whatsapp_copy", "false")
        field("allow_hdr_fallback", "false")
        body.append(Data("--\(boundary)--\r\n".utf8))
        var processRequest = try request("process", base: base, token: token, method: "POST")
        processRequest.timeoutInterval = 1800
        processRequest.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        processRequest.setValue(uploadID, forHTTPHeaderField: "X-Upload-ID")
        return try await retryTransient(attempts: safeFinalizeRetry ? 4 : 1) {
            let (data, response) = try await session.upload(for: processRequest, from: body)
            try validated(response, data: data, expected: 202)
            return try JSONDecoder().decode(NaiseJobCreated.self, from: data).job_id
        }
    }
    struct ServerCacheReport: Decodable {
        let state: String
        let removed_jobs: Int
        let preserved_jobs: Int
        let preserved_active_uploads: Int
        let failed_jobs: Int

        var message: String {
            let retained = "\(preserved_jobs) protected jobs and \(preserved_active_uploads) active uploads kept."
            if failed_jobs > 0 {
                return "Server cache partially cleared: \(removed_jobs) jobs removed, \(failed_jobs) failed. " + retained
            }
            return "Server cache cleared: \(removed_jobs) completed jobs removed. " + retained
        }
    }

    static func clearCache(base: String, token: String) async throws -> ServerCacheReport {
        var req = try request("cache/clear", base: base, token: token, method: "POST")
        req.timeoutInterval = 8
        // Cleanup is optional; it must never hold the offline device cleanup hostage.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        let cleanupSession = URLSession(configuration: config, delegate: NaiseNetworkDelegate(), delegateQueue: nil)
        defer { cleanupSession.invalidateAndCancel() }
        let (data, response) = try await cleanupSession.data(for: req)
        try validated(response, data: data, expected: 200)
        let payload = try JSONDecoder().decode(ServerCacheReport.self, from: data)
        guard payload.state == "cleared" else { throw URLError(.badServerResponse) }
        return payload
    }

    static func reserveUpload(id: String, totalBytes: Int64, base: String, token: String) async throws {
        var req = try request("uploads/\(id)", base: base, token: token, method: "POST")
        guard let url = req.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw NSError(domain: "Naise+", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid upload reservation URL."])
        }
        components.queryItems = [URLQueryItem(name: "total_bytes", value: String(totalBytes))]
        req.url = components.url
        let (data, response) = try await session.data(for: req)
        try validated(response, data: data, expected: 200)
    }
    private static func cancel(_ path: String, base: String, token: String) async -> Bool {
        guard var req = try? request(path, base: base, token: token, method: "DELETE") else { return false }
        req.timeoutInterval = 8
        do {
            let (_, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return false }
            return http.statusCode == 200 || http.statusCode == 404 || http.statusCode == 410
        } catch { return false }
    }
    @discardableResult static func cancelUpload(id: String, base: String, token: String) async -> Bool {
        await cancel("uploads/\(id)", base: base, token: token)
    }
    @discardableResult static func cancelJob(id: String, base: String, token: String) async -> Bool {
        await cancel("jobs/\(id)", base: base, token: token)
    }
    static func status(job: String, base: String, token: String) async throws -> NaiseJobStatus {
        var req = try request("jobs/\(job)", base: base, token: token)
        req.timeoutInterval = 20
        let (data, response) = try await session.data(for: req)
        try validated(response, data: data, expected: 200)
        return try JSONDecoder().decode(NaiseJobStatus.self, from: data)
    }
    private struct DownloadTicket: Decodable { let ticket: String }

    @MainActor
    private static func backgroundVideo(job: String, variant: String, base: String, token: String) async throws -> URL {
        func freshRequest() async throws -> URLRequest {
            var ticketRequest = try request("jobs/\(job)/download-ticket/\(variant)", base: base, token: token)
            ticketRequest.timeoutInterval = 20
            let (data, response) = try await session.data(for: ticketRequest)
            try validated(response, data: data, expected: 200)
            let ticket = try JSONDecoder().decode(DownloadTicket.self, from: data).ticket
            var transfer = try request("jobs/\(job)/background-download/\(variant)", base: base, token: token)
            transfer.setValue(nil, forHTTPHeaderField: "X-API-Key")
            transfer.setValue("Bearer \(ticket)", forHTTPHeaderField: "Authorization")
            return transfer
        }
        let transferRequest = try await freshRequest()
        let local: URL
        do { local = try await NaiseBackgroundDownloads.shared.download(transferRequest) }
        catch {
            let ns = error as NSError
            guard ns.domain == "Naise+", ns.code == 401 else { throw error }
            try Task.checkCancellation()
            let renewed = try await freshRequest()
            local = try await NaiseBackgroundDownloads.shared.download(renewed)
        }
        var accepted = false
        defer { if !accepted { try? FileManager.default.removeItem(at: local) } }
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: local.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value > 0,
              variant != "whatsapp" || size.int64Value <= 32_000_000 else {
            throw NSError(domain: "Naise+", code: 422, userInfo: [
                NSLocalizedDescriptionKey: "Invalid downloaded video size."
            ])
        }
        accepted = true
        return local
    }

    @MainActor static func downloadWhatsApp(job: String, base: String, token: String) async throws -> URL {
        try await backgroundVideo(job: job, variant: "whatsapp", base: base, token: token)
    }

    @MainActor static func download(job: String, base: String, token: String) async throws -> URL {
        try await backgroundVideo(job: job, variant: "master", base: base, token: token)
    }

}

// MARK: - Naise+ v13 UI: matches the Light / Dark poster + web mockup polish (iOS 17+)
// v13: scales to fill every iPhone (no empty gap at the bottom), flexible video/preview height,
//      separate setting cards + separate result tiles like the mockup, Enhance & Export always full colour.
// v12: progress-fill export button, animated success badge, animated quality chart,
// dark-mode glow streak on Home, sharper before/after contrast. API logic unchanged.
struct ContentView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("naiseServerURL") private var serverURL = ""
    @State private var serverToken = ""
    // Only track the current processing session in memory. Never restore an old job.
    @State private var activeJobID = ""
    @State private var activeExportID = ""
    @State private var activeJobBase = ""
    @State private var activeJobToken = ""
    @AppStorage(NaiseAppearance.storageKey) private var appearanceRaw = NaiseAppearance.system.rawValue
    @AppStorage("naiseSeasonalBackground") private var seasonalBackgroundMode = "auto"
    @State private var showVideoPicker = false
    @State private var importingVideo = false
    @State private var cancellingExport = false
    @State private var confirmingCancelExport = false
    @State private var terminalLighting: NaiseProcessLight?
    @State private var inputURL: URL?
    @State private var outputs = NaiseResultFiles()
    @State private var clip = NaiseClipInfo()
    @State private var platform = ""
    @State private var resultPlatform = ""
    @State private var resultFPS = 0
    @State private var resolution = ""
    @State private var selectedFPS = 0
    @State private var activeUploadID = ""
    @State private var denoiseEnabled = false
    @State private var hdrEnabled = false
    @State private var vividEnabled = false
    @State private var sharpenEnabled = false
    @State private var page = 0
    @State private var processing = false
    @State private var progress = 0
    @State private var stage = "Ready"
    @State private var failure: String?
    @State private var settings = false
    @State private var showCacheWelcome = false
    @State private var lastBackgroundedAt: Date?
    @State private var showPremium = false
    @State private var confirmingClearCache = false
    @State private var clearingCache = false
    @State private var cacheStatus: String?
    @State private var pendingPreviewJob = ""
    @State private var directShareInProgress = false
    @State private var isSavingToPhotos = false
    @State private var activeTask: Task<Void, Never>?
    @State private var showInfo = false
    @State private var editorRequest: NaiseEditorRequest?
    @State private var split: CGFloat = 0.5
    @State private var badgePop = false
    @State private var sparklePulse = false
    @State private var revealedPage = -1

    // Use the imported video's displayed orientation, not the phone position
    // or the manually selected preview ratio. Home remains portrait.
    private var pageLandscape: Bool {
        page == 1 && inputURL != nil &&
        clip.height > 0 && clip.width > clip.height
    }

    private var revealed: Bool { revealedPage == page }
    private func replayReveal() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            revealedPage = page
        }
    }

    // MARK: Tokens (centralized in NaiseTheme.swift)
    private var theme: NaiseTheme { NaiseTheme(isDark: scheme == .dark) }
    private var dark: Bool { theme.isDark }
    private var ink: Color { theme.ink }
    private var secondary: Color { theme.secondary }
    private var metalLight: Color { theme.metalLight }
    private var metalMid: Color { theme.metalMid }
    private var metalDeep: Color { theme.metalDeep }
    private var accent: Color { theme.accent }
    private var onMetal: Color { theme.onMetal }
    private var inactiveFill: Color { theme.inactiveFill }
    private var metalGradient: LinearGradient { theme.metalGradient }

    private var pageScrollContent: some View {
        GeometryReader { geo in
            ScrollView {
                Group {
                    switch page {
                    case 1: enhanceScreen(wide: geo.size.width > geo.size.height,
                                          availableHeight: max(0, geo.size.height - 18),
                                          availableWidth: max(0, geo.size.width - 32))
                    default: homeScreen(availableHeight: max(0, geo.size.height - 18))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .frame(minHeight: geo.size.height, alignment: .top)
            }
            .id(page)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var lifecycleContent: some View {
        pageScrollContent
        .onAppear { replayReveal() }
        .onChange(of: page) { replayReveal() }
        .onChange(of: automaticPreviewAvailable, initial: true) { _, available in
            if available { presentCompletedPreview() }
        }
        .onChange(of: pageLandscape, initial: true) { _, landscape in
            guard editorRequest == nil else { return }
            NaiseOrientation.lock(landscape: landscape)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                lastBackgroundedAt = Date()
                if processing { NaiseProcessingGrace.shared.begin() }
            } else if phase == .active {
                NaiseProcessingGrace.shared.end()
                if let left = lastBackgroundedAt,
                   Date().timeIntervalSince(left) >= 30 * 60,
                   page == 0, !processing, !importingVideo, !clearingCache,
                   !settings, !showPremium, !showVideoPicker, !isSavingToPhotos,
                   !directShareInProgress, editorRequest == nil, failure == nil {
                    NotificationCenter.default.post(name: .naiseReplayWelcome, object: nil)
                }
                lastBackgroundedAt = nil
            }
            guard phase == .active, editorRequest == nil else { return }
            NaiseOrientation.lock(landscape: pageLandscape)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            navigationBar
        }
        .background { appBackground.ignoresSafeArea() }
        .overlay {
            if scenePhase == .active, let lighting = currentProcessLighting {
                NaiseProcessEdgeLighting(light: lighting)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: processing) { _, running in
            if running {
                terminalLighting = nil
            } else {
                confirmingCancelExport = false
                if failure != nil {
                    terminalLighting = .failed
                } else if stage == "Ready", progress == 100, outputs.selected != nil {
                    terminalLighting = .success
                } else if stage == "Cancelled" || stage == "Interrupted" {
                    terminalLighting = .cancelled
                } else {
                    terminalLighting = nil
                }
            }
        }
        .onChange(of: failure) { _, message in
            if message == nil, terminalLighting == .failed {
                terminalLighting = nil
            } else if message != nil, terminalLighting == .cancelled {
                // Cancellation was not confirmed; never display it as a success.
                terminalLighting = .failed
            }
        }
        .task(id: terminalLighting) {
            guard let light = terminalLighting, light == .success || light == .cancelled else { return }
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, terminalLighting == light, !processing else { return }
                terminalLighting = nil
            } catch { }
        }
    }

    private var premiumPresentationContent: some View {
        lifecycleContent
            .fullScreenCover(isPresented: $showPremium) { NaisePremiumView() }
    }

    var body: some View {
        premiumPresentationContent
        .foregroundStyle(ink)
        .tint(accent)
        .sheet(isPresented: $showVideoPicker) {
            NaiseVideoPicker { result in
                guard let result else { return }
                Task { await importVideo(result) }
            }
        }
        .sheet(isPresented: $settings) {
            serverSettings
                .fullScreenCover(isPresented: $showCacheWelcome) {
                    NaiseLaunchWelcome { showCacheWelcome = false }
                }
        }
        .fullScreenCover(item: $editorRequest, onDismiss: {
            NaiseOrientation.lock(landscape: pageLandscape)
        }) { request in
            NaiseLocalEditorView(
                request: request, outputs: $outputs, platform: resultPlatform,
                onApply: { edited, source in
                    let previous = outputs.editedFiles[edited.variant]?.url
                    let accepted = outputs.acceptEdited(edited, replacing: source)
                    if accepted, let previous, previous != edited.url {
                        NaiseTemporaryFiles.remove(previous)
                    }
                    return accepted
                },
                onSave: { file in try await saveToPhotos(file) },
                onShare: { file, preferDirect in
                    try await sharePreviewOutput(file, preferDirect: preferDirect)
                }
            )
        }
        .alert("Naise+", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
        .alert("Video Details", isPresented: $showInfo) {
            Button("OK", role: .cancel) { }
        } message: { Text(clip.label) }
        .task {
            // Remove only legacy recovery identifiers. Keep credentials and completed files.
            UserDefaults.standard.removeObject(forKey: "naiseLastJobID")
            UserDefaults.standard.removeObject(forKey: "naiseLastJobBase")
            serverToken = NaiseKeychain.loadAndMigrate()
        }
    }

    private var currentProcessLighting: NaiseProcessLight? {
        if processing {
            if stage == "Failed" || (cancellingExport && failure != nil) { return .failed }
            if cancellingExport || stage == "Cancelling…" { return .cancelled }
            if !activeUploadID.isEmpty || stage == "Uploading" { return .uploading }
            if stage.hasPrefix("Downloading") { return .downloading }
            return .processing
        }
        return terminalLighting
    }

    // MARK: Background: Silver (light) / Graphite (dark) liquid glass
    private var seasonalMotionAllowed: Bool {
        !importingVideo && !isSavingToPhotos && !clearingCache &&
            !directShareInProgress && !settings && !showPremium &&
            editorRequest == nil
    }

    private var appBackground: some View {
        ZStack {
            LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [theme.backgroundSheen, .clear], center: .top, startRadius: 0, endRadius: 360)
            NaiseSeasonalLayer(mode: seasonalBackgroundMode, isDark: dark,
                               permitsMotion: seasonalMotionAllowed, gentle: processing,
                               behindTitle: page == 0)
        }
    }

    // MARK: Building blocks (sizes follow the approved V1.0 preview, 393 pt wide)
    private func glass<S: InsettableShape>(_ shape: S, strong: Bool = false) -> some View {
        shape.fill(.ultraThinMaterial)
            .overlay { shape.fill(strong ? theme.cardFillStrong : theme.cardFill) }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [theme.cardStrokeTop, theme.cardStrokeBottom], startPoint: .top, endPoint: .bottom),
                    lineWidth: 1
                )
            }
            .shadow(color: theme.cardShadow, radius: 7, y: 6)
    }

    private func surface<Content: View>(radius: CGFloat = 20, strong: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        content().background { glass(RoundedRectangle(cornerRadius: radius, style: .continuous), strong: strong) }
    }

    private func metalLabel(_ title: String, symbol: String) -> some View {
        let shape = Capsule()
        return HStack(spacing: 10) {
            Image(systemName: symbol)
            Text(title)
        }
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(onMetal)
        .frame(maxWidth: .infinity)
        .frame(height: 50)
        .background {
            shape.fill(metalGradient)
                .overlay {
                    shape.fill(LinearGradient(colors: [Color.white.opacity(0.16), Color.clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.52)))
                }
                .overlay { shape.strokeBorder(theme.highlight, lineWidth: 1) }
                .shadow(color: theme.cardShadow, radius: 5, y: 5)
        }
    }

    private func metalButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { metalLabel(title, symbol: symbol) }.buttonStyle(.plain)
    }

    private func glassButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                Text(title)
            }
            .font(.system(size: 15, weight: .semibold))
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background { glass(Capsule()) }
        }.buttonStyle(NaisePressStyle())
    }

    private func navCircle(_ symbol: String, size: CGFloat = 17, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .frame(width: 44, height: 44)
                .background { naiseRoundFill(theme) }
        }
        .buttonStyle(NaisePressStyle())
    }

    private func header(_ title: String, showsSettings: Bool = true) -> some View {
        ZStack {
            Text(title).font(.system(size: 20, weight: .semibold))
            HStack {
                navCircle("chevron.left") { page = 0 }
                Spacer()
                if showsSettings {
                    navCircle("ellipsis") { settings = true }
                }
            }
        }.frame(height: 44)
    }

    private var navigationBar: some View {
        let shape = Capsule()
        return HStack(spacing: 0) {
            navItem("house.fill", "Home", 0)
            Spacer(minLength: 0)
            Button { page = 1 } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(onMetal)
                    .frame(width: 58, height: 58)
                    .background {
                        Circle().fill(metalGradient)
                            .overlay { Circle().strokeBorder(theme.highlight, lineWidth: 1) }
                            .shadow(color: Color.white.opacity(dark ? (page == 1 ? 0.40 : 0.22) : 0.0), radius: page == 1 ? 16 : 10)
                            .shadow(color: theme.cardShadow, radius: 8, y: 6)
                    }
            }
            .buttonStyle(NaisePressStyle())
            .accessibilityLabel("Enhance")
            Spacer(minLength: 0)
            Button { openLatestPreview() } label: {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(secondary)
                    .frame(width: 52, height: 52)
                    .background { naiseRoundFill(theme) }
            }
            .buttonStyle(NaisePressStyle())
            .accessibilityLabel("Preview latest video")
            .disabled(!resultPresentationAvailable)
            .opacity(resultPresentationAvailable ? 1 : 0.42)
        }
        .padding(.horizontal, 18)
        .frame(height: 72)
        .background {
            shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                .overlay { shape.strokeBorder(LinearGradient(colors: [theme.cardStrokeTop.opacity(0.6), theme.cardStrokeBottom], startPoint: .top, endPoint: .bottom), lineWidth: 1) }
                .shadow(color: theme.cardShadow, radius: 14, y: 8)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func navItem(_ icon: String, _ label: String, _ destination: Int) -> some View {
        let on = page == destination
        return Button { page = destination } label: {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .regular))
                .foregroundStyle(on ? ink : secondary)
                .frame(width: 52, height: 52)
                .background {
                    naiseRoundFill(theme)
                        .overlay { if on { Circle().strokeBorder(ink.opacity(0.45), lineWidth: 1.2) } }
                }
        }
        .buttonStyle(NaisePressStyle())
        .accessibilityLabel(label)
    }

    private func mmss(_ seconds: Double) -> String {
        let s = Int(max(0, seconds).rounded())
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    // Video playback is available only after a completed server download.
    // The source clip is never shown as an enhanced preview.
    private func playerFrame(height: CGFloat, radius: CGFloat = 28) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return ZStack {
            VStack(spacing: 10) {
                Image(systemName: processing ? "hourglass" : "play.rectangle.on.rectangle")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(accent)
                Text("Preview available after processing")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(secondary)
                    .multilineTextAlignment(.center)
                if processing {
                    ProgressView(value: Double(progress), total: 100)
                        .tint(accent)
                        .frame(maxWidth: 200)
                    Text("\(stage) · \(progress)%")
                        .font(.system(size: 13))
                        .foregroundStyle(secondary)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(Color.black.opacity(dark ? 0.30 : 0.06))
        .clipShape(shape)
        .overlay { shape.strokeBorder(theme.cardStrokeTop, lineWidth: 1) }
        .shadow(color: theme.cardShadow, radius: 7, y: 6)
    }

    private func toolTile(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 22, weight: .regular))
            Text(title).font(.system(size: 14, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 68)
        .background { glass(RoundedRectangle(cornerRadius: 20, style: .continuous)) }
    }

    private func metadataRow(_ title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5)
        }
    }

    private func statTriple(_ values: [(String, String, String)]) -> some View {
        HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { i in
                VStack(spacing: 3) {
                    Image(systemName: values[i].0).font(.system(size: 18)).foregroundStyle(secondary).frame(height: 22)
                    Text(values[i].1).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6).frame(height: 22)
                    Text(values[i].2).font(.system(size: 13)).foregroundStyle(secondary).frame(height: 18)
                }.frame(maxWidth: .infinity)
                if i < values.count - 1 { Rectangle().fill(secondary.opacity(0.25)).frame(width: 1, height: 48) }
            }
        }.padding(.vertical, 14).padding(.horizontal, 6)
    }

    private var playBadge: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Image(systemName: "play.fill")
            .font(.system(size: 20))
            .foregroundStyle(theme.playGlyph)
            .frame(width: 64, height: 52)
            .background { shape.fill(LinearGradient(colors: [theme.playTop, theme.playBottom], startPoint: .top, endPoint: .bottom)) }
            .overlay { shape.strokeBorder(theme.highlight, lineWidth: 1) }
            .shadow(color: theme.cardShadow, radius: 4, y: 4)
    }

    // MARK: Home
    private func statQuad(_ values: [(String, String, String)]) -> some View {
        HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { i in
                VStack(spacing: 5) {
                    Image(systemName: values[i].0)
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 36, height: 36)
                        .background { naiseRoundFill(theme) }
                        .accessibilityHidden(true)
                    Text(values[i].1)
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .frame(minHeight: 20)
                    Text(values[i].2)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                if i < values.count - 1 {
                    Rectangle().fill(secondary.opacity(0.16)).frame(width: 1, height: 55)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var homeHeader: some View {
        HStack(spacing: 8) {
            NaiseHomeTitle(mode: seasonalBackgroundMode, isDark: dark, active: !processing)
            Spacer(minLength: 2)
            Button { showPremium = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "crown.fill").font(.system(size: 13, weight: .medium))
                    Text("PRO").font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background {
                    glass(Capsule())
                        .overlay {
                            Capsule().strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.55 : 1), .white.opacity(0.08)],
                                                                  startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                        }
                }
            }
            .buttonStyle(NaisePressStyle())
            .naiseShine(Capsule(), active: !processing)
            navCircle("gearshape", size: 18) { settings = true }
        }
        .frame(minHeight: NaiseHomeTitle.height)
        .naiseReveal(revealed, 0)
    }

    private func homeScreen(availableHeight: CGFloat) -> some View {
        // The metadata card remains readable and the import hero takes the
        // remaining safe-area height. Smaller phones can still scroll naturally.
        // The layout helper assumes a 44-point header; the title is taller.
        let titleExtra = NaiseHomeTitle.height - 44
        let heroHeight = NaiseScreenLayout.homeHeroHeight(availableHeight: availableHeight - titleExtra,
                                                          hasVideo: inputURL != nil,
                                                          hasDiagnostic: false)
        return VStack(spacing: 12) {
            homeHeader
            homeImportCard(minimumHeight: heroHeight)
            homeMetadataCard
        }
    }

    private func homeImportCard(minimumHeight: CGFloat) -> some View {
        let orbSize: CGFloat = inputURL == nil ? min(150, max(106, minimumHeight * 0.36)) :
                                              min(118, max(88, minimumHeight * 0.31))
        return NaiseNotchCard("", theme: theme, minimumHeight: minimumHeight) {
            VStack(spacing: 12) {
                NaiseOrb(theme: theme, size: orbSize)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                Text(importingVideo ? "Importing video…" : (inputURL == nil ? "Import a video" : "Video ready"))
                    .font(.system(size: 25, weight: .semibold))
                    .tracking(-0.6)
                    .multilineTextAlignment(.center)
                Text(inputURL == nil
                     ? "Choose a video to optimize for your platform."
                     : "Choose a platform in Enhance, or replace your video.")
                    .font(.system(size: 14))
                    .foregroundStyle(secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 275)
                Button {
                    showVideoPicker = true
                } label: {
                    metalLabel(inputURL == nil ? "Import Video" : "Replace", symbol: inputURL == nil ? "plus" : "arrow.triangle.2.circlepath")
                }
                .buttonStyle(NaisePressStyle())
                .naiseShine(Capsule(), active: !(processing || isSavingToPhotos))
                .disabled(processing || isSavingToPhotos || importingVideo || clearingCache)
                .padding(.top, 10)
                if inputURL == nil {
                    Text("MP4 · MOV · UP TO 4K")
                        .font(.system(size: 11, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(secondary)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .naiseReveal(revealed, 1)
    }

    private var homeMetadataCard: some View {
        NaiseNotchCard("Original Size", theme: theme) {
            VStack(spacing: 0) {
                statQuad([
                    ("timer", inputURL == nil ? "—" : mmss(clip.duration), "Duration"),
                    ("arrow.up.left.and.arrow.down.right", inputURL == nil ? "—" : "\(clip.width)×\(clip.height)", "Resolution"),
                    ("film", inputURL == nil ? "—" : clip.fpsLabel, "Frame Rate"),
                    ("doc", inputURL == nil ? "—" : clip.originalSizeLabel, "Size")
                ])
                if inputURL != nil {
                    Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5)
                        .padding(.vertical, 6)
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Codec").font(.system(size: 11.5)).foregroundStyle(secondary)
                            Text(clip.codec).font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text("Color / HDR").font(.system(size: 11.5)).foregroundStyle(secondary)
                            Text(clip.color).font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 2)
                }
            }
        }
        .naiseReveal(revealed, 2)
    }

    // MARK: Enhance
    private func settingsRow<Trailing: View>(_ symbol: String, title: String, subtitle: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        surface(radius: 18) {
            HStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 18)).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(secondary).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                trailing()
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
        }
    }

    private func segmented(_ options: [String], selection: String, onSelect: @escaping (String) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let on = selection == option
                Button { onSelect(option) } label: {
                    Text(option)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(on ? theme.selText : ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .contentShape(Rectangle())
                        .background { if on { Capsule().fill(theme.selFill) } }
                }
                .buttonStyle(NaiseMicroPressStyle())
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(inactiveFill, in: Capsule())
        .layoutPriority(1)
    }

    private let platformNames = NaiseSocialPolicy.platforms

    private func platformTile(_ name: String, height: CGFloat) -> some View {
        let on = platform == name
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return NaisePlatformIcon(name: name)
            .frame(width: 26, height: 26)
            .scaleEffect(on && !reduceMotion ? 1.025 : 1)
            .foregroundStyle(on ? theme.onMetal : theme.ink.opacity(0.78))
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background {
                if on {
                    shape.fill(metalGradient).overlay { shape.strokeBorder(theme.highlight, lineWidth: 1) }
                } else {
                    shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                        .overlay { shape.strokeBorder(theme.cardStrokeTop.opacity(0.35), lineWidth: 1) }
                }
            }
            .shadow(color: on && dark ? Color.white.opacity(0.13) : .clear, radius: 7)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: on)
    }

    private func qualityRow<Trailing: View>(_ title: String, height: CGFloat, controlWidth: CGFloat,
                                           @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            trailing().frame(width: controlWidth)
        }
        .frame(minHeight: height)
    }

    private func enhanceScreen(wide: Bool, availableHeight: CGFloat, availableWidth: CGFloat) -> some View {
        // The seven rows expand evenly into the safe area on portrait phones.
        // Do not shrink 44pt controls to fit compact screens; retain scrolling.
        let extra = NaiseScreenLayout.enhanceRowExtra(availableHeight: availableHeight,
                                                     wide: wide, processing: processing)
        let controlWidth = NaiseScreenLayout.qualityControlWidth(availableWidth: availableWidth, wide: wide)
        return VStack(spacing: 10) {
            header("Enhance", showsSettings: false).naiseReveal(revealed, 0)
            if wide {
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 10) {
                        platformCard(height: 52)
                        qualityCard(rowHeight: 48, controlWidth: controlWidth)
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: 10) {
                        enhancementCard(rowHeight: 44)
                        enhanceExportControls
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                platformCard(height: 52 + extra)
                qualityCard(rowHeight: 48 + extra, controlWidth: controlWidth)
                enhancementCard(rowHeight: 44 + extra)
                enhanceExportControls
            }
        }
    }

    private func platformCard(height: CGFloat) -> some View {
        NaiseNotchCard("Platform", theme: theme, titleBadge: true) {
            HStack(spacing: 7) {
                ForEach(platformNames, id: \.self) { name in
                    Button {
                        if platform != name {
                            platform = name
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    } label: { platformTile(name, height: height) }
                        .buttonStyle(NaiseMicroPressStyle())
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(platform == name ? .isSelected : [])
                }
            }
            .disabled(processing)
        }
        .naiseReveal(revealed, 1)
    }

    private func qualityCard(rowHeight: CGFloat, controlWidth: CGFloat) -> some View {
        NaiseNotchCard("Quality", theme: theme, titleBadge: true) {
            VStack(spacing: 0) {
                qualityRow("Resolution", height: rowHeight, controlWidth: controlWidth) {
                    segmented(["1080p", "1440p", "4K"], selection: resolution) { resolution = $0 }
                }
                Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5)
                qualityRow("Frame Rate", height: rowHeight, controlWidth: controlWidth) {
                    segmented(["30 FPS", "60 FPS"], selection: "\(selectedFPS) FPS") { selectedFPS = $0 == "30 FPS" ? 30 : 60 }
                }
            }
            .disabled(processing)
        }
        .naiseReveal(revealed, 2)
    }

    private func enhancementCard(rowHeight: CGFloat) -> some View {
        NaiseNotchCard("Enhancement", theme: theme, titleBadge: true) {
            VStack(spacing: 0) {
                NaiseEnhancementRow(title: "Denoise", detail: "Reduces visible video noise and grain for cleaner footage.", symbol: "waveform", isOn: $denoiseEnabled, theme: theme, locked: processing, rowHeight: rowHeight)
                enhancementDivider
                NaiseEnhancementRow(title: "HDR", detail: "Enhances dynamic range and preserves highlights and shadows when supported. OFF exports SDR. Compatibility varies by platform.", symbol: "sun.max", isOn: $hdrEnabled, theme: theme, locked: processing, rowHeight: rowHeight)
                enhancementDivider
                NaiseEnhancementRow(title: "Vivid", detail: "Enhances color vibrancy for richer, more lively footage.", symbol: "drop", isOn: $vividEnabled, theme: theme, locked: processing, rowHeight: rowHeight)
                enhancementDivider
                NaiseEnhancementRow(title: "Adaptive Sharpen", detail: "Enhances fine details and perceived sharpness.", symbol: "viewfinder", isOn: $sharpenEnabled, theme: theme, locked: processing, rowHeight: rowHeight)
            }
        }
        .naiseReveal(revealed, 3)
    }

    private var enhancementDivider: some View {
        Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5)
    }

    private var enhanceExportControls: some View {
        Group {
            if processing {
                VStack(spacing: 6) {
                    exportProgressButton
                    if !activeUploadID.isEmpty {
                        Text("Keep NAISE+ open until upload finishes.")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(secondary)
                            .multilineTextAlignment(.center)
                    }
                }
            } else if terminalLighting == .success {
                Label("Completed · 100%", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.green.opacity(0.12), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.green.opacity(0.55), lineWidth: 1) }
            } else {
                metalButton(terminalLighting == .failed ? "Failed · Try Again" : "Enhance & Export",
                            symbol: terminalLighting == .failed ? "arrow.clockwise" : "sparkles") {
                    if inputURL == nil {
                        failure = "Import a video first (Home → Import Video)."
                    } else if serverURL.isEmpty {
                        failure = "Add your HTTPS tunnel URL in Settings (•••) to export."
                        settings = true
                    } else {
                        beginProcessing()
                    }
                }
                .buttonStyle(NaiseMicroPressStyle())
            }
        }
        .confirmationDialog("Cancel processing?", isPresented: $confirmingCancelExport, titleVisibility: .visible) {
            Button("Cancel Processing", role: .destructive) { cancelCurrentExport() }
            Button("Keep Processing", role: .cancel) { }
        } message: {
            Text("The current export will stop. Your original video is kept.")
        }
        .naiseReveal(revealed, 4)
    }

    @MainActor private func cancelCurrentExport() {
        guard processing, !cancellingExport else { return }
        cancellingExport = true
        let job = activeJobID, upload = activeUploadID, exportID = activeExportID
        let base = activeJobBase, token = activeJobToken
        let taskToCancel = activeTask
        stage = "Cancelling…"
        Task {
            let confirmed: Bool
            if !job.isEmpty { confirmed = await NaiseAPI.cancelJob(id: job, base: base, token: token) }
            else if !upload.isEmpty { confirmed = await NaiseAPI.cancelUpload(id: upload, base: base, token: token) }
            else { confirmed = true }
            let stillCurrent = !exportID.isEmpty && activeExportID == exportID
            taskToCancel?.cancel()
            if !confirmed, stillCurrent { failure = "Cancellation could not be confirmed. The server job may still be processing." }
        }
    }

    private var exportProgressButton: some View {
        let glow = currentProcessLighting?.accent ?? theme.accent
        let fraction = CGFloat(min(max(progress, 0), 100)) / 100
        return GeometryReader { g in
            let cancelWidth = max(88, g.size.width * 0.30)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(stage)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 2)
                        Text("\(progress)%")
                            .font(.system(size: 15, weight: .bold).monospacedDigit())
                            .foregroundStyle(dark ? glow : ink)
                    }
                    GeometryReader { track in
                        ZStack(alignment: .leading) {
                            Capsule().fill(theme.inactiveFill)
                            Capsule().fill(LinearGradient(colors: [glow.opacity(0.78), glow], startPoint: .leading, endPoint: .trailing))
                                .frame(width: track.size.width * fraction)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
                        }
                    }
                    .frame(height: 5)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stage)
                .accessibilityValue("\(progress) percent")
                Rectangle().fill(secondary.opacity(0.25)).frame(width: 1, height: 28)
                Button {
                    confirmingCancelExport = true
                } label: {
                    Label(cancellingExport ? "Stopping…" : "Cancel", systemImage: "xmark.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(Color.red)
                        .frame(width: cancelWidth - 1, height: 56)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NaiseMicroPressStyle())
                .disabled(cancellingExport)
                .accessibilityLabel(cancellingExport ? "Cancelling processing" : "Cancel processing")
            }
            .frame(height: 56)
            .background { glass(Capsule(), strong: true) }
            .overlay { Capsule().strokeBorder(glow.opacity(0.55), lineWidth: 1).allowsHitTesting(false) }
            .shadow(color: glow.opacity(dark ? 0.16 : 0.06), radius: 7)
        }
        .frame(height: 56)
    }

    // MARK: Fullscreen result — the only presentation of an enhanced video.
    private var resultPresentationAvailable: Bool {
        outputs.selected != nil && NaiseSocialPolicy.platforms.contains(resultPlatform) &&
        scenePhase == .active && !processing && !importingVideo && !settings && !clearingCache &&
        !isSavingToPhotos && !showVideoPicker && !showPremium && !showCacheWelcome &&
        !confirmingClearCache && editorRequest == nil && !directShareInProgress &&
        failure == nil && !showInfo
    }

    private var automaticPreviewAvailable: Bool {
        !pendingPreviewJob.isEmpty && pendingPreviewJob == outputs.jobID &&
        stage == "Ready" && progress == 100 && resultPresentationAvailable
    }

    @MainActor
    private func presentCompletedPreview() {
        guard automaticPreviewAvailable else { return }
        openLatestPreview()
    }

    @MainActor
    private func openLatestPreview() {
        guard resultPresentationAvailable, let file = outputs.selected else { return }
        pendingPreviewJob = ""
        do {
            try validatePreviewFile(file)
            editorRequest = NaiseEditorRequest(source: file, tool: .preview,
                                              maxBytes: NaiseSocialPolicy.maxBytes[resultPlatform])
        } catch { failure = error.localizedDescription }
    }

    private func previewError(_ message: String) -> NSError {
        NSError(domain: "Naise+", code: 422, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func validatePreviewFile(_ file: NaiseLocalOutput) throws {
        guard outputs.jobID == file.jobID, outputs.selected?.url == file.url else {
            throw previewError("The selected video has changed.")
        }
        guard file.url.isFileURL, NaiseSocialPolicy.matchesFrameRate(file.frameRate, selected: resultFPS),
              let size = try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber,
              NaiseLocalOutput.exportSizeAllowed(size.int64Value, platform: resultPlatform, variant: file.variant),
              NaiseLocalOutput.isReadableVideoFile(file.url) else {
            throw previewError("Video no longer meets the selected export settings or cannot be opened.")
        }
    }

    // On explicit Share/Open: try a supported native attachment, otherwise
    // save the exact validated output and launch the selected native app.
    // The iOS share sheet is only opened by the explicit long-press option.
    @MainActor
    private func sharePreviewOutput(_ file: NaiseLocalOutput, preferDirect: Bool) async throws -> Bool {
        guard !processing, !clearingCache, !isSavingToPhotos, !directShareInProgress,
              let requestID = editorRequest?.id, scenePhase == .active else {
            throw previewError("Sharing is not available right now. Try again.")
        }
        try validatePreviewFile(file)
        guard preferDirect else { return false }
        let selectedPlatform = resultPlatform
        // WhatsApp exposes no public attach route; the caller opens the iOS share sheet with this exact file.
        if selectedPlatform == "WhatsApp" { return false }
        if let destination = NaiseInstagramStory.destination(for: selectedPlatform),
           UIApplication.shared.canOpenURL(destination) {
            if try await shareInstagramStory(file, destination: destination, requestID: requestID,
                                             selectedPlatform: selectedPlatform) { return true }
        }
        let routes = NaiseSocialAppRoute.urls(for: selectedPlatform)
        guard !routes.isEmpty else { return false }
        // The user chose the app button; without attachment support, saving
        // to their Photos library is needed for manual import in that app.
        try await saveToPhotos(file)
        try Task.checkCancellation()
        guard editorRequest?.id == requestID, scenePhase == .active, resultPlatform == selectedPlatform,
              !processing, !clearingCache else {
            throw previewError("Video saved to Photos. Open \(selectedPlatform) to select it.")
        }
        try validatePreviewFile(file)
        directShareInProgress = true
        defer { directShareInProgress = false }
        for url in routes {
            try Task.checkCancellation()
            guard editorRequest?.id == requestID, scenePhase == .active,
                  resultPlatform == selectedPlatform else {
                throw previewError("Video saved to Photos. Open \(selectedPlatform) to select it.")
            }
            let options: [UIApplication.OpenExternalURLOptionsKey: Any] =
                url.scheme == "https" ? [.universalLinksOnly: true] : [:]
            if await UIApplication.shared.open(url, options: options) { return true }
        }
        throw previewError("Video saved to Photos, but \(selectedPlatform) could not be opened. Open the app manually or hold the Share button for the iOS share menu.")
    }

    @MainActor
    private func shareInstagramStory(_ file: NaiseLocalOutput, destination: URL, requestID: UUID,
                                     selectedPlatform: String) async throws -> Bool {
        directShareInProgress = true
        defer { directShareInProgress = false }
        let data = await NaiseInstagramStory.videoData(for: file)
        try Task.checkCancellation()
        guard editorRequest?.id == requestID, scenePhase == .active, resultPlatform == selectedPlatform,
              !processing, !clearingCache, !isSavingToPhotos else {
            throw previewError("Sharing was interrupted. Try again from the preview.")
        }
        try validatePreviewFile(file)
        guard let data else { return false }
        let board = UIPasteboard.general
        board.setItems([[NaiseInstagramStory.videoKey: data]], options: [
            .expirationDate: Date().addingTimeInterval(300), .localOnly: true
        ])
        let change = board.changeCount
        let opened = await UIApplication.shared.open(destination, options: [:])
        if opened { return true }
        if board.changeCount == change { board.items = [] }
        guard editorRequest?.id == requestID, scenePhase == .active else {
            throw previewError("Sharing was interrupted. Try again.")
        }
        try validatePreviewFile(file)
        return false
    }

    private var serverSettings: some View {
        ScrollView {
            VStack(spacing: 18) {
                settingsHeader
                settingsGroup("Appearance") { appearancePicker }
                settingsGroup("Festive Theme") { festiveThemeRow }
                settingsGroup("Server") {
                    VStack(spacing: 0) {
                        settingsRow("link") {
                            TextField("https://your-tunnel.trycloudflare.com", text: $serverURL)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                                .accessibilityLabel("Server address")
                        }
                        settingsDivider
                        settingsRow("key.fill") {
                            SecureField("X-API-Key (required)", text: $serverToken)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                    .disabled(clearingCache)
                }
                settingsGroup("Storage") { clearCacheRow }
            }
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(theme.ink)
        .tint(theme.accent)
        .presentationDetents([.height(590), .large])
        .presentationBackground {
            LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom], startPoint: .top, endPoint: .bottom)
        }
        .interactiveDismissDisabled(clearingCache)
    }

    private var settingsHeader: some View {
        HStack {
            Text("Settings")
                .font(.system(size: 28, weight: .bold))
                .tracking(-0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button {
                let token = serverToken.trimmingCharacters(in: .whitespacesAndNewlines)
                if NaiseKeychain.save(token) {
                    serverToken = token
                    settings = false
                } else {
                    failure = "Could not save API key securely."
                }
            } label: {
                Text("Done")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.onMetal)
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .background {
                        Capsule().fill(theme.metalGradient)
                            .overlay { Capsule().strokeBorder(theme.highlight, lineWidth: 1) }
                    }
            }
            .buttonStyle(NaisePressStyle())
            .disabled(clearingCache)
        }
    }

    /// Icon-only choice: follow the system, light, dark.
    private var appearancePicker: some View {
        HStack(spacing: 6) {
            ForEach(NaiseAppearance.allCases) { mode in
                let selected = appearanceRaw == mode.rawValue
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { appearanceRaw = mode.rawValue }
                } label: {
                    Image(systemName: mode.symbol)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(selected ? theme.onMetal : theme.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background { if selected { Capsule().fill(theme.metalGradient) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(NaisePressStyle())
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(6)
    }

    private var festiveThemeRow: some View {
        Menu {
            Picker("Theme", selection: $seasonalBackgroundMode) {
                Text("Auto").tag("auto")
                Text("Off").tag("off")
                ForEach(NaiseFestiveTheme.allCases) { festival in
                    Text(festival.title).tag(festival.rawValue)
                }
            }
        } label: {
            settingsRow("sparkles") {
                Text(festiveThemeTitle)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.secondary)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Festive theme")
        .accessibilityValue(festiveThemeTitle)
    }

    private var festiveThemeTitle: String {
        switch seasonalBackgroundMode {
        case "auto": return "Auto"
        case "off": return "Off"
        default: return NaiseFestiveTheme(rawValue: seasonalBackgroundMode)?.title ?? "Auto"
        }
    }

    private var clearCacheRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                confirmingClearCache = true
            } label: {
                settingsRow("trash") {
                    Text(clearingCache ? "Clearing Cache…" : "Clear Cache")
                    Spacer(minLength: 8)
                    if clearingCache { ProgressView() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(NaisePressStyle())
            .opacity(canClearTemporaryCache || clearingCache ? 1 : 0.45)
            .disabled(!canClearTemporaryCache)
            .confirmationDialog(
                "Clear all temporary cache?",
                isPresented: $confirmingClearCache,
                titleVisibility: .visible
            ) {
                Button("Clear Cache", role: .destructive) {
                    Task { await clearTemporaryCache() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("All temporary imports, downloads, edits and the current video preview will be discarded. Save any results you want to keep to Photos first. Photos, saved songs, app settings and active server jobs are not deleted.")
            }
            if let cacheStatus {
                settingsDivider
                Text(cacheStatus)
                    .font(.caption)
                    .foregroundStyle(theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
        }
    }

    private var settingsDivider: some View {
        Rectangle().fill(theme.ink.opacity(0.10)).frame(height: 1).padding(.leading, 50)
    }

    private func settingsRow<Content: View>(_ symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            content()
        }
        .font(.system(size: 16))
        .foregroundStyle(theme.ink)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.secondary)
                .padding(.leading, 6)
                .accessibilityAddTraits(.isHeader)
            content()
                .frame(maxWidth: .infinity)
                .background { glass(RoundedRectangle(cornerRadius: 26, style: .continuous)) }
        }
    }

    private var canClearTemporaryCache: Bool {
        !clearingCache && !processing && !importingVideo && !isSavingToPhotos &&
        !cancellingExport && activeTask == nil && !showVideoPicker &&
        editorRequest == nil && !directShareInProgress
    }

    @MainActor
    private func clearTemporaryCache() async {
        guard canClearTemporaryCache else { return }
        clearingCache = true
        cacheStatus = "Clearing device cache…"
        defer {
            clearingCache = false
            // A completed Clear Cache replays the short welcome, without
            // deleting intentionally saved songs, settings or onboarding state.
            if settings { showCacheWelcome = true }
        }

        // Release the current preview and reset only the in-memory media session
        // before deleting its files. User-confirmed unsaved results are discarded.
        outputs = NaiseResultFiles()
        pendingPreviewJob = ""
        inputURL = nil
        clip = NaiseClipInfo()
        resultPlatform = ""
        resultFPS = 0
        progress = 0
        stage = "Ready"
        page = 0

        // Complete the local operation first; no reachability check or API
        // request is required for local deletion, even in Airplane Mode.
        let local = await Task.detached(priority: .utility) {
            URLCache.shared.removeAllCachedResponses()
            return NaiseTemporaryFiles.clearAll()
        }.value
        let localMessage = local.message
        cacheStatus = localMessage
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = serverToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !token.isEmpty else {
            cacheStatus = localMessage + "\nServer cache not contacted: server settings are incomplete."
            return
        }

        cacheStatus = localMessage + "\nChecking server cache…"
        do {
            let result = try await NaiseAPI.clearCache(base: base, token: token)
            cacheStatus = localMessage + "\n" + result.message
        } catch {
            // Do not report server success if the connection or response failed.
            // The user can repeat Clear Cache when online; no queued deletion.
            cacheStatus = localMessage + "\nServer cleanup not confirmed. Try again when online."
        }
    }

    private func originalPhotoVideoURL(for identifier: String?) async throws -> URL? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        guard let photoAsset = assets.firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: photoAsset)
        // .video is the camera-original resource. .fullSizeVideo is only a fallback
        // for assets whose original resource is not exposed (for example, edited assets).
        let resource = resources.first(where: { $0.type == .video })
            ?? resources.first(where: { $0.type == .fullSizeVideo })
        guard let resource else { return nil }

        let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaiseOriginal_\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "mov" : ext)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(
                    for: resource,
                    toFile: destination,
                    options: options
                ) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            guard let bytes = (attributes[.size] as? NSNumber)?.int64Value, bytes > 0 else {
                throw NSError(domain: "Naise+", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "The original video resource is empty."
                ])
            }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private func copyPickerVideo(from provider: NSItemProvider) async throws -> URL {
        let typeIdentifier = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            ? UTType.movie.identifier : UTType.video.identifier

        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sourceURL else {
                    continuation.resume(throwing: NSError(
                        domain: "Naise+", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Photos could not provide the selected video."]
                    ))
                    return
                }

                let ext = sourceURL.pathExtension.isEmpty ? "mov" : sourceURL.pathExtension
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("NaisePicker_\(UUID().uuidString)")
                    .appendingPathExtension(ext)

                do {
                    try FileManager.default.copyItem(at: sourceURL, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @MainActor private func importVideo(_ result: PHPickerResult?) async {
        guard !isSavingToPhotos, !processing, !importingVideo, !clearingCache, !directShareInProgress, let result else { return }
        importingVideo = true
        defer { importingVideo = false }
        var importedURL: URL?

        do {
            let originalURL = try await originalPhotoVideoURL(for: result.assetIdentifier)
            let url: URL

            if let originalURL {
                url = originalURL
            } else {
                url = try await copyPickerVideo(from: result.itemProvider)
            }
            importedURL = url

            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw NSError(domain: "Naise+", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Video track missing"])
            }

            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let rotated = CGRect(origin: .zero, size: natural).applying(transform)
            let duration = try await asset.load(.duration)
            let durationSeconds = CMTimeGetSeconds(duration)
            guard durationSeconds.isFinite, durationSeconds > 0,
                  rotated.width.isFinite, rotated.height.isFinite,
                  abs(rotated.width) >= 1, abs(rotated.height) >= 1,
                  abs(rotated.width) <= 16384, abs(rotated.height) <= 16384 else {
                throw NSError(domain: "Naise+", code: 422, userInfo: [NSLocalizedDescriptionKey: "Invalid video dimensions or duration."])
            }
            let metadata = try await NaiseClipInfo.readMetadata(asset: asset, track: track)
            // Match the source track's declared frame rate, as shown by Photos.
            // Counting decoded samples divided by rounded asset duration can
            // produce false values (for example 66.67 FPS for a 59.96 FPS clip).
            let sourceFrameRate = try await track.load(.nominalFrameRate)
            let rate = Double(sourceFrameRate).isFinite && sourceFrameRate > 0
                ? Double(sourceFrameRate)
                : 0

            let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let originalBytes = (fileAttributes[.size] as? NSNumber)?.int64Value,
                  originalBytes > 0 else {
                throw NSError(domain: "Naise+", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Could not read imported video file size."])
            }

            guard !processing, !isSavingToPhotos else {
                try? FileManager.default.removeItem(at: url)
                return
            }

            let selectedResourceName: String = {
                if let identifier = result.assetIdentifier {
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                    if let photoAsset = assets.firstObject,
                       let resource = PHAssetResource.assetResources(for: photoAsset).first(where: {
                           $0.type == .video || $0.type == .fullSizeVideo
                       }) {
                        return resource.originalFilename
                    }
                }
                return url.lastPathComponent
            }()

            clip = NaiseClipInfo(
                fileName: selectedResourceName,
                deviceModel: metadata.device,
                codec: metadata.codec,
                cameraDetails: metadata.camera,
                color: metadata.color,
                width: Int(abs(rotated.width)),
                height: Int(abs(rotated.height)),
                fps: rate,
                duration: max(0, durationSeconds),
                originalBytes: originalBytes
            )

            platform = ""
            resolution = ""
            selectedFPS = 0
            denoiseEnabled = false
            hdrEnabled = false
            vividEnabled = false
            sharpenEnabled = false
            resultFPS = 0
            let obsolete = outputs.localURLs.union(inputURL.map { [$0] } ?? [])
            outputs = NaiseResultFiles()
            pendingPreviewJob = ""
            inputURL = url
            for old in obsolete where old != url { NaiseTemporaryFiles.remove(old) }
            progress = 0
            stage = "Ready"
            page = 1
        } catch {
            if let importedURL { try? FileManager.default.removeItem(at: importedURL) }
            failure = error.localizedDescription
        }
    }

    @MainActor
    private func beginProcessing() {

        guard let inputURL, !processing, !isSavingToPhotos, !importingVideo, !clearingCache, !directShareInProgress else { return }

        let base = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let token = serverToken
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !token.isEmpty else {
            failure = "Enter your API key in Settings."
            settings = true
            return
        }

        guard let endpoint = URL(string: base),
              endpoint.scheme == "https",
              endpoint.host != nil,
              endpoint.user == nil,
              endpoint.password == nil,
              endpoint.query == nil,
              endpoint.fragment == nil else {

            failure = "Enter a valid HTTPS server URL."
            settings = true
            return
        }

        guard platformNames.contains(platform) else {
            failure = "Choose your export platform first."
            return
        }
        guard ["1080p", "1440p", "4K"].contains(resolution), [30, 60].contains(selectedFPS) else {
            failure = "Select 1080p, 1440p or 4K and 30 or 60 FPS."
            return
        }

        guard clip.duration.isFinite,
              clip.duration > 0,
              clip.duration <= 60 else {

            failure = "Select a video up to 60 seconds long."
            return
        }

        do {

            let attributes = try FileManager.default
                .attributesOfItem(atPath: inputURL.path)

            guard let size = attributes[.size] as? NSNumber,
                  size.int64Value > 0,
                  size.int64Value <= 300 * 1024 * 1024 else {

                failure = "Video exceeds the 300 MiB upload limit or is empty."
                return
            }

        } catch {

            failure = "Cannot access the selected video."
            return
        }

        processing = true
        progress = 0
        stage = "Uploading"
        cancellingExport = false
        let obsolete = outputs.localURLs
        outputs = NaiseResultFiles()
        pendingPreviewJob = ""
        for old in obsolete { NaiseTemporaryFiles.remove(old) }
        // The platform policy is always active; one final output only.
        let preferred: NaiseVariant = .master
        let selectedPlatform = platform
        resultPlatform = selectedPlatform
        let selectedResolution = resolution
        let selectedFrameRate = selectedFPS
        resultFPS = selectedFrameRate
        let uploadID = UUID().uuidString
        activeUploadID = uploadID
        activeExportID = uploadID
        activeJobID = ""
        activeJobBase = base
        activeJobToken = token
        let selectedHdrMode = hdrEnabled ? "on" : "off"
        let selectedVividMode = vividEnabled ? "on" : "off"
        let selectedDenoiseMode = denoiseEnabled ? "on" : "off"
        let selectedSharpenMode = sharpenEnabled ? "on" : "off"

        activeTask = Task { @MainActor in

            defer {
                // Every terminal path releases the session; the next export starts fresh.
                activeUploadID = ""
                activeJobID = ""
                activeExportID = ""
                activeJobBase = ""
                activeJobToken = ""
                activeTask = nil
                processing = false
                cancellingExport = false
                NaiseProcessingGrace.shared.end()
            }

            var uploadCompleted = false

            do {

                let job = try await NaiseAPI.upload(
                    video: inputURL,
                    uploadID: uploadID,
                    resolution: selectedResolution,
                    fps: selectedFrameRate,
                    hdrMode: selectedHdrMode,
                    vividMode: selectedVividMode,
                    denoiseMode: selectedDenoiseMode,
                    sharpenMode: selectedSharpenMode,
                    platform: selectedPlatform,
                    base: base,
                    token: token,
                    onProgress: { sent, total in
                        let percent = total > 0
                            ? Int(Double(sent) / Double(total) * 20.0)
                            : 0
                        Task { @MainActor in
                            guard processing, activeUploadID == uploadID else { return }
                            progress = max(progress, min(20, percent))
                            stage = "Uploading"
                        }
                    }
                )

                progress = max(progress, 20)
                stage = "Loading job"
                activeUploadID = ""
                outputs = NaiseResultFiles(jobID: job, preferred: preferred)
                activeJobID = job

                uploadCompleted = true

                try await poll(
                    job: job,
                    base: base,
                    token: token
                )
                try Task.checkCancellation()
                if stage == "Ready", progress == 100, outputs.jobID == job, outputs.selected != nil {
                    // Only a fully downloaded, validated and completed job enters preview.
                    pendingPreviewJob = job
                    page = 1
                }

            } catch is CancellationError {

                // A task can be cancelled by the system as well as by the Cancel button.
                // Always release a still-reserved upload so partial chunks do not remain
                // on the backend until its expiry window. DELETE is intentionally
                // idempotent: the Cancel button may already have sent it.
                if !uploadCompleted, !activeUploadID.isEmpty {
                    await NaiseAPI.cancelUpload(
                        id: activeUploadID,
                        base: base,
                        token: token
                    )
                }
                activeUploadID = ""
                stage = "Cancelled"

            } catch {

                if !uploadCompleted, !activeUploadID.isEmpty {
                    // Best-effort cleanup for failed uploads so partial chunks do not
                    // remain staged until the server's one-hour expiry.
                    await NaiseAPI.cancelUpload(
                        id: activeUploadID,
                        base: base,
                        token: token
                    )
                    activeUploadID = ""
                }

                if Task.isCancelled {

                    stage = "Interrupted"

                } else if !uploadCompleted {

                    stage = "Failed"

                    failure = "Upload could not be confirmed: \(error.localizedDescription). The server may already have received the video."

                } else {

                    stage = "Failed"
                    failure = "\(error.localizedDescription). Start a new export."
                }
            }
        }
    }

    private func isRetryableNetworkError(_ error: Error) -> Bool { NaiseAPI.transient(error) }

    @MainActor
    private func poll(
        job: String,
        base: String,
        token: String
    ) async throws {

        let clock = ContinuousClock()

        let deadline = clock.now.advanced(
            by: .seconds(5400)
        )

        var retries = 0

        while true {

            try Task.checkCancellation()

            guard clock.now < deadline else {

                throw NSError(
                    domain: "Naise+",
                    code: 408,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Polling limit reached. The server job may still be running."
                    ]
                )
            }

            do {

                let status = try await NaiseAPI.status(
                    job: job,
                    base: base,
                    token: token
                )

                try Task.checkCancellation()

                let serverProgress = min(100, max(0, status.progress))
                let overallProgress = 20 + Int(Double(serverProgress) * 0.79)
                progress = max(progress, min(99, overallProgress))

                guard activeJobID == job, outputs.jobID == job else { throw CancellationError() }

                if status.isReady(.master) && outputs.files[.master] == nil && outputs.errors[.master] == nil {
                    stage = "Downloading optimized video"
                    try await fetchOutput(.master, job: job, base: base, token: token)
                }
                try Task.checkCancellation()

                switch status.state {
                case "queued":
                    stage = "Queued"
                case "processing":
                    stage = status.stage ?? "Optimizing video"
                case "ready":
                    // Validate the downloaded output before completing the active session.
                    guard outputs.selected != nil else {
                        throw NSError(domain: "Naise+", code: 422, userInfo: [
                            NSLocalizedDescriptionKey: outputs.errors[.master] ?? "No valid video was downloaded."
                        ])
                    }
                    progress = 100
                    stage = "Ready"
                    return

                case "cancelling":
                    stage = "Cancelling…"

                case "cancelled":
                    activeUploadID = ""
                    stage = "Cancelled"
                    progress = 0
                    return

                case "failed":


                    stage = "Failed"

                    throw NSError(
                        domain: "Naise+",
                        code: 5,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                status.error ??
                                "Server failed processing video."
                        ]
                    )

                default:

                    throw NSError(
                        domain: "Naise+",
                        code: 6,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Unexpected server job state."
                        ]
                    )
                }

                retries = 0

            } catch {

                try Task.checkCancellation()

                let nsError = error as NSError

                if nsError.domain == "Naise+" &&
                    [404, 410].contains(nsError.code) {


                    throw NSError(
                        domain: "Naise+",
                        code: nsError.code,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Job expired or no longer exists."
                        ]
                    )
                }

                // iOS may suspend the polling coroutine while another app is open.
                // A background network interruption must not discard the current job.
                if isRetryableNetworkError(error) && UIApplication.shared.applicationState != .active {
                    while UIApplication.shared.applicationState != .active && clock.now < deadline {
                        try Task.checkCancellation()
                        try await Task.sleep(for: .seconds(1))
                    }
                    retries = 0
                    stage = "Checking active job"
                    continue
                }
                guard isRetryableNetworkError(error) else { throw error }
                retries = min(retries + 1, 5)
                let delay = min(30, 2 * (1 << (retries - 1)))
                stage = "Reconnecting · current export"

                try await Task.sleep(
                    for: .seconds(delay)
                )

                continue
            }

            try await Task.sleep(
                for: .seconds(2)
            )
        }
    }

    @MainActor
    private func fetchOutput(_ variant: NaiseVariant, job: String, base: String, token: String) async throws {
        guard outputs.files[variant] == nil, outputs.errors[variant] == nil else { return }
        var downloaded: URL?
        do {
            let url: URL
            switch variant {
            case .master: url = try await NaiseAPI.download(job: job, base: base, token: token)
            case .whatsapp: url = try await NaiseAPI.downloadWhatsApp(job: job, base: base, token: token)
            }
            downloaded = url
            let file = try await NaiseLocalOutput.inspect(url, job: job, variant: variant)
            guard NaiseLocalOutput.exportSizeAllowed(file.bytes, platform: resultPlatform, variant: variant) else {
                throw NSError(domain: "Naise+", code: 422,
                              userInfo: [NSLocalizedDescriptionKey: "Video exceeds the selected platform size limit."])
            }
            guard NaiseSocialPolicy.matchesFrameRate(file.frameRate, selected: resultFPS) else {
                throw NSError(domain: "Naise+", code: 422,
                              userInfo: [NSLocalizedDescriptionKey: "Video does not match the selected exact frame rate."])
            }
            try Task.checkCancellation()
            guard activeJobID == job, outputs.jobID == job else { throw CancellationError() }
            outputs.accept(file)
        } catch {
            if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
            try Task.checkCancellation()
            guard activeJobID == job, outputs.jobID == job else { throw CancellationError() }
            let code = (error as NSError).code
            if isRetryableNetworkError(error) || [401, 403].contains(code) { throw error }
            outputs.failed(variant, message: error.localizedDescription)
        }
    }

    @MainActor
    private func saveToPhotos(_ file: NaiseLocalOutput) async throws {
        guard !isSavingToPhotos, !processing, !clearingCache, !directShareInProgress,
              let requestID = editorRequest?.id else {
            throw previewError("Saving is not available right now.")
        }
        try validatePreviewFile(file)
        let url = file.url
        if outputs.saved.contains(url) { return }
        isSavingToPhotos = true
        defer { isSavingToPhotos = false }

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { throw previewError("No valid video track was found.") }
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else {
            throw previewError("The enhanced video has an invalid duration.")
        }
        guard let usageDescription = Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String,
              !usageDescription.isEmpty else {
            throw previewError("Photos permission is not configured. Use Share to save manually.")
        }
        var auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if auth == .notDetermined { auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard auth == .authorized || auth == .limited else {
            throw previewError("Allow Photos access in iPhone Settings, or use Share.")
        }
        try Task.checkCancellation()
        guard editorRequest?.id == requestID else { throw previewError("The preview has closed.") }
        try validatePreviewFile(file)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            request.addResource(with: .video, fileURL: url, options: options)
        }
        outputs.saved.insert(url)
    }

}


// Decorative SAMPLE only, never misrepresented as footage or as a processed result.
private struct NaiseLandscapeSample: View {
    var showsPlay = true
    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            let h = geometry.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.28, green: 0.29, blue: 0.61), Color(red: 0.83, green: 0.49, blue: 0.68), Color(red: 0.24, green: 0.40, blue: 0.67)],
                    startPoint: .top, endPoint: .bottom)
                Circle()
                    .fill(Color(red: 1, green: 0.77, blue: 0.67).opacity(0.7))
                    .frame(width: h * 0.56, height: h * 0.56)
                    .blur(radius: h * 0.16)
                    .offset(x: w * 0.24, y: -h * 0.20)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.76))
                    p.addLines([
                        CGPoint(x: w * 0.12, y: h * 0.58),
                        CGPoint(x: w * 0.24, y: h * 0.68),
                        CGPoint(x: w * 0.42, y: h * 0.27),
                        CGPoint(x: w * 0.59, y: h * 0.67),
                        CGPoint(x: w * 0.74, y: h * 0.42),
                        CGPoint(x: w, y: h * 0.76),
                        CGPoint(x: w, y: h), CGPoint(x: 0, y: h)
                    ])
                    p.closeSubpath()
                }.fill(Color(red: 0.14, green: 0.23, blue: 0.41))
                Path { p in
                    p.move(to: CGPoint(x: w * 0.32, y: h * 0.49))
                    p.addLines([CGPoint(x: w * 0.42, y: h * 0.27), CGPoint(x: w * 0.51, y: h * 0.49), CGPoint(x: w * 0.43, y: h * 0.41), CGPoint(x: w * 0.39, y: h * 0.44)])
                    p.closeSubpath()
                }.fill(.white.opacity(0.86))
                Rectangle().fill(Color(red: 0.17, green: 0.37, blue: 0.60).opacity(0.84))
                    .frame(height: h * 0.22).frame(maxHeight: .infinity, alignment: .bottom)
                LinearGradient(colors: [.clear, .black.opacity(0.34)], startPoint: .center, endPoint: .bottom)
                if showsPlay {
                    Image(systemName: "play.fill")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 43, height: 43)
                        .background(.black.opacity(0.46), in: Circle())
                        .overlay { Circle().stroke(.white.opacity(0.46), lineWidth: 1) }
                }
            }
            .frame(width: w, height: h)
            .clipped()
        }
    }
}

#Preview { ContentView() }


 // NAISE_MANUAL_CAPTION_V1
struct NaiseCaptionEditor: View {
    @State private var caption = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Caption")
                .font(.headline)

            TextEditor(text: $caption)
                .frame(minHeight: 80)
                .padding(6)
                .background(.thinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            Button {
                UIPasteboard.general.string = caption
                copied = true
            } label: {
                Label(
                    copied ? "Copied" : "Copy Caption",
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(caption.isEmpty)
            .onChange(of: caption) { _ in
                copied = false
            }
        }
        .padding()
    }
}


// MARK: - Premium UI kit (notched cards, raised round buttons, motion, platform icons)

private func naiseHex(_ v: UInt32, _ o: Double = 1) -> Color {
    Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255, opacity: o)
}

extension NaiseTheme {
    var cardTop: Color { isDark ? naiseHex(0x17171A) : Color.white.opacity(0.82) }
    var cardBottom: Color { isDark ? naiseHex(0x0B0B0D) : Color.white.opacity(0.52) }
    var notchFill: Color { isDark ? naiseHex(0x050506) : naiseHex(0xC9CDD4) }
    var roundTop: Color { isDark ? naiseHex(0x2D2D33) : Color.white }
    var roundBottom: Color { isDark ? naiseHex(0x0E0E10) : naiseHex(0xD3D6DC) }
}

/// Raised round button fill used by header / nav / stat chips.
func naiseRoundFill(_ theme: NaiseTheme) -> some View {
    Circle()
        .fill(RadialGradient(colors: [theme.roundTop, theme.roundBottom], center: UnitPoint(x: 0.3, y: 0.25), startRadius: 2, endRadius: 46))
        .overlay { Circle().strokeBorder(LinearGradient(colors: [theme.cardStrokeTop.opacity(0.6), theme.cardStrokeBottom], startPoint: .top, endPoint: .bottom), lineWidth: 1) }
        .shadow(color: theme.cardShadow, radius: 6, y: 4)
}

/// Shared card grid: one readable section heading and consistent insets.
struct NaiseNotchCard<Content: View>: View {
    let title: String
    let theme: NaiseTheme
    let minimumHeight: CGFloat
    let titleBadge: Bool
    let content: Content

    init(_ title: String, theme: NaiseTheme, minimumHeight: CGFloat = 0, titleBadge: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.theme = theme
        self.minimumHeight = minimumHeight
        self.titleBadge = titleBadge
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 25, style: .continuous)
        VStack(alignment: .leading, spacing: titleBadge ? 5 : 10) {
            if !title.isEmpty {
                if titleBadge {
                    Text(title.uppercased())
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(theme.ink)
                        .padding(.horizontal, 20)
                        .frame(height: 25)
                        .background {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(theme.isDark ? Color.black.opacity(0.72) : Color.white.opacity(0.82))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(theme.cardStrokeTop.opacity(0.7), lineWidth: 1)
                                }
                        }
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .frame(minHeight: 16, alignment: .leading)
                }
            }
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, titleBadge ? 10 : 12)
        .frame(maxWidth: .infinity)
        .frame(minHeight: minimumHeight)
        .background {
            shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                .overlay { shape.strokeBorder(LinearGradient(colors: [theme.cardStrokeTop.opacity(0.5), theme.cardStrokeBottom], startPoint: .top, endPoint: .bottom), lineWidth: 1) }
                .shadow(color: theme.cardShadow, radius: 12, y: 7)
        }
    }
}

struct NaisePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.06 : 0)
            // Quick to sink, springy on release. Runs only on touch, never in a loop.
            .animation(reduceMotion ? nil : configuration.isPressed
                       ? .easeOut(duration: 0.10)
                       : .spring(response: 0.38, dampingFraction: 0.52), value: configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light), trigger: configuration.isPressed) { _, pressed in pressed }
    }
}

/// Staggered fade / rise entrance. Respects Reduce Motion.
struct NaiseReveal: ViewModifier {
    let on: Bool
    let order: Int
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        let shown = on || reduce
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 6)
            .animation(reduce ? nil : .easeOut(duration: 0.24).delay(Double(order) * 0.035), value: on)
    }
}

/// Light sweep that crosses a button every few seconds.
struct NaiseShine<S: Shape>: ViewModifier {
    let shape: S
    let active: Bool
    @State private var run = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content
            .overlay {
                if active && !reduce {
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, Color.white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width * 0.35)
                            .offset(x: run ? g.size.width * 1.2 : -g.size.width * 0.45)
                    }
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .task(id: active) {
                guard active && !reduce else { return }
                while !Task.isCancelled {
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { run = false }
                    try? await Task.sleep(nanoseconds: 1_300_000_000)
                    withAnimation(.easeInOut(duration: 1.0)) { run = true }
                    try? await Task.sleep(nanoseconds: 3_200_000_000)
                }
            }
    }
}

extension View {
    func naiseReveal(_ on: Bool, _ order: Int) -> some View { modifier(NaiseReveal(on: on, order: order)) }
    func naiseShine<S: Shape>(_ shape: S, active: Bool = true) -> some View { modifier(NaiseShine(shape: shape, active: active)) }
}

/// Silver orb with floating icon and expanding ripple rings.
struct NaiseOrb: View {
    let theme: NaiseTheme
    var size: CGFloat = 124
    @State private var go = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        ZStack {
            ForEach(0..<2, id: \.self) { i in
                Circle()
                    .stroke(theme.ink.opacity(0.35), lineWidth: 1)
                    .scaleEffect(go ? 1.75 : 1)
                    .opacity(go ? 0 : 0.55)
                    .animation(reduce ? nil : .easeOut(duration: 3.4).repeatForever(autoreverses: false).delay(Double(i) * 1.7), value: go)
            }
            Circle()
                .fill(RadialGradient(colors: [theme.metalLight, theme.metalDeep], center: UnitPoint(x: 0.32, y: 0.25), startRadius: 4, endRadius: 100))
                .overlay { Circle().strokeBorder(theme.highlight, lineWidth: 1.5) }
                .shadow(color: theme.cardShadow, radius: 18, y: 12)
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: size * 0.37, weight: .light))
                .foregroundStyle(theme.onMetal)
                .offset(y: go ? -size * 0.048 : 0)
                .animation(reduce ? nil : .easeInOut(duration: 1.8).repeatForever(autoreverses: true), value: go)
        }
        .frame(width: size, height: size)
        .onAppear { go = true }
        .accessibilityHidden(true)
    }
}

/// A short press animation; no perpetual motion and respects Reduce Motion.
private struct NaiseMicroPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .brightness(configuration.isPressed ? 0.06 : 0)
            // Quick to sink, springy on release. Runs only on touch, never in a loop.
            .animation(reduceMotion ? nil : configuration.isPressed
                       ? .easeOut(duration: 0.10)
                       : .spring(response: 0.38, dampingFraction: 0.52), value: configuration.isPressed)
            .sensoryFeedback(.impact(weight: .light), trigger: configuration.isPressed) { _, pressed in pressed }
    }
}

private struct NaiseEnhancementRow: View {
    let title: String
    let detail: String
    let symbol: String
    @Binding var isOn: Bool
    let theme: NaiseTheme
    let locked: Bool
    let rowHeight: CGFloat
    @State private var showDetail = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 24)
                .foregroundStyle(isOn ? theme.ink : theme.secondary)
                .scaleEffect(isOn && !reduceMotion ? 1.025 : 1)
                .shadow(color: isOn && theme.isDark ? .white.opacity(0.22) : .clear, radius: 4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOn)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Button {
                showDetail = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(theme.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NaiseMicroPressStyle())
            .accessibilityLabel("About \(title)")
            .popover(isPresented: $showDetail) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    Button("Done") { showDetail = false }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(16)
                .frame(idealWidth: 260, maxWidth: 290)
                .presentationCompactAdaptation(.popover)
            }
            Button {
                isOn.toggle()
                UISelectionFeedbackGenerator().selectionChanged()
            } label: {
                NaiseMiniToggle(isOn: isOn, theme: theme)
                    .frame(width: 50, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NaiseMicroPressStyle())
            .disabled(locked)
            .accessibilityLabel(title)
            .accessibilityValue(isOn ? "On" : "Off")
        }
        .frame(minHeight: rowHeight)
    }
}

/// Compact silver switch; only animates on a real setting change.
struct NaiseMiniToggle: View {
    let isOn: Bool
    let theme: NaiseTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(theme.inactiveFill)
            if isOn {
                Capsule().fill(theme.metalGradient)
            }
            Capsule().strokeBorder(theme.cardStrokeTop.opacity(0.45), lineWidth: 1)
            Circle()
                .fill(isOn ? theme.onMetal : theme.secondary)
                .frame(width: 20, height: 20)
                .padding(3)
        }
        .frame(width: 44, height: 26)
        .shadow(color: isOn && theme.isDark ? .white.opacity(0.16) : .clear, radius: 5)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOn)
    }
}

private enum NaiseProcessLight: Equatable {
    case uploading, processing, downloading, success, failed, cancelled

    var accent: Color {
        switch self {
        case .uploading: return Color(red: 0.25, green: 0.55, blue: 1)
        case .processing: return Color(red: 0.55, green: 0.76, blue: 1)
        case .downloading: return Color(red: 0.78, green: 0.80, blue: 0.85)
        case .success: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    var trail: [Color] {
        switch self {
        case .processing:
            return [.clear, .clear, .blue.opacity(0.22), .blue, .cyan, .white, .purple, .purple.opacity(0.20), .clear]
        default:
            return [.clear, .clear, accent.opacity(0.20), accent, accent.opacity(0.95), .white.opacity(0.75), accent, .clear, .clear]
        }
    }
}

/// UI-only edge lighting. Rendered only while the app is active.
/// One animated narrow gradient and a soft glow; no video rendering or timers on the server.
private struct NaiseProcessEdgeLighting: View {
    let light: NaiseProcessLight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: reduceMotion || light == .failed || light == .cancelled || light == .success)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let cycle = time.truncatingRemainder(dividingBy: 12.0) / 12.0
            let angle = Angle.degrees(reduceMotion ? 0 : cycle * 360)
            let terminal = light == .failed || light == .cancelled || light == .success
            let pulse = terminal || reduceMotion ? 1.0 : 0.92 + 0.08 * sin(time * 2 * .pi / 6.0)
            let colors = terminal || reduceMotion
                ? [light.accent.opacity(0.50), light.accent, light.accent.opacity(0.85), light.accent.opacity(0.50)]
                : light.trail
            let gradient = AngularGradient(colors: colors, center: .center, angle: angle)
            let shape = RoundedRectangle(cornerRadius: 37, style: .continuous)
            ZStack {
                shape.strokeBorder(gradient, lineWidth: 3)
                    .blur(radius: 3)
                    .opacity(terminal ? 0.48 : 0.28 * pulse)
                shape.strokeBorder(gradient, lineWidth: 1.5)
                    .opacity(terminal ? 1.0 : 0.82 * pulse)
            }
            .padding(2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Accurate platform marks sourced from Simple Icons (https://github.com/simple-icons/simple-icons).
/// Rasterized at 160px for crisp template rendering. Embedded so no new Xcode resource references
/// or downloads are needed. The images preserve the source silhouettes and use NAISE+ theme colors.
struct NaisePlatformIcon: View {
    let name: String

    private static let images: [String: UIImage] = {
        let encoded: [String: String] = [
            "Instagram": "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",
            "Threads": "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",
            "TikTok": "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",
            "Facebook": "iVBORw0KGgoAAAANSUhEUgAAAKAAAACgCAYAAACLz2ctAAAACXBIWXMAAGJsAABibAELYb+sAAAAGXRFWHRTb2Z0d2FyZQB3d3cuaW5rc2NhcGUub3Jnm+48GgAADflJREFUeJztnXmwXEUVh78zBAKJhGIRIQiGsKkk7EsESiOgEmRXUVFBBItNxRKKxdICrEJTKFoCgrIJRBESXEBAQEWDhBBKKxIgQCAQQgAJhBAgQtaff/Sdl3nPmTfLXfou/VXdmvdm5nafN+83p+/tPue0SSLQHzMbAmwJjAI2BzZuONYFNojeunb0uCJ6XAK8AyxqOF4C5gHPS1qZvvXFwqosQDMbCowBxkbHTsB2wBbAkIS7WwksAJ4GZgGPRI+PSVqWcF+FoVICNLMNgQ8D+wL7AHsAQ70aBcuAfwLTouM+Sa/7NSk7Si1AMzNgN+AgYAIwDljLq1HtWQk8CNwF/AmYqRL/k0opQDPbEfgMcAxuSC0y84E/AFOAaWUTY2kEaGabAccBJ1B80bViDnANcL2kl30bkwSFF6CZ7Q+cChzGmrvSsrMCuA24XNK9vo2JQyEFaGZrA0cAZwB7ezbHNw8DPwZ+I2lFuzfnjUIJ0MzWwQ2x5+Lm6QJrmA9cCPyySEIshACjieFjge/iJocDrXkW+B4wSdIq38a0I/cCNLMDgJ/gJooDnfMEcIakO30bMhi5FaCZbQ9cDBzi25aCcytwpqSnfRvSjJpvAwZiZkPM7GzcxXUQX3wOBx4xs/Oja+hckSsPaGZ7Alfj1mQDyfMwcKKkf/o2pE4uPGCD15tGEF+a7AxMN7OJ0VSWd7x7QDMbBUwC9vNqSPWYAXzR97WhVw9oZp/GhSQF8WXP3sC/zOxIn0Z4EaCZrWVmE4HJwPo+bAgAMAL4rZn9NJprzZzMh2Az2wgX2bF/ph0H2vFn4LOSFmfZaaYCNLPRwB3A+zPrNNANTwMHS3oqqw4zG4LNbG9gOkF8eWZb3F1yZtfkmQjQzCYAfwM2zaK/QCw2Bu42s49n0VnqAjSzQ4HfAeul3VcgMYYBfzSzo9LuKFUBmtnnceJbN81+AqmwDnCzmX0uzU5SuwmJ5pcmk3x6YyBbVgHHSJqcRuOpCDC6frgN/ymPgWRYDhwl6Y6kG05cgGY2HpdOGIbdcvE28AlJ/0iy0UQFaGYfwAUUbJhYo4E88Rqwj6Qnk2owMQGa2Sa4eb5tE2kwkFeeBT6UVFpoIgKMaqxMJWSo9coK4K2G30eQ7woO04HxkpbHbSgpAV4JfDV2Q+VjBfAk8CgwG1ec6OWGxyWS3ml2YhQcsD4wHBgJvAdXqat+jI6O9+FnpuHnkk6J20hsAZrZicBVcQ0pCUuBvwP3APcBs5PwEoMRCXU0rtDSntHjOLIR5fGSrovTQCwBmtmuwANU+453KS66ZxJwf9qC6wQzm4fzjGnzNu568OFeG+j5W2Jmw4Abqa74ZgGXAjdLetO3MZ5YD/i1me0p6e1eGoizFHcx1YxsmQecBOwm6eoKi6/OjsBFPZ8tqesD+CSwGlCFjreA04AhvXxmWR64L0mWn81qYEIvtnZ9DWhmI3B3dVWqzTIDOFbSHN+GdEKG14CNzAfGdDsi9DIET6Ra4psI7FsU8XlkK+D73Z7UlQeMImWnkpN84pRZDZwu6TLfhnSLJw8I7jPbT9L0Tk/oWEhmthZwWTfnFJiVwOeKKD7P1IDLzKxjjXQjphNxmfVV4JuSpvg2oqDsBny50zd3NARHNx5PApv1bFZxuFjSmb6NiIPHIbjOQmB7SUvavbFTD3gO1RDfvcBZvo0oAZsCHX2J23rAKMzqGcpfwWApsLOkub4NiUsOPCC4edNtJC0c7E2deMBzKb/4AM4ug/hyxLtwReQHZVAPGO298QzlT6mcCewhabVvQ5IgJx4Q3KgyejAv2M4DfoPyiw/ggrKIL2cMxy1ftqSlB4yiXebjMuXLzExgd/kulJggOfKA4PJItpK0tNmLg3nAr1B+8QFcWCbx5ZCNcFtsNKWpB4x2mXwc2CE9u3LBq8AWeQgiTZKceUCAJyR9oNkLrTzgRyi/+ABuKpv4csr7W1XcaiXAqiQY3eDbgArRVFP/NwRHFUxfoPyh9gsklTKsLIdDMLj8kZEasBt8s5yQT1F+8QH81bcB7YgikDbHTYWNwP2/DJfu2chi4E3gzVZpnjlgPeBI4JeNTzYT4NGZmOOfXAkwSq8cB4wH9sVtur0VXe6BbGbLyW9FsqMZIMB+Q7CZbYobfvP6ByTJeyW94NuIaLXpZNw10kjP5qTNCmBzSYvqTwy8CTmSaohvgW/xmeMM4CngPMovPnDe/IjGJwYK8ODsbPHKoz47N7N1cZVjf4RbtK8S/TTWJ8CowFBV9u7wJsDoxmIKAzxBhTiwcZ+6Rg+4H9X5Nvr0gOdQ7W1oRwD71H9pFODHsrfFG5ltxNKImY0EvuOj75zRp7WBHrAqvOip37OoxhxrO/q0ZpLq13+vU50PZ1ivxXR6JQpvewW3B0fV+S+woaTldQ+4O9UR3+KsxRfxUYL46gwDdoU1Q/Ce/mzJnERqG/fABE/95pW9YI0Aq5JwDm7N1Ad7eeo3r+wEawS4k0dDsmaZp37D7gH9GQtQiyZGP+jZmCzJPFokyq0Oe6f0Z4yZ1Wq4uLEqZL7V8REBXYV13m4ZDmxZA0Z5NiRrfMTLDffQZxEYVQO29m1FxvjI/w3TL83Zuooe0AdBgM3ZugZs4duKClCFop69sEUNeLdvKwKVZZMa1ah+EMgnG9eATXxbEagsm9RwAYKBgA82qAFDfVsRqCzr1IB1fFsRqCxDgwADPhlquE1Z8rw9/EBOwpUN7pWFkmYlZUwnmNm7ySbkbSzw4wz6SYrVQ3BFY4qUDfdg1gKKi6RXgL+k3Y+ZbZN2HwmzvIYrJB0oB0ULLA4CLBlFE+CyIMCSEJVVHuPbji75bw2XIhcoPqMp3qLCouABy0PRhl+A12q4fRwCxaeIiWWLa8A831YEEmEX3wb0wAs14FnfVgQSoYhD8PNBgCXAzDYgf1XxO+G5GvGWtQL5YCdc9fyi8VwNeA4/mWKB5Cji8CtgTi3aV+I/vq0JxKKIAlwg6Y16tpbXot2B2BRxCmY2rEkXnOHRkEAMoto+RVuCA3gE1gjwQY+GBOKxHcVMfJ8B/T1g2LS5mBTx+g8aBRhtnTTXqzmBXini9d9Lkp6H/iUjwnVgMSniEtzU+g+NApzuwZBAfIroAe+t/9AowDs8GBKIgZltDLzXtx090Jcf0ydASfOAQiX7BAp5AzJXUl/8wcCyYbdlbEwgHkUU4O8bfxm4N/Ct5H8vs3HRxtq9Uqa84ANSaDNt+js5SX0HLqLiedycYFmPKY1/cxYHcHgO/u48HAuBtRo/m35DsNyn9UcCgXSYImlV4xPNSsfemJExgerxq4FP/J8AJd1PiI4JJM9cmsQctCqefVW6tgQqyPXRJV4/WgnwBkLCeiA5VgDXNHuhqQAlvQ5MSdOiQKW4RVLTXeoH27/iFykZE6geP2v1QksBSpoOPJSKOYEq8YCkaa1ebLeDzwUJGxOoHhMHe3FQAUq6kxAnGOidx4DbB3tDJ3uYBS8Y6JXzmk29NNJWgJL+BNyfmEmBqvAv4Hft3tTpLo4XxrMlUEHObef9oEMBSroL+HNskwJV4W5JHemlm31sT8XPdveBYrESOKPTN3csQElPAz/sxaJApbhE0mOdvrnbnbx/QMgfDrRmAV3OmnQlQElvA6d1c06gUnxN0hvdnNCtB0TS3cAt3Z4XKD03Sbq125O6FmDEyTh3GwgAvAR8vZcTexJgVEvmC8Cqdu8NlB4BJ0p6tZeTe/WASLoP+H6v5wdKw0+jmIGe6FmAERcAf4/ZRqC4PAScE6eBWAKMUuyOAxbHaSdQSF4FPiNpWZxG4npAJM0HPouL+w9Ug1XAMdH/PhaxBQgQrfudnERbgULwrU7XetuRiAABJF1Lm+jXQCm4WtIlSTWWmAAjvg1MTrjNQH64EzglyQYTFWAU/3Uc8ECS7QZywT9wNx0rk2w0aQ9ItPPSwYStH8rELOBwSYkXK0hcgACSlgAHEURYBh4GDpSUylRbKgKEPhEeSJioLjIzceJ7Ja0OUhMggKSlwGGEpKYiMgM4oNc13k5JVYAAkt4EJhBySorEnTjxpb7ClboAASS9hRNhYvNHgdS4HjgiGr1SJxMBgls3lnQ6cBJh2S6PCBdccrykzP4/mQmwjqQrgU8Cr2fdd6AlbwFHSTq/k1zeJMlcgNC3drwP8KSP/gP9mA3sLekPPjr3IkAASY8DuxKuC30yCdhL0mxfBngTILgsu+i68EhcfFkgG5YAx0o6NqubjVZ4FWCdyP2Pwd3+B9LlL8BYSZN8GwI5ESCApJeBQ4Bv4L6hgWRZgsvp/nh9s+g8kBsBgoumkXQpsA3u2nC1Z5PKwu04r3d51ne57ciVAOtIWhRdG+6HqzMX6I1HcR7v0Dx5vUZyKcA6UaH0vXCT1ws9m1MkXsZ9ZrskFTqfFrkWIICk1dHk9Va4DzVUZGjNItxqxg6Srhy4MWAeyb0A60haFglxW1ytwuc8m5QnXgLOBkZFqxmFuYkrjADrREK8AtgOOIFqb6w4Czge2FrSRVHQR6EonADrSFoh6VpJY4FxwJVAV6XBCso7uG1Px0vaWdJ1cZPDfVJYATYiaYakk4CROI9QtgBY4f6mrwEjJX1J0lTPNiXCEN8GJEm0rHQdcJ2ZjcJF3RwCjAfW9WVXj6wEpgO3ApPzOo0Sl1IJsBFJ83Cb5P3MzIYBB+AEmedC688A9wF3AfdkEZHsG8vZxHgpMbPDgYHhTm8A/8Yl/jwETJX0Qta2+aa0HjBnvAhcATwFzMHFQc7N27KYD/4HvKuTth4X9m0AAAAASUVORK5CYII=",
            "WhatsApp": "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"
        ]
        return encoded.compactMapValues { value in
            guard let data = Data(base64Encoded: value) else { return nil }
            return UIImage(data: data)
        }
    }()

    var body: some View {
        Group {
            if let mark = Self.images[name] {
                Image(uiImage: mark)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "square.grid.2x2")
                    .resizable()
                    .scaledToFit()
            }
        }
        .accessibilityLabel(name)
    }
}


// MARK: - Fullscreen result preview (9:16 portrait / 16:9 landscape)

enum NaiseOrientation {
    /// Lock the current app page (or fullscreen preview) to its requested orientation.
    @MainActor static func lock(landscape: Bool) {
        NaiseAppDelegate.orientationMask = landscape ? .landscape : .portrait
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first(where: { $0.activationState == .foregroundInactive }) else { return }
        let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
        var controller = window?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        let matches = landscape ? scene.interfaceOrientation.isLandscape : scene.interfaceOrientation == .portrait
        guard !matches else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { error in
            // iOS can refuse a geometry request during a presentation transition.
            // Preserve the mask; the page/scene activation or cover dismissal reapplies it.
            print("Naise orientation:", error.localizedDescription)
        }
    }
}

final class NaisePlayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct NaisePlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> NaisePlayerUIView {
        let view = NaisePlayerUIView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: NaisePlayerUIView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

struct NaiseFullscreenPlayer: View {
    let player: AVPlayer
    let startLandscape: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var landscape = false
    @State private var playing = true
    @State private var showControls = true
    @State private var position: Double = 0
    @State private var duration: Double = 0
    @State private var scrubbing = false
    @State private var observer: Any?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            NaisePlayerSurface(player: player).ignoresSafeArea()
            if showControls { controls.transition(.opacity) }
        }
        .contentShape(Rectangle())
        .onTapGesture { toggleControls() }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onAppear { start() }
        .onDisappear { stop() }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack {
                Button { close() } label: {
                    Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close")
                Spacer()
                Text("Enhanced").font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                HStack(spacing: 2) {
                    ForEach([false, true], id: \.self) { isLandscape in
                        Button { setLandscape(isLandscape) } label: {
                            Text(isLandscape ? "16:9" : "9:16")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(landscape == isLandscape ? Color.black : Color.white)
                                .padding(.horizontal, 12).frame(height: 30)
                                .background(landscape == isLandscape ? Color.white : Color.clear, in: Capsule())
                        }
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
            }
            Spacer(minLength: 0)
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Text(timeString(position)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    Slider(
                        value: Binding(get: { position }, set: { position = $0 }),
                        in: 0...max(duration, 0.1),
                        onEditingChanged: { editing in
                            scrubbing = editing
                            if !editing { seek(to: position) }
                        }
                    )
                    .tint(.white)
                    Text(timeString(duration)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
                Button { togglePlay() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .frame(width: 64, height: 64)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel(playing ? "Pause" : "Play")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).frame(height: 120)
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).frame(height: 180)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    private func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func start() {
        landscape = startLandscape
        NaiseOrientation.lock(landscape: landscape)
        if let d = player.currentItem?.duration.seconds, d.isFinite { duration = d }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { time in
            if !scrubbing { position = time.seconds }
            if let d = player.currentItem?.duration.seconds, d.isFinite { duration = d }
            playing = player.timeControlStatus != .paused
        }
        player.seek(to: .zero)
        player.play()
        playing = true
        scheduleHide()
    }

    private func stop() {
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        hideTask?.cancel()
        player.pause()
        // ContentView's fullScreenCover onDismiss restores the page orientation.
    }

    private func close() {
        dismiss()
    }

    private func setLandscape(_ value: Bool) {
        landscape = value
        NaiseOrientation.lock(landscape: value)
        scheduleHide()
    }

    private func togglePlay() {
        if playing { player.pause() } else { player.play() }
        playing.toggle()
        scheduleHide()
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        scheduleHide()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        if showControls { scheduleHide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled && playing && !scrubbing {
                withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
            }
        }
    }
}

// MARK: - Seasonal background (visual only, no backend or export dependency)

private enum NaiseFestiveTheme: String, CaseIterable, Identifiable {
    case christmas, newYear, lunarNewYear, ramadan, aidilfitri, aidiladha
    case deepavali, thaipusam, wesak, awalMuharram, maulidurRasul
    case labourDay, agongBirthday, merdeka, malaysiaDay, kaamatan, gawai, midAutumn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .christmas: return "Christmas"
        case .newYear: return "New Year"
        case .lunarNewYear: return "Chinese New Year"
        case .ramadan: return "Ramadan"
        case .aidilfitri: return "Hari Raya Aidilfitri"
        case .aidiladha: return "Hari Raya Aidiladha"
        case .deepavali: return "Deepavali"
        case .thaipusam: return "Thaipusam"
        case .wesak: return "Wesak"
        case .awalMuharram: return "Awal Muharram"
        case .maulidurRasul: return "Maulidur Rasul"
        case .labourDay: return "Labour Day"
        case .agongBirthday: return "Agong's Birthday"
        case .merdeka: return "Hari Merdeka"
        case .malaysiaDay: return "Malaysia Day"
        case .kaamatan: return "Kaamatan"
        case .gawai: return "Gawai"
        case .midAutumn: return "Mid-Autumn Festival"
        }
    }

    static func resolve(mode: String, on now: Date) -> NaiseFestiveTheme? {
        switch mode {
        case "off": return nil
        case "auto": return automatic(on: now)
        default: return NaiseFestiveTheme(rawValue: mode)
        }
    }

    /// Motifs people expect in one color keep it in every theme; others use the theme palette.
    static func naturalTint(_ glyph: String, isDark: Bool) -> Color? {
        switch glyph {
        case "naise.bungaraya", "naise.lantern", "flag.fill":
            return isDark ? Color(red: 0.86, green: 0.26, blue: 0.33) : Color(red: 0.67, green: 0.15, blue: 0.23)
        case "naise.masjid", "naise.ketupat", "naise.feather", "leaf.fill", "leaf":
            return isDark ? Color(red: 0.20, green: 0.65, blue: 0.43) : Color(red: 0.07, green: 0.40, blue: 0.25)
        case "naise.moonstar", "naise.kudam", "naise.padi", "naise.mooncake", "naise.candle":
            return isDark ? Color(red: 0.90, green: 0.70, blue: 0.32) : Color(red: 0.56, green: 0.38, blue: 0.08)
        case "naise.pelita", "naise.diya", "flame.fill":
            return isDark ? Color(red: 0.94, green: 0.48, blue: 0.16) : Color(red: 0.68, green: 0.31, blue: 0.08)
        case "naise.lotus":
            return isDark ? Color(red: 0.93, green: 0.55, blue: 0.70) : Color(red: 0.68, green: 0.26, blue: 0.44)
        case "naise.wau":
            return isDark ? Color(red: 0.27, green: 0.48, blue: 0.88) : Color(red: 0.16, green: 0.34, blue: 0.67)
        default: return nil
        }
    }

    /// Thin festive edges around the silver Home title, plus an optional glow.
    struct TitleStyle {
        let top: UInt32
        let bottom: UInt32
        var glow: UInt32?
    }

    var titleStyle: TitleStyle {
        switch self {
        case .newYear: return TitleStyle(top: 0x8FE3EE, bottom: 0xB05A9A)
        case .lunarNewYear: return TitleStyle(top: 0xF04A50, bottom: 0xB41E28)
        case .aidilfitri: return TitleStyle(top: 0xF2C45A, bottom: 0x1D8A50)
        case .aidiladha: return TitleStyle(top: 0xF0A04A, bottom: 0x1D8A50)
        case .awalMuharram: return TitleStyle(top: 0xF2B44A, bottom: 0x1D8A50)
        case .maulidurRasul: return TitleStyle(top: 0xBFE9F0, bottom: 0x1D8A50)
        case .malaysiaDay: return TitleStyle(top: 0xEE4038, bottom: 0x24368E)
        case .christmas: return TitleStyle(top: 0xFFFFFF, bottom: 0x1D7A46)
        case .thaipusam: return TitleStyle(top: 0xFFD98A, bottom: 0xA8641A, glow: 0xE8962A)
        case .ramadan: return TitleStyle(top: 0x5AD08C, bottom: 0x1D8A50, glow: 0x22A860)
        case .labourDay: return TitleStyle(top: 0x8FD0D8, bottom: 0xD8A82A)
        case .wesak: return TitleStyle(top: 0xF47AA4, bottom: 0xC08A78)
        case .agongBirthday: return TitleStyle(top: 0xF0C050, bottom: 0xB02A28)
        case .merdeka: return TitleStyle(top: 0xEE3A44, bottom: 0x24489E)
        case .deepavali: return TitleStyle(top: 0xF08A3A, bottom: 0x7A3A9A)
        case .kaamatan: return TitleStyle(top: 0xF2B44A, bottom: 0x2A8A4A)
        case .gawai: return TitleStyle(top: 0xF2B44A, bottom: 0xB0402A)
        case .midAutumn: return TitleStyle(top: 0xFFD98A, bottom: 0xB4402A)
        }
    }

    /// Background light for each celebration: upper right, then lower left.
    var wash: (UInt32, UInt32) {
        switch self {
        case .newYear: return (0x4A5ACB, 0xA8487E)
        case .lunarNewYear: return (0xD3242F, 0xB8651A)
        case .ramadan: return (0x12804A, 0x8A6A1E)
        case .aidilfitri: return (0x169A54, 0x9A7A1E)
        case .aidiladha: return (0x147A48, 0xA0702A)
        case .deepavali: return (0xC2571A, 0x7A2FA0)
        case .thaipusam: return (0xC07A14, 0x8A3A12)
        case .wesak: return (0xC2487A, 0xB0803A)
        case .awalMuharram: return (0x147A5A, 0x8A6A1E)
        case .maulidurRasul: return (0x168A5E, 0x3A7A8A)
        case .merdeka: return (0xC42430, 0x2440A8)
        case .malaysiaDay: return (0x2440A8, 0xC42430)
        case .labourDay: return (0x3A6A86, 0xA87A14)
        case .agongBirthday: return (0xB8860E, 0xA82028)
        case .christmas: return (0xB42430, 0x14784A)
        case .kaamatan: return (0xB8860E, 0x2A7A3A)
        case .gawai: return (0x2A7A3A, 0xB0502A)
        case .midAutumn: return (0xB87A1E, 0x8A2A4A)
        }
    }

    /// Full title artwork from the asset catalog; the remaining themes draw small ornaments instead.
    var titleArt: String? {
        titleMotifs.isEmpty ? "festive-title-\(rawValue)" : nil
    }

    var titleMotifs: [String] {
        switch self {
        case .kaamatan: return ["naise.padi", "leaf.fill", "naise.padi"]
        case .gawai: return ["naise.feather", "naise.padi", "leaf.fill"]
        case .midAutumn: return ["art.lantern", "naise.mooncake", "hare.fill"]
        default: return []
        }
    }

    static func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    // Small, familiar seasonal motifs; never enter the video composition.
    var glyphs: [String] {
        switch self {
        case .christmas: return ["snowflake", "naise.snow", "snowflake", "art.giftred", "naise.snow", "snowflake", "naise.snow", "snowflake", "naise.snow", "snowflake", "art.giftgreen", "naise.snow", "snowflake", "naise.snow"]
        case .newYear: return ["art.fireworkgold", "art.fireworkteal", "art.fireworkpink", "sparkle"]
        case .lunarNewYear: return ["art.lantern", "art.angpau", "art.mandarin", "art.lantern", "art.angpau", "naise.firecracker", "art.lantern"]
        case .ramadan: return ["art.crescent", "art.fanous", "star.fill", "art.masjid", "sparkle", "art.fanous", "star.fill"]
        case .aidilfitri: return ["art.moonstar", "art.ketupat", "art.duitraya", "art.ketupat", "art.pelita", "art.duitraya", "art.ketupat"]
        case .aidiladha: return ["art.moonstar", "art.masjid", "art.sheep", "star.fill", "art.sheep", "sparkle", "art.sheep"]
        case .deepavali: return ["art.diya", "art.candle", "art.kolam", "art.diya", "art.candle", "art.kolam", "art.diya"]
        case .thaipusam: return ["art.pot", "art.diya", "art.peacock", "art.pot", "art.diya", "art.peacock", "sparkle"]
        case .wesak: return ["art.lotus", "art.candle", "art.lotus", "art.lotus", "art.candle", "art.lotus", "art.lotus"]
        case .awalMuharram: return ["art.moonstar", "star.fill", "art.goldstar", "sparkle"]
        case .maulidurRasul: return ["art.masjid", "art.goldstar", "art.moonstar", "sparkle"]
        case .labourDay: return ["art.gear", "art.wrench", "art.gear", "art.hardhat", "art.gear", "art.wrench", "art.gear"]
        case .agongBirthday: return ["art.crown", "art.flag", "star.fill", "art.hibiscus", "sparkle", "art.flag", "star.fill"]
        case .merdeka: return ["art.flag", "art.hibiscus", "art.flag", "star.fill", "art.flag", "art.hibiscus", "art.map"]
        case .malaysiaDay: return ["art.hibiscus", "art.flag", "naise.wau", "art.map"]
        case .kaamatan: return ["naise.padi", "leaf.fill", "naise.padi", "naise.padi"]
        case .gawai: return ["naise.feather", "leaf.fill", "naise.padi", "leaf"]
        case .midAutumn: return ["naise.mooncake", "art.lantern", "hare.fill", "art.lantern"]
        }
    }

    func colors(isDark: Bool) -> [Color] {
        // Keep the original Dark Mode palette; deepen the pigments on Silver.
        let gold = isDark ? Color(red: 0.90, green: 0.70, blue: 0.32) : Color(red: 0.56, green: 0.38, blue: 0.08)
        let silver = isDark ? Color(red: 0.70, green: 0.78, blue: 0.87) : Color(red: 0.28, green: 0.34, blue: 0.42)
        let emerald = isDark ? Color(red: 0.20, green: 0.65, blue: 0.43) : Color(red: 0.07, green: 0.40, blue: 0.25)
        let red = isDark ? Color(red: 0.86, green: 0.26, blue: 0.33) : Color(red: 0.67, green: 0.15, blue: 0.23)
        let blue = isDark ? Color(red: 0.27, green: 0.48, blue: 0.88) : Color(red: 0.16, green: 0.34, blue: 0.67)
        let amber = isDark ? Color(red: 0.94, green: 0.48, blue: 0.16) : Color(red: 0.68, green: 0.31, blue: 0.08)
        let violet = isDark ? Color(red: 0.66, green: 0.44, blue: 0.85) : Color(red: 0.47, green: 0.29, blue: 0.63)
        switch self {
        case .christmas: return [silver, silver, silver, red, silver, silver, gold]
        case .newYear: return [silver, gold, violet]
        case .lunarNewYear: return [red, gold, amber]
        case .ramadan, .aidilfitri, .aidiladha: return [emerald, gold, silver]
        case .deepavali: return [amber, gold, violet]
        case .thaipusam: return [gold, amber, emerald]
        case .wesak: return [gold, silver, violet]
        case .awalMuharram, .maulidurRasul: return [emerald, silver, gold]
        case .merdeka, .malaysiaDay: return [red, silver, blue, gold]
        case .labourDay: return [silver, gold, amber]
        case .agongBirthday: return [gold, silver, gold, red]
        case .kaamatan, .gawai: return [gold, emerald, amber]
        case .midAutumn: return [gold, red, silver]
        }
    }

    /// Position (0...1 of the screen) and look of one motif at a moment in time.
    struct Pose {
        var x = 0.5
        var y = 0.5
        var scale = 1.0
        var degrees = 0.0
        var opacity = 1.0
    }

    /// Every celebration has its own movement. Pure math: no timers, no stored state.
    func pose(index: Int, count: Int, seconds t: Double) -> Pose {
        let glyph = glyphs[index % glyphs.count]
        let seed = Double(index)
        let slot = (seed + 0.5) / Double(max(1, count))
        let a = Self.loop(seed * 0.618033989 + 0.11)
        let b = Self.loop(seed * 0.381966011 + 0.07)
        let size = 0.55 + Double(index % 4) * 0.13
        var p = Pose(x: a, y: b, scale: size)

        switch self {
        case .christmas: // Snow: falls, sways and turns.
            let f = Self.loop(b + t * (0.022 + Double(index % 3) * 0.005))
            p.x = a + 0.035 * sin(t * 0.6 + seed * 1.7)
            p.y = f
            p.degrees = t * (index % 2 == 0 ? 14 : -11)
            p.opacity = Self.edgeFade(f)
        case .newYear: // Fireworks open at a new spot every few seconds, then fade.
            let clock = t / (3.6 + 0.5 * Double(index % 3)) + b
            let f = Self.loop(clock)
            let round = clock.rounded(.down)
            p.x = 0.10 + 0.80 * Self.loop(round * 0.618 + a)
            p.y = 0.06 + 0.80 * Self.loop(round * 0.382 + b)
            p.scale = 0.5 + 2.9 * (1 - pow(1 - f, 3))
            p.opacity = min(1, f * 10) * (1 - f)
        case .lunarNewYear: // Lanterns and firecrackers swing from the top while ang pow and oranges drift down.
            if glyph == "art.lantern" || glyph == "naise.firecracker" {
                let swing = sin(t * 1.1 + seed * 0.8)
                p.x = slot + 0.012 * swing
                p.y = 0.08 + 0.06 * Double(index % 3)
                p.scale = size * 1.2
                p.degrees = 11 * swing
            } else {
                p = Self.flutter(p, x: a, start: b, seed: seed, seconds: t)
            }
        case .ramadan: // Crescent glows, lanterns sway from the top, a masjid stands still, stars twinkle.
            switch glyph {
            case "art.crescent":
                p = Pose(x: 0.80, y: 0.14, scale: 1.8 + 0.05 * sin(t * 0.8), degrees: 0, opacity: 0.85 + 0.15 * sin(t * 0.8))
            case "art.fanous":
                let swing = sin(t * 0.9 + seed)
                p.x = 0.08 + 0.10 * seed + 0.010 * swing
                p.y = 0.10 + 0.06 * Double(index % 2)
                p.scale = 1.2
                p.degrees = 9 * swing
            case "art.masjid":
                p = Pose(x: 0.82, y: 0.88, scale: 2.0, degrees: 0, opacity: 0.85)
            default:
                let glow = 0.5 + 0.5 * sin(t * 0.9 + seed * 2.1)
                p.y = 0.05 + b * 0.75
                p.scale = size * (0.70 + 0.16 * glow)
                p.opacity = 0.30 + 0.70 * glow
            }
        case .aidilfitri: // Moon and star glow, ketupat swing, duit raya flutters down, pelita flickers.
            switch glyph {
            case "art.moonstar":
                p = Pose(x: 0.80, y: 0.13, scale: 1.7 + 0.05 * sin(t * 0.8), degrees: -14,
                         opacity: 0.85 + 0.15 * sin(t * 0.8))
            case "art.ketupat":
                let swing = sin(t * 1.0 + seed * 1.3)
                p.x = 0.10 + 0.09 * seed + 0.012 * swing
                p.y = 0.09 + 0.05 * Double(index % 3)
                p.scale = size * 1.2
                p.degrees = 13 * swing
            case "art.pelita":
                p = Self.flame(p, x: 0.14, y: 0.88, seed: seed, seconds: t)
            default:
                p = Self.flutter(p, x: a, start: b, seed: seed, seconds: t)
            }
        case .aidiladha: // Moon over a still masjid; sheep stroll along the bottom; stars twinkle.
            switch glyph {
            case "art.moonstar":
                p = Pose(x: 0.18, y: 0.13, scale: 1.7 + 0.05 * sin(t * 0.7), degrees: 0, opacity: 0.85 + 0.15 * sin(t * 0.7))
            case "art.masjid":
                p = Pose(x: 0.82, y: 0.80, scale: 2.0, degrees: 0, opacity: 0.85)
            case "art.sheep":
                let f = Self.loop(slot + t * 0.014)
                p.x = -0.10 + 1.20 * f
                p.y = 0.90 - 0.006 * abs(sin(t * 3.0 + seed))
                p.scale = 1.05 + 0.10 * Double(index % 3)
                p.degrees = 2.5 * sin(t * 3.0 + seed)
                p.opacity = Self.edgeFade(f)
            default:
                let glow = 0.5 + 0.5 * sin(t * 0.9 + seed * 2.1)
                p.y = 0.05 + b * 0.55
                p.scale = size * 0.8
                p.opacity = 0.30 + 0.70 * glow
            }
        case .deepavali: // Diyas and candles flicker along the bottom; kolam patterns turn slowly above.
            if glyph == "art.kolam" {
                p = Pose(x: index % 2 == 0 ? 0.16 : 0.84, y: index % 2 == 0 ? 0.15 : 0.32,
                         scale: 1.9, degrees: t * (index % 2 == 0 ? 7 : -7), opacity: 0.85)
            } else {
                p = Self.flame(p, x: slot, y: 0.87 - 0.03 * Double(index % 2), seed: seed, seconds: t)
            }
        case .thaipusam: // Lamps flicker below, pots bob, peacock feathers drift down, sparks rise.
            switch glyph {
            case "art.diya":
                p = Self.flame(p, x: index % 2 == 0 ? 0.70 : 0.28, y: 0.88, seed: seed, seconds: t)
            case "art.pot":
                p.x = index % 2 == 0 ? 0.10 : 0.90
                p.y = 0.86 + 0.008 * sin(t * 0.9 + seed)
                p.scale = 1.5
            case "art.peacock":
                p = Self.flutter(p, x: index == 2 ? 0.18 : 0.80, start: b, seed: seed, seconds: t)
            default:
                let f = Self.loop(b + t * 0.04)
                p.x = a + 0.05 * sin(f * 9 + seed)
                p.y = 1 - f
                p.opacity = Self.edgeFade(f)
            }
        case .wesak: // Lotuses float across water near the bottom.
            let f = Self.loop(slot + t * 0.010)
            let bob = sin(t * 0.8 + seed * 1.4)
            p.x = -0.06 + 1.12 * f
            p.y = 0.80 + 0.045 * Double(index % 3) + 0.010 * bob
            p.scale = size * 1.2
            p.degrees = 5 * bob
            p.opacity = Self.edgeFade(f)
        case .awalMuharram: // Moon and stars rise and set along an arc.
            let f = Self.loop(slot + t * 0.012)
            p.x = -0.05 + 1.10 * f
            p.y = 0.50 - 0.38 * sin(f * Double.pi)
            p.opacity = Self.edgeFade(f)
        case .maulidurRasul: // Soft light that slowly expands and dims.
            let breath = 0.5 - 0.5 * cos(t * 0.5 + seed * 0.9)
            p.x = 0.5 + (a - 0.5) * (0.75 + 0.25 * breath)
            p.y = 0.40 + (b - 0.5) * (0.65 + 0.25 * breath)
            p.scale = size * (0.75 + 0.45 * breath)
            p.opacity = 0.30 + 0.70 * breath
        case .labourDay: // Gears turn against each other, wrenches rock, a helmet bobs.
            p.y = 0.08 + 0.84 * b
            p.scale = 1.1 + 0.35 * Double(index % 3)
            switch glyph {
            case "art.gear": p.degrees = t * (index % 4 == 0 ? 16 : -16)
            case "art.wrench": p.degrees = 18 * sin(t * 1.2 + seed)
            default: p.y += 0.010 * sin(t * 1.1)
            }
        case .agongBirthday: // The crown shines above while flags, hibiscus and stars fall like confetti.
            if glyph == "art.crown" {
                p = Pose(x: 0.80, y: 0.15, scale: 1.8 + 0.06 * sin(t * 0.9), degrees: 5 * sin(t * 0.5), opacity: 1)
            } else {
                p = Self.flutter(p, x: a, start: b, seed: seed, seconds: t)
            }
        case .merdeka: // Flags stream past in a wave.
            let f = Self.loop(slot + t * 0.028)
            p.x = -0.06 + 1.12 * f
            p.y = 0.20 + 0.22 * Double(index % 3) + 0.045 * sin(f * 4 * Double.pi - t * 0.8)
            p.degrees = 12 * cos(f * 4 * Double.pi - t * 0.8)
            p.opacity = Self.edgeFade(f)
        case .malaysiaDay: // United ring turning together.
            let angle = slot * 2 * Double.pi + t * 0.14
            p.x = 0.5 + 0.38 * cos(angle)
            p.y = 0.38 + 0.24 * sin(angle)
        case .kaamatan: // Leaves tumble down, swinging side to side.
            let f = Self.loop(b + t * (0.020 + Double(index % 3) * 0.004))
            let swing = sin(t * 1.0 + seed * 1.9)
            p.x = a + 0.075 * swing
            p.y = f
            p.degrees = 42 * swing
            p.opacity = Self.edgeFade(f)
        case .gawai: // Leaves lifted in a widening spiral.
            let f = Self.loop(slot + t * 0.020)
            let angle = f * 5 * Double.pi + seed
            p.x = 0.5 + (0.12 + 0.30 * f) * cos(angle)
            p.y = 1 - f
            p.degrees = f * 540
            p.opacity = Self.edgeFade(f)
        case .midAutumn: // Sky lanterns released: drift up and grow distant.
            let f = Self.loop(b + t * (0.013 + Double(index % 3) * 0.003))
            p.x = a + 0.03 * sin(t * 0.35 + seed)
            p.y = 1 - f
            p.scale = size * (1.35 - 0.75 * f)
            p.degrees = 4 * sin(t * 0.6 + seed)
            p.opacity = Self.edgeFade(f)
        }
        return p
    }

    /// A paper packet falling: swings side to side and tilts with the swing.
    private static func flutter(_ base: Pose, x: Double, start: Double, seed: Double, seconds t: Double) -> Pose {
        var p = base
        let f = loop(start + t * 0.024)
        let swing = sin(t * 0.9 + seed * 1.7)
        p.x = x + 0.055 * swing
        p.y = f
        p.scale = base.scale * 1.15
        p.degrees = 24 * swing
        p.opacity = edgeFade(f)
        return p
    }

    private static func flame(_ base: Pose, x: Double, y: Double, seed: Double, seconds t: Double) -> Pose {
        let flicker = 0.6 * sin(t * 5.1 + seed * 2.3) + 0.4 * sin(t * 8.3 + seed * 4.1)
        return Pose(x: x, y: y, scale: base.scale * (1.25 + 0.045 * flicker), degrees: 0,
                    opacity: 0.84 + 0.16 * flicker)
    }

    private static func loop(_ value: Double) -> Double { value - value.rounded(.down) }
    private static func edgeFade(_ f: Double) -> Double { min(1, min(f, 1 - f) * 10) }

    // Malaysia's published 2026–2027 holiday dates are used in preference to
    // lunar estimates. Dates subject to official moon sighting can be changed
    // by the user with the appearance picker. No calendar/network permissions.
    private static let published: [Int: [(NaiseFestiveTheme, Int, Int)]] = [
        2026: [(.thaipusam, 2, 1), (.lunarNewYear, 2, 17), (.aidilfitri, 3, 21),
               (.aidiladha, 5, 27), (.wesak, 5, 31), (.awalMuharram, 6, 17),
               (.maulidurRasul, 8, 25), (.deepavali, 11, 8)],
        2027: [(.thaipusam, 1, 22), (.lunarNewYear, 2, 6), (.aidilfitri, 3, 10),
               (.aidiladha, 5, 17), (.wesak, 5, 20), (.awalMuharram, 6, 6),
               (.maulidurRasul, 8, 15), (.deepavali, 10, 28)]
    ]

    static func automatic(on now: Date, timeZone: TimeZone = .current) -> NaiseFestiveTheme? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = timeZone
        let year = gregorian.component(.year, from: now)
        let today = gregorian.startOfDay(for: now)
        var closest: (theme: NaiseFestiveTheme, days: Int)?

        func consider(_ theme: NaiseFestiveTheme, _ y: Int, _ m: Int, _ d: Int,
                      before: Int, after: Int) {
            guard let date = gregorian.date(from: DateComponents(year: y, month: m, day: d)),
                  let difference = gregorian.dateComponents([.day],
                      from: gregorian.startOfDay(for: date), to: today).day,
                  difference >= -before, difference <= after else { return }
            let distance = abs(difference)
            if closest == nil || distance < (closest?.days ?? Int.max) {
                closest = (theme, distance)
            }
        }
        // Include adjacent years so New Year works correctly across December/January.
        for y in (year - 1)...(year + 1) {
            for (theme, month, day) in published[y] ?? [] {
                consider(theme, y, month, day, before: 1, after: theme == .aidilfitri ? 4 : (theme == .lunarNewYear ? 1 : 2))
            }
            consider(.christmas, y, 12, 25, before: 5, after: 1)
            consider(.newYear, y, 1, 1, before: 4, after: 2)
            consider(.merdeka, y, 8, 31, before: 2, after: 1)
            consider(.malaysiaDay, y, 9, 16, before: 1, after: 1)
            consider(.labourDay, y, 5, 1, before: 1, after: 0)
            // Official birthday: first Monday of June.
            if let june = gregorian.date(from: DateComponents(year: y, month: 6, day: 1)) {
                let weekday = gregorian.component(.weekday, from: june)
                consider(.agongBirthday, y, 6, 1 + (9 - weekday) % 7, before: 0, after: 0)
            }
            consider(.kaamatan, y, 5, 30, before: 0, after: 1)
            consider(.gawai, y, 6, 1, before: 0, after: 1)
        }
        if let closest { return closest.theme }

        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = timeZone
        let lunar = chinese.dateComponents([.month, .day], from: now)
        if lunar.isLeapMonth != true, let month = lunar.month, let day = lunar.day {
            if month == 8 && (14...16).contains(day) { return .midAutumn }
            if published[year] == nil && month == 1 && (1...4).contains(day) { return .lunarNewYear }
        }

        if published[year] != nil {
            // Ramadan windows use the official calendar dates; other special
            // Islamic days take precedence in the nearest-date logic above.
            let windows: [Int: (Int, Int, Int, Int)] = [2026: (2, 19, 3, 21), 2027: (2, 8, 3, 10)]
            if let w = windows[year],
               let start = gregorian.date(from: DateComponents(year: year, month: w.0, day: w.1)),
               let end = gregorian.date(from: DateComponents(year: year, month: w.2, day: w.3)),
               today >= gregorian.startOfDay(for: start), today < gregorian.startOfDay(for: end) {
                return .ramadan
            }
        } else {
            // Beyond published years use the device's Islamic calendar for
            // approximate Hijri timing. Local observance may differ by a day.
            var hijri = Calendar(identifier: .islamicUmmAlQura)
            hijri.timeZone = timeZone
            let parts = hijri.dateComponents([.month, .day], from: now)
            if let month = parts.month, let day = parts.day {
                if month == 9 { return .ramadan }
                if month == 10 && (1...5).contains(day) { return .aidilfitri }
                if month == 12 && (9...12).contains(day) { return .aidiladha }
                if month == 1 && (1...2).contains(day) { return .awalMuharram }
                if month == 3 && (11...13).contains(day) { return .maulidurRasul }
            }
        }
        // Deepavali, Thaipusam and Wesak need future Malaysian calendar updates;
        // manual mode remains available instead of guessing their dates.
        return nil
    }
}

private struct NaiseSeasonalGlyph: View {
    let name: String

    var body: some View {
        Group {
            switch name {
            case "naise.ketupat":
                ZStack {
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(lineWidth: 1.4)
                        .rotationEffect(.degrees(45))
                        .padding(4)
                    Path { path in
                        path.move(to: CGPoint(x: 9, y: 3))
                        path.addLine(to: CGPoint(x: 21, y: 15))
                        path.move(to: CGPoint(x: 3, y: 9))
                        path.addLine(to: CGPoint(x: 15, y: 21))
                        path.move(to: CGPoint(x: 15, y: 3))
                        path.addLine(to: CGPoint(x: 3, y: 15))
                        path.move(to: CGPoint(x: 21, y: 9))
                        path.addLine(to: CGPoint(x: 9, y: 21))
                    }
                    .stroke(lineWidth: 1)
                    .frame(width: 24, height: 24)
                    .scaleEffect(0.72)
                }
                .frame(width: 24, height: 24)
            case "naise.lantern":
                VStack(spacing: 1) {
                    Capsule().frame(width: 9, height: 2)
                    ZStack {
                        Ellipse().strokeBorder(lineWidth: 1.5).frame(width: 19, height: 15)
                        Ellipse().strokeBorder(lineWidth: 1).frame(width: 9, height: 15)
                    }
                    Capsule().frame(width: 9, height: 2)
                    Rectangle().frame(width: 1.4, height: 4)
                }
            case "naise.diya":
                VStack(spacing: 0) {
                    Image(systemName: "flame.fill").font(.system(size: 12))
                    Image(systemName: "oval.bottomhalf.filled").font(.system(size: 20))
                }
            case "naise.lotus":
                ZStack(alignment: .bottom) {
                    Capsule().strokeBorder(lineWidth: 1.3).frame(width: 8, height: 17).rotationEffect(.degrees(-35), anchor: .bottom)
                    Capsule().strokeBorder(lineWidth: 1.3).frame(width: 8, height: 17)
                    Capsule().strokeBorder(lineWidth: 1.3).frame(width: 8, height: 17).rotationEffect(.degrees(35), anchor: .bottom)
                    Capsule().frame(width: 18, height: 1.3)
                }
                .frame(width: 24, height: 24)
            case _ where name.hasPrefix("art."):
                Image("festive-art-" + name.dropFirst(4)).resizable().scaledToFit()
            case _ where NaiseFestiveArt.contains(name):
                NaiseFestiveArt(name: name)
            default:
                Image(systemName: name).font(.system(size: 22, weight: .regular))
            }
        }
        .frame(width: 28, height: 28)
    }
}

/// Owns calendar refresh and motion gating independently of ContentView's
/// presentation/lifecycle modifier chain, keeping SwiftUI type inference small.
struct NaiseSeasonalLayer: View {
    let mode: String
    let isDark: Bool
    let permitsMotion: Bool
    let gentle: Bool
    var behindTitle = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var now = Date()

    private var festival: NaiseFestiveTheme? {
        NaiseFestiveTheme.resolve(mode: mode, on: now)
    }

    var body: some View {
        ZStack {
            Color.clear
            if let festival {
                NaiseSeasonalBackground(festival: festival, isDark: isDark,
                    animate: phase == .active && !reduceMotion && permitsMotion, gentle: gentle,
                    behindTitle: behindTitle)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            now = Date()
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { now = Date() }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Two-line Home title with artwork for the active celebration, a light sweep and a springy entrance.
private struct NaiseHomeTitle: View {
    static let height: CGFloat = 92
    let mode: String
    let isDark: Bool
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false
    @State private var swept = false

    var body: some View {
        let festival = NaiseFestiveTheme.resolve(mode: mode, on: Date())
        // Letters and artwork must keep their relative positions, so the whole title scales as one.
        ViewThatFits(in: .horizontal) {
            title(festival, scale: 1)
            title(festival, scale: 0.85)
            title(festival, scale: 0.68)
        }
        .onAppear { arrived = true }
        .task(id: active) {
            guard active, !reduceMotion else { return }
            while !Task.isCancelled {
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) { swept = false }
                try? await Task.sleep(for: .seconds(2.2))
                withAnimation(.easeInOut(duration: 1.3)) { swept = true }
                try? await Task.sleep(for: .seconds(3.4))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video Enhancement")
        .accessibilityAddTraits(.isHeader)
    }

    private func title(_ festival: NaiseFestiveTheme?, scale: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: -10 * scale) {
            HStack(alignment: .bottom, spacing: 10 * scale) {
                line("Video", festival, scale)
                if let festival, !festival.titleMotifs.isEmpty { ornaments(festival, scale) }
            }
            line("Enhancement", festival, scale)
        }
        .fixedSize()
        .overlay {
            if active && !reduceMotion {
                // Light crossing the letters only.
                GeometryReader { space in
                    LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 60 * scale, height: space.size.height * 1.6)
                        .rotationEffect(.degrees(18))
                        .offset(x: swept ? space.size.width + 40 : -110 * scale, y: -space.size.height * 0.3)
                }
                .mask {
                    VStack(alignment: .leading, spacing: -10 * scale) {
                        label("Video", scale)
                        label("Enhancement", scale)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let art = festival?.titleArt {
                // Artwork canvas: 416 x 150 units, letters starting at (24, 40).
                Image(art)
                    .resizable()
                    .frame(width: 241 * scale, height: 87 * scale)
                    .offset(x: -14 * scale, y: -15 * scale)
                    // Ornaments spring into place when Home opens.
                    .scaleEffect(arrived || reduceMotion ? 1 : 0.7, anchor: .leading)
                    .opacity(arrived || reduceMotion ? 1 : 0)
                    .animation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.6).delay(0.15), value: arrived)
                    .allowsHitTesting(false)
            }
        }
    }

    private func line(_ text: String, _ festival: NaiseFestiveTheme?, _ scale: CGFloat) -> some View {
        let style = festival?.titleStyle
        // The letters stay silver in every theme.
        let face = isDark
            ? [NaiseFestiveTheme.color(0xFFFFFF), NaiseFestiveTheme.color(0xAEB5BE)]
            : [NaiseFestiveTheme.color(0x3A3F47), NaiseFestiveTheme.color(0x14161A)]
        return ZStack {
            if let style {
                label(text, scale)
                    .foregroundStyle(NaiseFestiveTheme.color(style.bottom))
                    .shadow(color: isDark ? style.glow.map { NaiseFestiveTheme.color($0).opacity(0.75) } ?? .clear : .clear, radius: 7 * scale)
                    .offset(x: 0.8 * scale, y: 1.1 * scale)
                if festival == .christmas {
                    // Snow resting on the top edge of every letter.
                    label(text, scale).foregroundStyle(NaiseFestiveTheme.color(0xC8202F)).offset(x: 0.5 * scale, y: 0.6 * scale)
                    label(text, scale).foregroundStyle(NaiseFestiveTheme.color(0xDCE9F6)).offset(y: -2.6 * scale)
                    label(text, scale).foregroundStyle(.white).offset(y: -1.8 * scale)
                    label(text, scale).foregroundStyle(.white).offset(y: -1.0 * scale)
                } else {
                    label(text, scale).foregroundStyle(NaiseFestiveTheme.color(style.top)).offset(x: -0.4 * scale, y: -0.9 * scale)
                }
            }
            label(text, scale).foregroundStyle(LinearGradient(colors: face, startPoint: .top, endPoint: .bottom))
        }
    }

    private func label(_ text: String, _ scale: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 32 * scale, weight: .bold))
            .tracking(-0.9 * scale)
            .lineLimit(1)
    }

    private func ornaments(_ festival: NaiseFestiveTheme, _ scale: CGFloat) -> some View {
        let names = festival.titleMotifs
        let colors = festival.colors(isDark: isDark)
        let sizes: [CGFloat] = [29 * scale, 25 * scale, 22 * scale]
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(names.indices, id: \.self) { index in
                NaiseSeasonalGlyph(name: names[index])
                    .foregroundStyle(NaiseFestiveTheme.naturalTint(names[index], isDark: isDark)
                                     ?? colors[index % colors.count])
                    .scaleEffect(sizes[index] / 24)
                    .frame(width: sizes[index], height: sizes[index])
            }
        }
        .padding(.bottom, 9 * scale)
    }
}

private struct NaiseSeasonalBackground: View {
    let festival: NaiseFestiveTheme
    let isDark: Bool
    let animate: Bool
    let gentle: Bool
    let behindTitle: Bool
    @State private var breathe = false

    var body: some View {
        let wash = festival.wash
        ZStack {
            RadialGradient(colors: [NaiseFestiveTheme.color(wash.0).opacity(isDark ? 0.40 : 0.24), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 380)
                .scaleEffect(breathe ? 1.18 : 1, anchor: .topTrailing)
                .opacity(breathe ? 1 : 0.78)
                .animation(animate ? .easeInOut(duration: 4.5).repeatForever(autoreverses: true) : nil, value: breathe)
            RadialGradient(colors: [NaiseFestiveTheme.color(wash.1).opacity(isDark ? 0.32 : 0.20), .clear],
                           center: .bottomLeading, startRadius: 0, endRadius: 330)
                .scaleEffect(breathe ? 1 : 1.18, anchor: .bottomLeading)
                .opacity(breathe ? 0.78 : 1)
                .animation(animate ? .easeInOut(duration: 5.5).repeatForever(autoreverses: true) : nil, value: breathe)
            GeometryReader { geometry in
                if animate {
                    // Display-rate timeline so motion stays fluid; fewer glyphs keep it light.
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                        particles(in: geometry.size, seconds: context.date.timeIntervalSinceReferenceDate)
                    }
                } else {
                    particles(in: geometry.size, seconds: 0)
                }
            }
        }
        .onChange(of: animate, initial: true) { _, active in breathe = active }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Dims motifs as they pass behind the Home title so the letters stay easy to read.
    private func titleFade(_ pose: NaiseFestiveTheme.Pose) -> Double {
        guard behindTitle else { return 1 }
        let dx = max(0, pose.x - 0.60) / 0.08
        let dy = max(0, pose.y - 0.20) / 0.05
        return min(1, 0.12 + max(dx, dy))
    }

    private func particles(in size: CGSize, seconds: Double) -> some View {
        let glyphs = festival.glyphs
        let colors = festival.colors(isDark: isDark)
        // Snow needs more pieces to read as snowfall; its motifs are the simplest.
        let count = festival == .christmas ? (gentle ? 8 : 16) : (gentle ? 4 : 7)
        let strength = (isDark ? 0.46 : 0.62) * (gentle ? 0.8 : 1.0)
        return ZStack {
            ForEach(0..<count, id: \.self) { index in
                let pose = festival.pose(index: index, count: count, seconds: seconds)
                let glyph = glyphs[index % glyphs.count]
                NaiseSeasonalGlyph(name: glyph)
                    .foregroundStyle(NaiseFestiveTheme.naturalTint(glyph, isDark: isDark)
                                     ?? colors[index % colors.count])
                    .scaleEffect(CGFloat(pose.scale))
                    .rotationEffect(.degrees(pose.degrees))
                    .opacity((glyph.hasPrefix("art.") ? 0.90 : strength) * pose.opacity * titleFade(pose))
                    .position(x: size.width * CGFloat(pose.x), y: size.height * CGFloat(pose.y))
            }
        }
    }
}
