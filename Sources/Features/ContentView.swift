import UIKit
import SwiftUI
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
private struct NaiseShareItem: Identifiable { let id = UUID(); let url: URL }
private struct NaiseShareSheet: UIViewControllerRepresentable {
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
    @AppStorage("naiseServerURL") private var serverURL = ""
    @State private var serverToken = ""
    // Only track the current processing session in memory. Never restore an old job.
    @State private var activeJobID = ""
    @State private var activeExportID = ""
    @State private var activeJobBase = ""
    @State private var activeJobToken = ""
    @AppStorage(NaiseAppearance.storageKey) private var appearanceRaw = NaiseAppearance.system.rawValue
    @State private var showVideoPicker = false
    @State private var importingVideo = false
    @State private var cancellingExport = false
    @State private var inputURL: URL?
    @State private var outputs = NaiseResultFiles()
    @State private var clip = NaiseClipInfo()
    @State private var importDiagnostic = ""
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
    @State private var confirmingClearCache = false
    @State private var clearingCache = false
    @State private var cacheStatus: String?
    @State private var pendingShareJob = ""
    @State private var platformSharePrompt = false
    @State private var shareItem: NaiseShareItem?
    @State private var directShareInProgress = false
    @State private var isSavingToPhotos = false
    @State private var player: AVPlayer?
    @State private var activeTask: Task<Void, Never>?
    @State private var showInfo = false
    @State private var showResultPlayer = false
    @State private var editorRequest: NaiseEditorRequest?
    @State private var split: CGFloat = 0.5
    @State private var chartDrawn: CGFloat = 0
    @State private var badgePop = false
    @State private var sparklePulse = false
    @State private var revealedPage = -1
    @State private var previewPortrait = true
    @State private var showFullscreen = false

    // Use the imported video's displayed orientation, not the phone position
    // or the manually selected preview ratio. Home remains portrait.
    private var pageLandscape: Bool {
        (page == 1 || page == 2) && inputURL != nil &&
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

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                Group {
                    switch page {
                    case 1: enhanceScreen(wide: geo.size.width > geo.size.height)
                    case 2: resultScreen(wide: geo.size.width > geo.size.height, availableHeight: geo.size.height)
                    default: homeScreen
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 14)
                .frame(minHeight: geo.size.height, alignment: .top)
            }
            .id(page)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { replayReveal() }
        .onChange(of: page) { replayReveal() }
        .onChange(of: platformShareAvailable, initial: true) { _, available in
            if available { offerPendingPlatformShare() }
        }
        .onChange(of: pageLandscape, initial: true) { _, landscape in
            guard !showFullscreen else { return }
            NaiseOrientation.lock(landscape: landscape)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && processing {
                NaiseProcessingGrace.shared.begin()
            } else if phase == .active {
                NaiseProcessingGrace.shared.end()
            }
            guard phase == .active, !showFullscreen else { return }
            NaiseOrientation.lock(landscape: pageLandscape)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if page != 2 { navigationBar }
        }
        .background { appBackground.ignoresSafeArea() }
        .foregroundStyle(ink)
        .tint(accent)
        .sheet(isPresented: $showVideoPicker) {
            NaiseVideoPicker { result in
                guard let result else { return }
                Task { await importVideo(result) }
            }
        }
        .sheet(isPresented: $settings) { serverSettings }
        .sheet(item: $shareItem) { NaiseShareSheet(url: $0.url) }
        .fullScreenCover(item: $editorRequest, onDismiss: {
            NaiseOrientation.lock(landscape: pageLandscape)
        }) { request in
            NaiseLocalEditorView(request: request) { edited in
                // The original server download remains available; all Result actions
                // switch to the exact inspected edited file only after a successful export.
                let previous = outputs.editedFiles[edited.variant]?.url
                let accepted = outputs.acceptEdited(edited, replacing: request.source)
                if accepted, let previous, previous != edited.url { NaiseTemporaryFiles.remove(previous) }
                return accepted
            }
        }
        .fullScreenCover(isPresented: $showFullscreen, onDismiss: {
            NaiseOrientation.lock(landscape: pageLandscape)
        }) {
            if let player {
                NaiseFullscreenPlayer(player: player, startLandscape: !previewPortrait)
            }
        }
        .sheet(isPresented: $showResultPlayer) {
            if let player {
                VideoPlayer(player: player)
                    .background(Color.black)
                    .presentationDetents([.large])
            }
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

    // MARK: Background: Silver (light) / Graphite (dark) liquid glass
    private var appBackground: some View {
        ZStack {
            LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [theme.backgroundSheen, .clear], center: .top, startRadius: 0, endRadius: 360)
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
        }.buttonStyle(.plain)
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

    private func header(_ title: String) -> some View {
        ZStack {
            Text(title).font(.system(size: 20, weight: .semibold))
            HStack {
                navCircle("chevron.left") { page = page == 2 ? 1 : 0 }
                Spacer()
                navCircle("ellipsis") { settings = true }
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
                    .frame(width: 62, height: 62)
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
            navItem("square.stack.3d.up", "Library", 2)
        }
        .padding(.horizontal, 18)
        .frame(height: 76)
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
                        .font(.system(size: 15, weight: .regular))
                        .frame(width: 38, height: 38)
                        .background { naiseRoundFill(theme) }
                    Text(values[i].1)
                        .font(.system(size: 15, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(height: 20)
                    Text(values[i].2).font(.system(size: 11.5)).foregroundStyle(secondary)
                }
                .frame(maxWidth: .infinity)
                if i < values.count - 1 { Rectangle().fill(secondary.opacity(0.2)).frame(width: 1, height: 58) }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
    }

    private var homeScreen: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Video Enhancement").font(.system(size: 21, weight: .bold)).tracking(-0.5).lineLimit(1).minimumScaleFactor(0.8)
                    Text("Make your videos look their best").font(.system(size: 12.5)).foregroundStyle(secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { settings = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "crown.fill").font(.system(size: 14))
                        Text("PRO").font(.system(size: 12, weight: .bold)).tracking(1)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background { glass(Capsule()) }
                }.buttonStyle(NaisePressStyle())
                navCircle("gearshape", size: 18) { settings = true }
            }
            .naiseReveal(revealed, 0)

            NaiseNotchCard("Import", theme: theme) {
                VStack(spacing: 10) {
                    NaiseOrb(theme: theme, size: inputURL == nil ? 112 : 88)
                        .padding(.vertical, 8)
                    Text(importingVideo ? "Importing video…" : (inputURL == nil ? "Import a video" : "Video ready"))
                        .font(.system(size: 24, weight: .bold)).tracking(-0.7)
                    Text(inputURL == nil
                         ? "Reduce noise, boost clarity and export for your platform."
                         : "Open Enhance to choose a platform and export, or replace the video.")
                        .font(.system(size: 14))
                        .foregroundStyle(secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 270)
                    Button {
                        showVideoPicker = true
                    } label: {
                        metalLabel(inputURL == nil ? "Import Video" : "Replace", symbol: inputURL == nil ? "plus" : "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(NaisePressStyle())
                    .naiseShine(Capsule(), active: !(processing || isSavingToPhotos))
                    .disabled(processing || isSavingToPhotos || importingVideo || clearingCache)
                    .padding(.top, 4)
                    if inputURL == nil {
                        Text("MP4 · MOV · UP TO 4K")
                            .font(.system(size: 11, weight: .medium)).tracking(1.2)
                            .foregroundStyle(secondary)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
            }
            .naiseReveal(revealed, 1)

            NaiseNotchCard("Original Size", theme: theme, topPadding: 42) {
                VStack(spacing: 0) {
                    statQuad([
                        ("timer", inputURL == nil ? "—" : mmss(clip.duration), "Duration"),
                        ("arrow.up.left.and.arrow.down.right", inputURL == nil ? "—" : "\(clip.width)×\(clip.height)", "Resolution"),
                        ("film", inputURL == nil ? "—" : clip.fpsLabel, "Frame Rate"),
                        ("doc", inputURL == nil ? "—" : clip.originalSizeLabel, "Size")
                    ])
                    if inputURL != nil {
                        HStack(alignment: .top, spacing: 14) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Codec").font(.system(size: 11.5)).foregroundStyle(secondary)
                                Text(clip.codec).font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("Color / HDR").font(.system(size: 11.5)).foregroundStyle(secondary)
                                Text(clip.color).font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 10)
                        .overlay(alignment: .top) { Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5).padding(.horizontal, 18) }
                    }
                }
            }
            .naiseReveal(revealed, 2)

            if !importDiagnostic.isEmpty {
                Text(importDiagnostic)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(on ? theme.selText : ink)
                        .padding(.horizontal, 9)
                        .frame(height: 32)
                        .background { if on { Capsule().fill(theme.selFill) } }
                }.buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(inactiveFill, in: Capsule())
        .layoutPriority(1)
    }

    private let platformNames = NaiseSocialPolicy.platforms

    private func platformTile(_ name: String) -> some View {
        let on = platform == name
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return NaisePlatformIcon(name: name)
            .frame(width: 26, height: 26)
            .foregroundStyle(on ? onMetal : ink)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background {
                if on {
                    shape.fill(metalGradient).overlay { shape.strokeBorder(theme.highlight, lineWidth: 1) }
                } else {
                    shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                        .overlay { shape.strokeBorder(theme.cardStrokeBottom, lineWidth: 1) }
                }
            }
            .shadow(color: on ? theme.cardShadow : .clear, radius: 8, y: 5)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: on)
    }

    private func qualityRow<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 8)
            trailing()
        }
        .frame(height: 44)
    }

    private func enhanceTile(_ title: String, _ subtitle: String, _ symbol: String, _ isOn: Binding<Bool>, onLabel: String = "ON") -> some View {
        let on = isOn.wrappedValue
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Button { isOn.wrappedValue.toggle() } label: {
            VStack(spacing: 4) {
                HStack {
                    Text(on ? onLabel : "OFF").font(.system(size: 11, weight: .bold)).tracking(0.5)
                    Spacer(minLength: 0)
                    NaiseMiniToggle(isOn: on, theme: theme)
                }
                Image(systemName: symbol)
                    .font(.system(size: 20))
                    .frame(width: 34, height: 34)
                    .background(on ? Color.black.opacity(0.12) : Color.white.opacity(dark ? 0.08 : 0.5), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .padding(.top, 2)
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 10.5)).opacity(0.7).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(on ? onMetal : ink)
            .padding(8)
            .frame(maxWidth: .infinity)
            .frame(height: 104)
            .background {
                if on {
                    shape.fill(metalGradient).overlay { shape.strokeBorder(theme.highlight, lineWidth: 1) }
                } else {
                    shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                        .overlay { shape.strokeBorder(theme.cardStrokeBottom, lineWidth: 1) }
                }
            }
            .naiseShine(shape, active: on)
            .animation(.spring(response: 0.35, dampingFraction: 0.75), value: on)
        }
        .buttonStyle(NaisePressStyle())
        .disabled(processing)
    }

    private func enhanceScreen(wide: Bool) -> some View {
        VStack(spacing: 10) {
            header("Enhance").naiseReveal(revealed, 0)
            if wide {
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 10) {
                        platformCard
                        qualityCard
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: 10) {
                        enhancementCard
                        enhanceExportControls
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                platformCard
                qualityCard
                enhancementCard
                enhanceExportControls
            }
        }
    }

    private var platformCard: some View {
        NaiseNotchCard("Platform", theme: theme, topPadding: 42) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(platformNames, id: \.self) { name in
                    Button {
                        if platform != name {
                            platform = name
                        }
                    } label: { platformTile(name) }
                        .buttonStyle(NaisePressStyle())
                        .accessibilityLabel(name)
                }
            }
            .disabled(processing)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .naiseReveal(revealed, 1)
    }

    private var qualityCard: some View {
        NaiseNotchCard("Quality", theme: theme, topPadding: 38) {
            VStack(spacing: 0) {
                qualityRow("Resolution") {
                    segmented(["1080p", "1440p", "4K"], selection: resolution) { resolution = $0 }
                }
                Rectangle().fill(secondary.opacity(0.14)).frame(height: 0.5)
                qualityRow("Frame Rate") {
                    segmented(["30 FPS", "60 FPS"], selection: "\(selectedFPS) FPS") { selectedFPS = $0 == "30 FPS" ? 30 : 60 }
                }
            }
            .disabled(processing)
            .padding(.horizontal, 16)
            .padding(.bottom, 2)
        }
        .naiseReveal(revealed, 2)
    }

    private var enhancementCard: some View {
        NaiseNotchCard("Enhancement", theme: theme, topPadding: 42) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    enhanceTile("Denoise", "Reduce noise", "waveform", $denoiseEnabled)
                    enhanceTile("HDR", "OFF = SDR", "sun.max", $hdrEnabled)
                }
                HStack(spacing: 10) {
                    enhanceTile("Vivid", "Richer colour", "drop", $vividEnabled)
                    enhanceTile("Adaptive Sharpen", "Enhance details", "viewfinder", $sharpenEnabled)
                }

            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .naiseReveal(revealed, 3)
    }

    private var enhanceExportControls: some View {
        Group {
            if processing {
                VStack(spacing: 10) {
                    exportProgressButton
                    glassButton(cancellingExport ? "Cancelling…" : "Cancel Processing", symbol: "xmark.circle") {
                        cancelCurrentExport()
                    }.disabled(cancellingExport)
                    if !activeUploadID.isEmpty {
                        Text("Keep NAISE+ open until upload finishes.").font(.caption).foregroundStyle(secondary)
                    }
                }
            } else {
                metalButton("Enhance & Export", symbol: "sparkles") {
                    if inputURL == nil {
                        failure = "Import a video first (Home → Import Video)."
                    } else if serverURL.isEmpty {
                        failure = "Add your HTTPS tunnel URL in Settings (•••) to export."
                        settings = true
                    } else {
                        beginProcessing()
                    }
                }
                .buttonStyle(NaisePressStyle())
                .naiseShine(Capsule(), active: true)
            }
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
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(metalGradient)
                Capsule().fill(onMetal.opacity(0.22))
                    .frame(width: g.size.width * CGFloat(min(max(progress, 0), 100)) / 100)
                    .animation(.easeOut(duration: 0.4), value: progress)
                HStack(spacing: 8) {
                    ProgressView().tint(onMetal)
                    Text("\(stage) \(progress)%").font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(onMetal)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 50)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(theme.highlight, lineWidth: 1))
        .shadow(color: theme.cardShadow, radius: 5, y: 5)
    }

    // MARK: Result (only real values: resolution, FPS, file size)
    private var scaleGain: Double {
        let source = Double(min(clip.width, clip.height))
        guard source > 0, let file = outputs.selected else { return 0 }
        return Double(min(file.width, file.height)) / source
    }

    private func statusCard(done: Bool, saved: Bool) -> some View {
        let title = saved ? "Video Saved Successfully" : done ? "Video Enhanced Successfully" : processing ? "Enhancing Your Video" : "No enhanced video yet"
        let subtitle: String
        if outputs.selected != nil {
            subtitle = saved ? "Video saved to Photos." : "Video ready to save or share."
        } else {
            subtitle = processing ? "Processing \(progress)% · \(stage)" : "Your result will appear here after export."
        }
        return surface(radius: 28) {
            VStack(spacing: 7) {
                ZStack {
                    glass(Circle(), strong: true).frame(width: 68, height: 68)
                    Image(systemName: done ? "checkmark" : "clock")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(accent)
                    Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(secondary)
                        .offset(x: -48, y: 10).opacity(sparklePulse ? 1 : 0.3).scaleEffect(sparklePulse ? 1.1 : 0.8)
                    Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).foregroundStyle(secondary)
                        .offset(x: 46, y: -26).opacity(sparklePulse ? 0.3 : 1).scaleEffect(sparklePulse ? 0.8 : 1.1)
                }
                .scaleEffect(badgePop ? 1 : 0.6)
                .opacity(badgePop ? 1 : 0)
                .onAppear {
                    badgePop = false
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.55)) { badgePop = true }
                    withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { sparklePulse = true }
                }
                Text(title).font(.system(size: 20, weight: .semibold)).tracking(-0.35).multilineTextAlignment(.center)
                Text(subtitle).font(.system(size: 14)).foregroundStyle(secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func qualityValue(active: Bool) -> some View {
        if active {
            (Text(String(format: "%.1f", scaleGain)).font(.system(size: 34, weight: .semibold))
                + Text("×").font(.system(size: 26, weight: .semibold)))
                .lineLimit(1)
                .fixedSize()
        } else {
            Text("—").font(.system(size: 34, weight: .semibold))
        }
    }

    private func qualityCard(done: Bool) -> some View {
        let active = done && scaleGain > 0
        let badge = String(format: "%+.0f%%", (scaleGain - 1) * 100)
        return surface(radius: 24) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.fill").font(.system(size: 16))
                    Text("Resolution Change").font(.system(size: 15, weight: .semibold))
                }
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        qualityValue(active: active)
                        Text("Short edge")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.selText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(theme.selFill))
                    }
                    qualityChart(active: active, badge: badge)
                        .accessibilityLabel("Short-edge change")
                        .accessibilityValue(active ? badge : "Unavailable")
                }
            }
            .padding(14)
        }
    }

    private func resultTile(symbol: String, value: String, caption: String, small: String? = nil) -> some View {
        surface(radius: 20) {
            VStack(spacing: 1) {
                Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(secondary).frame(height: 22)
                Text(value).font(.system(size: 19, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6).frame(height: 26)
                Text(caption).font(.system(size: 13)).foregroundStyle(secondary).frame(height: 18)
                if let small {
                    Text(small).font(.system(size: 11)).foregroundStyle(secondary)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
            .padding(.top, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 94, alignment: .top)
            .padding(.horizontal, 4)
        }
    }

    private func validateResultAction(_ file: NaiseLocalOutput) -> Bool {
        guard outputs.jobID == file.jobID, outputs.selected?.url == file.url else { return false }
        guard NaiseSocialPolicy.matchesFrameRate(file.frameRate, selected: resultFPS),
              let size = try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber,
              NaiseLocalOutput.exportSizeAllowed(size.int64Value, platform: resultPlatform, variant: file.variant) else {
            failure = "Video no longer meets the selected export settings."
            return false
        }
        outputs.select(file.variant)
        guard NaiseLocalOutput.isReadableVideoFile(file.url) else {
            failure = "This copy can’t be opened. Try again or choose another available output."
            return false
        }
        return true
    }

    private func resultFileRow(_ file: NaiseLocalOutput?) -> some View {
        surface(radius: 20) {
            HStack(spacing: 12) {
                Button {
                    guard let file, validateResultAction(file) else { return }
                    player = AVPlayer(url: file.url)
                    showResultPlayer = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: file == nil ? "film" : "play.rectangle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(accent)
                            .frame(width: 88, height: 52)
                            .background(inactiveFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file?.variant.rawValue ?? "My Video (Enhanced).mp4")
                                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            Text(file.map { "\($0.dimensions) · \($0.rateLabel) · \($0.sizeLabel)" }
                                 ?? "Process a clip to enable sharing")
                                .font(.system(size: 13))
                                .foregroundStyle(secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(file == nil)

            }
            .padding(.horizontal, 10)
            .frame(height: 68)
        }
    }

    private func openFullscreen(_ file: NaiseLocalOutput) {
        guard validateResultAction(file) else { return }
        if (player?.currentItem?.asset as? AVURLAsset)?.url != file.url {
            player?.pause()
            player = AVPlayer(url: file.url)
        }
        showFullscreen = true
    }

    private func resultPreview(_ file: NaiseLocalOutput?) -> some View {
        GeometryReader { g in
            let ratio: CGFloat = previewPortrait ? 9.0 / 16.0 : 16.0 / 9.0
            let w = max(1, min(g.size.width - 8, (g.size.height - 8) * ratio))
            let h = w / ratio
            ZStack {
                if let file, let player {
                    VideoPlayer(player: player)
                        .frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .id(file.url)
                    HStack(spacing: 2) {
                        ForEach([true, false], id: \.self) { portrait in
                            Button { previewPortrait = portrait } label: {
                                Text(portrait ? "9:16" : "16:9")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(previewPortrait == portrait ? Color.black : Color.white)
                                    .padding(.horizontal, 11)
                                    .frame(height: 28)
                                    .background(previewPortrait == portrait ? Color.white : Color.clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
                    Button { openFullscreen(file) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(NaisePressStyle())
                    .accessibilityLabel("Full screen")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(12)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "play.rectangle.on.rectangle")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(secondary)
                        Text("No result yet").font(.system(size: 15, weight: .semibold))
                        Text("Process a clip in Enhance to preview it here.")
                            .font(.system(size: 13)).foregroundStyle(secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .background {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color.black.opacity(dark ? 0.55 : 0.85))
                    .overlay { RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(theme.cardStrokeBottom, lineWidth: 1) }
            }
        }
        .frame(minHeight: 220, maxHeight: .infinity)
    }

    private func resultScreen(wide: Bool, availableHeight: CGFloat) -> some View {
        let file = outputs.selected
        let saved = file.map { outputs.saved.contains($0.url) } ?? false

        return VStack(spacing: 10) {
            header("Result").naiseReveal(revealed, 0)
            if processing {
                HStack {
                    Text("\(stage) · \(progress)%").font(.caption).foregroundStyle(secondary)
                    Spacer()
                    Button { cancelCurrentExport() } label: { Text(cancellingExport ? "Cancelling…" : "Cancel") }
                        .font(.caption.weight(.semibold)).disabled(cancellingExport)
                }
            }
            if wide {
                HStack(alignment: .top, spacing: 10) {
                    resultPreview(file)
                        .frame(height: max(220, availableHeight - 80))
                        .naiseReveal(revealed, 1)
                    VStack(spacing: 10) {
                        resultEditorTools(file)
                        resultDetails(file)
                        resultActions(file, saved: saved)
                        resultNavigation
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                resultPreview(file)
                    .frame(height: max(220, availableHeight - 280))
                    .naiseReveal(revealed, 1)
                resultEditorTools(file)
                resultDetails(file)
                resultActions(file, saved: saved)
                resultNavigation
            }
        }
        .disabled(directShareInProgress)
        .onChange(of: file?.url, initial: true) { _, _ in
            player?.pause()
            if let file {
                previewPortrait = file.height >= file.width
                player = AVPlayer(url: file.url)
            } else {
                player = nil
            }
        }
        .onDisappear { player?.pause() }
    }

    private func resultEditorTools(_ file: NaiseLocalOutput?) -> some View {
        surface(radius: 17) {
            HStack(spacing: 0) {
                ForEach(NaiseEditorTool.allCases) { tool in
                    if tool != .text { Divider().frame(height: 30) }
                    Button {
                        guard let file, validateResultAction(file), !isSavingToPhotos else { return }
                        player?.pause()
                        let limit = NaiseSocialPolicy.maxBytes[resultPlatform]
                        editorRequest = NaiseEditorRequest(source: file, tool: tool, maxBytes: limit)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: tool.symbol).font(.system(size: 21, weight: .medium))
                            Text(tool.rawValue).font(.system(size: 11, weight: .medium))
                        }
                        .frame(maxWidth: .infinity).frame(height: 54)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(file == nil || isSavingToPhotos)
                }
            }.padding(.horizontal, 6)
        }
    }

    private func resultDetails(_ file: NaiseLocalOutput?) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(file.map { outputs.isEdited($0) ? "\($0.variant.rawValue) · Edited" : $0.variant.rawValue } ?? "No result")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(file.map { "\($0.dimensions) · \($0.rateLabel) · \($0.sizeLabel)" } ?? "Process a clip to enable sharing")
                    .font(.system(size: 11.5)).foregroundStyle(secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
                if let file {
                    Text(file.color)
                        .font(.system(size: 10.5)).foregroundStyle(secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Menu {
                ForEach([NaiseVariant.master], id: \.self) { variant in
                    if let original = outputs.files[variant] {
                        Button { outputs.selectOriginal(variant) } label: {
                            if file?.url == original.url { Label(variant.rawValue, systemImage: "checkmark") }
                            else { Text(variant.rawValue) }
                        }
                    }
                    if let edited = outputs.editedFiles[variant] {
                        Button { outputs.selectEdited(variant) } label: {
                            if file?.url == edited.url { Label(variant.rawValue + " · Edited", systemImage: "checkmark") }
                            else { Text(variant.rawValue + " · Edited") }
                        }
                    }
                }
            } label: {
                Image(systemName: "rectangle.stack")
                    .font(.system(size: 18)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Choose original or edited output")
            .disabled(file == nil || isSavingToPhotos)
        }
        .padding(.horizontal, 5)
        .naiseReveal(revealed, 2)
    }

    private func resultActions(_ file: NaiseLocalOutput?, saved: Bool) -> some View {
        HStack(spacing: 10) {
            metalButton(
                isSavingToPhotos ? "Saving…" : saved ? "Saved to Photos" : "Save to Photos",
                symbol: "square.and.arrow.down"
            ) {
                guard let file, validateResultAction(file) else { return }
                Task { await saveToPhotos(file.url) }
            }
            .disabled(file == nil || saved || isSavingToPhotos)
            .opacity(saved ? 0.55 : 1)

            Button {
                shareSelectedOutput()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 17, weight: .medium))
                    Text(directShareInProgress ? "Opening…" : platformShareTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background { glass(RoundedRectangle(cornerRadius: 17)) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(platformShareTitle)
            .disabled(file == nil || processing || isSavingToPhotos || clearingCache || directShareInProgress)
            .contextMenu {
                if resultPlatform == "Instagram" {
                    Button { shareSelectedOutput(preferDirect: false) } label: {
                        Label("Share via iOS Menu", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .confirmationDialog(
                "Ready for \(resultPlatform)?",
                isPresented: $platformSharePrompt,
                titleVisibility: .visible
            ) {
                Button(platformShareTitle) { shareSelectedOutput() }
                if resultPlatform == "Instagram" {
                    Button("Share via iOS Menu") { shareSelectedOutput(preferDirect: false) }
                }
                Button("Continue Editing", role: .cancel) {}
            } message: {
                Text(resultPlatform == "Instagram"
                     ? "Open Instagram Stories with a compatible video. If unavailable, use the iOS share menu or save to Photos."
                     : "Select \(resultPlatform) in the iOS share menu. If it isn't available, save the video to Photos and post from the app.")
            }
        }
        .naiseReveal(revealed, 3)
    }

    private var platformShareTitle: String {
        NaiseSocialPolicy.shareTitle(for: resultPlatform)
    }

    private var platformShareAvailable: Bool {
        !pendingShareJob.isEmpty && pendingShareJob == outputs.jobID &&
        outputs.selected != nil && NaiseSocialPolicy.platforms.contains(resultPlatform) &&
        page == 2 && scenePhase == .active && !processing && !settings && !clearingCache &&
        !isSavingToPhotos && !showVideoPicker && !showFullscreen && !showResultPlayer &&
        editorRequest == nil && shareItem == nil && !directShareInProgress && failure == nil && !showInfo &&
        !platformSharePrompt
    }

    @MainActor
    private func offerPendingPlatformShare() {
        guard platformShareAvailable else { return }
        // A successful export offers sharing once. Cancelling keeps the Result and editor.
        pendingShareJob = ""
        platformSharePrompt = true
    }

    @MainActor
    private func shareSelectedOutput(preferDirect: Bool = true) {
        guard !processing, !clearingCache, !isSavingToPhotos, !directShareInProgress,
              shareItem == nil, let file = outputs.selected,
              validateResultAction(file) else { return }
        pendingShareJob = ""
        platformSharePrompt = false
        player?.pause()

        guard preferDirect, let destination = NaiseInstagramStory.destination(for: resultPlatform),
              UIApplication.shared.canOpenURL(destination) else {
            // Other platforms, and missing Instagram, retain the native share
            // menu. No unsupported URL scheme or automatic posting.
            shareItem = NaiseShareItem(url: file.url)
            return
        }

        directShareInProgress = true
        Task { @MainActor in
            defer { directShareInProgress = false }
            let data = await NaiseInstagramStory.videoData(for: file)

            // Preparation suspends. Re-check identity and activity before handing
            // a user's video to another app or presenting the fallback.
            guard !Task.isCancelled, page == 2, scenePhase == .active,
                  resultPlatform == "Instagram", !processing, !clearingCache,
                  !isSavingToPhotos, editorRequest == nil, !settings,
                  shareItem == nil, outputs.jobID == file.jobID,
                  outputs.selected?.url == file.url, validateResultAction(file)
            else { return }

            guard let data else {
                shareItem = NaiseShareItem(url: file.url)
                return
            }
            let board = UIPasteboard.general
            board.setItems([[NaiseInstagramStory.videoKey: data]], options: [
                .expirationDate: Date().addingTimeInterval(300),
                .localOnly: true
            ])
            let change = board.changeCount
            let opened = await UIApplication.shared.open(destination, options: [:])
            if !opened {
                // Don't clear clipboard content that changed during the handoff.
                if board.changeCount == change { board.items = [] }
                if scenePhase == .active, page == 2, outputs.jobID == file.jobID,
                   outputs.selected?.url == file.url, validateResultAction(file) {
                    shareItem = NaiseShareItem(url: file.url)
                }
            }
            // A successful open only means Instagram received the handoff request.
            // The user always completes (or cancels) the post in Instagram.
        }
    }

    private var resultNavigation: some View {
        HStack(spacing: 20) {
            Button { page = 0 } label: {
                Label("Home", systemImage: "house").font(.system(size: 12, weight: .medium))
            }
            Spacer()
            Button { page = 1 } label: {
                Label("Enhance", systemImage: "sparkles").font(.system(size: 12, weight: .medium))
            }
        }
        .foregroundStyle(secondary)
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .frame(height: 25)
    }

    private func chartCurve(_ sx: CGFloat, _ sy: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 4 * sx, y: 52 * sy))
        p.addCurve(to: CGPoint(x: 80 * sx, y: 44 * sy), control1: CGPoint(x: 30 * sx, y: 50 * sy), control2: CGPoint(x: 50 * sx, y: 48 * sy))
        p.addCurve(to: CGPoint(x: 150 * sx, y: 28 * sy), control1: CGPoint(x: 110 * sx, y: 40 * sy), control2: CGPoint(x: 120 * sx, y: 40 * sy))
        p.addCurve(to: CGPoint(x: 174 * sx, y: 12 * sy), control1: CGPoint(x: 162 * sx, y: 22 * sy), control2: CGPoint(x: 168 * sx, y: 14 * sy))
        if scaleGain > 0 && scaleGain < 1 {
            return p.applying(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 64 * sy))
        }
        if scaleGain == 1 {
            var level = Path()
            level.move(to: CGPoint(x: 4 * sx, y: 32 * sy))
            level.addLine(to: CGPoint(x: 174 * sx, y: 32 * sy))
            return level
        }
        return p
    }

    private func chartArea(_ sx: CGFloat, _ sy: CGFloat) -> Path {
        var p = chartCurve(sx, sy)
        p.addLine(to: CGPoint(x: 174 * sx, y: 64 * sy))
        p.addLine(to: CGPoint(x: 4 * sx, y: 64 * sy))
        p.closeSubpath()
        return p
    }

    private func qualityChart(active: Bool, badge: String) -> some View {
        let line = active ? AnyShapeStyle(ink) : AnyShapeStyle(Color.gray.opacity(0.4))
        return GeometryReader { geo in
            let sx = geo.size.width / 180
            let sy = geo.size.height / 64
            let curve = chartCurve(sx, sy)
            let area = chartArea(sx, sy)
            ZStack(alignment: .topLeading) {
                ForEach([16, 32, 48], id: \.self) { y in
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: CGFloat(y) * sy))
                        p.addLine(to: CGPoint(x: geo.size.width, y: CGFloat(y) * sy))
                    }.stroke(ink.opacity(0.12), lineWidth: 0.6)
                }
                area.fill(LinearGradient(colors: [ink.opacity(active ? 0.18 : 0.08), Color.clear], startPoint: .top, endPoint: .bottom))
                curve.trim(from: 0, to: active ? chartDrawn : 1)
                    .stroke(line, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                if active {
                    Circle().fill(ink).frame(width: 7, height: 7)
                        .position(curve.currentPoint ?? .zero)
                }
            }
        }
        .frame(height: 64)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .topTrailing) {
            if active {
                Text(badge)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.selText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(theme.selFill))
                    .offset(y: -6)
            }
        }
        .onAppear {
            chartDrawn = 0
            withAnimation(.easeOut(duration: 1.4)) { chartDrawn = 1 }
        }
    }

    private var serverSettings: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearanceRaw) {
                        ForEach(NaiseAppearance.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section("Private backend") {
                    TextField("https://your-tunnel.trycloudflare.com", text: $serverURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .disabled(clearingCache)
                    SecureField("X-API-Key (required)", text: $serverToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(clearingCache)
                    Text("Quick Tunnel addresses can change when restarted. Only use a server you control.").font(.caption)
                }
                Section("Storage & Cache") {
                    Button {
                        confirmingClearCache = true
                    } label: {
                        HStack {
                            Text(clearingCache ? "Clearing Cache…" : "Clear Cache")
                            Spacer()
                            if clearingCache {
                                ProgressView()
                            }
                        }
                    }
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
                        Text("All temporary imports, downloads, edits and the current video preview will be discarded. Save any results you want to keep to Photos first. Photos, app settings and active server jobs are not deleted.")
                    }
                    Text("Works offline on this iPhone. When the server is reachable, completed server jobs are also cleared.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let cacheStatus {
                        Text(cacheStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(cacheStatus)
                    }
                }
                Section("Processing") {
                    Text("Resolution and FPS are sent to the backend. RIFE/NVENC and HDR behavior depend on the Windows backend, not the UI.")
                }
            }.navigationTitle("Naise+ Settings").toolbar {
                Button("Done") {
                    let token = serverToken.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )

                    if NaiseKeychain.save(token) {
                        serverToken = token
                        settings = false
                    } else {
                        failure = "Could not save API key securely."
                    }
                }
                .disabled(clearingCache)
            }
        }
        .interactiveDismissDisabled(clearingCache)
    }

    private var canClearTemporaryCache: Bool {
        !clearingCache && !processing && !importingVideo && !isSavingToPhotos &&
        !cancellingExport && activeTask == nil && !showVideoPicker && !platformSharePrompt &&
        editorRequest == nil && shareItem == nil && !directShareInProgress && !showFullscreen && !showResultPlayer
    }

    @MainActor
    private func clearTemporaryCache() async {
        guard canClearTemporaryCache else { return }
        clearingCache = true
        cacheStatus = "Clearing device cache…"
        defer { clearingCache = false }

        // Release the current preview and reset only the in-memory media session
        // before deleting its files. User-confirmed unsaved results are discarded.
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        outputs = NaiseResultFiles()
        pendingShareJob = ""
        platformSharePrompt = false
        inputURL = nil
        clip = NaiseClipInfo()
        importDiagnostic = ""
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
            let sourceLabel: String

            if let originalURL {
                url = originalURL
                sourceLabel = "Photos asset resource"
            } else {
                url = try await copyPickerVideo(from: result.itemProvider)
                sourceLabel = "PHPicker current representation"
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

            importDiagnostic = sourceLabel
            platform = ""
            resolution = ""
            selectedFPS = 0
            denoiseEnabled = false
            hdrEnabled = false
            vividEnabled = false
            sharpenEnabled = false
            resultFPS = 0
            let obsolete = outputs.localURLs.union(inputURL.map { [$0] } ?? [])
            player?.pause()
            player = nil
            outputs = NaiseResultFiles()
            pendingShareJob = ""
            platformSharePrompt = false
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
        player?.pause()
        player = nil
        outputs = NaiseResultFiles()
        pendingShareJob = ""
        platformSharePrompt = false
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
                    pendingShareJob = job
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
            let firstOutput = outputs.selected == nil
            outputs.accept(file)
            if firstOutput { page = 2 }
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
    private func saveToPhotos(_ url: URL) async {

        guard !isSavingToPhotos else {
            return
        }

        guard !outputs.saved.contains(url) else {
            return
        }

        guard outputs.selected?.url == url else {
            return
        }

        guard url.isFileURL else {
            failure = "The enhanced video is not a local file."
            return
        }

        guard FileManager.default.fileExists(
            atPath: url.path
        ) else {

            failure = "Enhanced video file not found."
            return
        }

        isSavingToPhotos = true

        defer {
            isSavingToPhotos = false
        }

        do {

            let attributes = try FileManager.default
                .attributesOfItem(atPath: url.path)

            guard let size = attributes[.size] as? NSNumber,
                  size.int64Value > 0 else {

                failure = "The enhanced video file is empty."
                return
            }

            let asset = AVURLAsset(url: url)

            let tracks = try await asset.loadTracks(
                withMediaType: .video
            )

            guard !tracks.isEmpty else {

                failure = "No valid video track was found."
                return
            }

            let duration = try await asset.load(.duration)

            let seconds = CMTimeGetSeconds(duration)

            guard seconds.isFinite, seconds > 0 else {

                failure = "The enhanced video has an invalid duration."
                return
            }

            guard let usageDescription = Bundle.main
                .object(
                    forInfoDictionaryKey:
                        "NSPhotoLibraryAddUsageDescription"
                ) as? String,
                !usageDescription.isEmpty else {

                failure = "Photos permission is not configured. Use Share to save manually."
                return
            }

            var auth = PHPhotoLibrary.authorizationStatus(
                for: .addOnly
            )

            if auth == .notDetermined {

                auth = await PHPhotoLibrary
                    .requestAuthorization(for: .addOnly)
            }

            guard auth == .authorized ||
                  auth == .limited else {

                failure = "Allow Photos access in iPhone Settings, or use Share."
                return
            }

            guard outputs.selected?.url == url else {
                return
            }

            try Task.checkCancellation()

            try await PHPhotoLibrary.shared().performChanges {

                let request = PHAssetCreationRequest.forAsset()

                let options = PHAssetResourceCreationOptions()

                options.shouldMoveFile = false

                request.addResource(
                    with: .video,
                    fileURL: url,
                    options: options
                )
            }

            outputs.saved.insert(url)

        } catch is CancellationError {

            return

        } catch {

            failure = "Could not save video: \(error.localizedDescription)"
        }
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

/// Layered dark card with a notched label hanging from the top edge.
struct NaiseNotchCard<Content: View>: View {
    let title: String
    let theme: NaiseTheme
    let topPadding: CGFloat
    let content: Content

    init(_ title: String, theme: NaiseTheme, topPadding: CGFloat = 46, @ViewBuilder content: () -> Content) {
        self.title = title
        self.theme = theme
        self.topPadding = topPadding
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        let tab = UnevenRoundedRectangle(bottomLeadingRadius: 20, bottomTrailingRadius: 20, style: .continuous)
        content
            .padding(.top, topPadding)
            .frame(maxWidth: .infinity)
            .background {
                shape.fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                    .overlay { shape.strokeBorder(LinearGradient(colors: [theme.cardStrokeTop.opacity(0.5), theme.cardStrokeBottom], startPoint: .top, endPoint: .bottom), lineWidth: 1) }
                    .shadow(color: theme.cardShadow, radius: 14, y: 10)
            }
            .overlay(alignment: .top) {
                Text(title.uppercased())
                    .font(.system(size: 11.5, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(theme.ink.opacity(0.85))
                    .padding(.horizontal, 26)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                    .background(theme.notchFill, in: tab)
                    .overlay { tab.stroke(theme.cardStrokeBottom, lineWidth: 1) }
            }
    }
}

struct NaisePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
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
            .offset(y: shown ? 0 : 22)
            .scaleEffect(shown ? 1 : 0.98)
            .animation(reduce ? nil : .spring(response: 0.7, dampingFraction: 0.85).delay(Double(order) * 0.1), value: on)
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

/// Compact switch drawn inside the Enhancement tiles.
struct NaiseMiniToggle: View {
    let isOn: Bool
    let theme: NaiseTheme

    var body: some View {
        Capsule()
            .fill(isOn ? theme.onMetal.opacity(0.9) : theme.inactiveFill)
            .frame(width: 36, height: 20)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(isOn ? theme.metalLight : theme.secondary)
                    .frame(width: 16, height: 16)
                    .padding(2)
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isOn)
    }
}

/// Simple line logos for the export platforms (drawn, no image assets needed).
struct NaisePlatformIcon: View {
    let name: String

    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 24
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            let style = StrokeStyle(lineWidth: 1.8 * s, lineCap: .round, lineJoin: .round)
            var p = Path()
            switch name {
            case "Instagram":
                p.addRoundedRect(in: CGRect(x: 3 * s, y: 3 * s, width: 18 * s, height: 18 * s), cornerSize: CGSize(width: 5.5 * s, height: 5.5 * s))
                p.addEllipse(in: CGRect(x: 7.8 * s, y: 7.8 * s, width: 8.4 * s, height: 8.4 * s))
                ctx.stroke(p, with: .foreground, style: style)
                ctx.fill(Path(ellipseIn: CGRect(x: 16.5 * s, y: 5.9 * s, width: 1.6 * s, height: 1.6 * s)), with: .foreground)
            case "Threads":
                p.move(to: pt(16.5, 8.2))
                p.addCurve(to: pt(9.6, 6.3), control1: pt(15.6, 5.6), control2: pt(12.2, 4.6))
                p.addCurve(to: pt(7.8, 15), control1: pt(7, 8), control2: pt(6.3, 12))
                p.addCurve(to: pt(16, 15.7), control1: pt(9.4, 18.2), control2: pt(14, 18.6))
                p.addCurve(to: pt(13.7, 10.7), control1: pt(17.4, 13.7), control2: pt(16.6, 10.9))
                p.addCurve(to: pt(11.9, 13.9), control1: pt(11.2, 10.5), control2: pt(10.1, 13.1))
                ctx.stroke(p, with: .foreground, style: style)
            case "TikTok":
                p.move(to: pt(14, 3))
                p.addLine(to: pt(14, 14.5))
                p.move(to: pt(14, 3))
                p.addCurve(to: pt(18.5, 7.2), control1: pt(14.3, 5.3), control2: pt(15.9, 7))
                ctx.stroke(p, with: .foreground, style: style)
                let ring = Path(ellipseIn: CGRect(x: 7 * s, y: 11 * s, width: 7 * s, height: 7 * s)).trimmedPath(from: 0, to: 0.75)
                ctx.stroke(ring, with: .foreground, style: style)
            case "Facebook":
                p.move(to: pt(14, 21))
                p.addLine(to: pt(14, 13))
                p.addLine(to: pt(16.7, 13))
                p.addLine(to: pt(17.2, 10))
                p.addLine(to: pt(14, 10))
                p.addLine(to: pt(14, 8.2))
                p.addCurve(to: pt(15.6, 6.7), control1: pt(14, 7.3), control2: pt(14.3, 6.7))
                p.addLine(to: pt(17.3, 6.7))
                p.addLine(to: pt(17.3, 4.1))
                p.addCurve(to: pt(15, 4), control1: pt(17, 4), control2: pt(16, 4))
                p.addCurve(to: pt(11, 8), control1: pt(12.6, 4), control2: pt(11, 5.4))
                p.addLine(to: pt(11, 10))
                p.addLine(to: pt(8.5, 10))
                p.addLine(to: pt(8.5, 13))
                p.addLine(to: pt(11, 13))
                p.addLine(to: pt(11, 21))
                p.closeSubpath()
                ctx.stroke(p, with: .foreground, style: style)
            default: // WhatsApp
                p.addEllipse(in: CGRect(x: 3.5 * s, y: 3.5 * s, width: 17 * s, height: 17 * s))
                p.move(to: pt(4.8, 16.3))
                p.addLine(to: pt(3.5, 20.5))
                p.addLine(to: pt(8, 19.5))
                p.move(to: pt(9, 9))
                p.addCurve(to: pt(15, 15), control1: pt(9, 12), control2: pt(12, 15))
                p.addLine(to: pt(16, 13.5))
                p.addLine(to: pt(14, 12.5))
                p.addLine(to: pt(13, 13.2))
                p.addCurve(to: pt(10.8, 11), control1: pt(12, 12.7), control2: pt(11.2, 11.9))
                p.addLine(to: pt(11.5, 10))
                p.addLine(to: pt(10.5, 8))
                p.closeSubpath()
                ctx.stroke(p, with: .foreground, style: style)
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

