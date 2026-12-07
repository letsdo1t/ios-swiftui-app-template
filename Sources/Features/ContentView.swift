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

private struct NaisePickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return NaisePickedVideo(url: dest)
        }
    }
}

private struct NaiseJobCreated: Decodable { let job_id: String }
struct NaiseJobStatus: Decodable {
    let master_state: String?
    let whatsapp_state: String?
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
    case master = "Master"
    case whatsapp = "WhatsApp Optimized"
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

    static func inspect(_ url: URL, job: String, variant: NaiseVariant) async throws -> Self {
        let asset = AVURLAsset(url: url)
        let invalid = NSError(domain: "Naise+", code: 422,
                              userInfo: [NSLocalizedDescriptionKey: "Downloaded video is invalid."])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw invalid }
        let duration = try await asset.load(.duration)
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let display = displayBounds(size: natural, transform: transform)
        let bytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard duration.seconds.isFinite, duration.seconds > 0,
              display.width.isFinite, display.height.isFinite,
              display.width >= 1, display.height >= 1, let bytes, bytes.int64Value > 0 else { throw invalid }
        let descriptions = try? await track.load(.formatDescriptions)
        let evidence = descriptions?.map { ColorEvidence($0) } ?? []
        let rate = try? await track.load(.nominalFrameRate)
        return Self(jobID: job, variant: variant, url: url, width: Int(display.width.rounded()),
                    height: Int(display.height.rounded()), frameRate: Double(rate ?? 0),
                    bytes: bytes.int64Value, color: colorLabel(evidence))
    }
}

// A single selection drives the file row, all metadata and all three file actions.
struct NaiseResultFiles {
    let jobID: String
    private(set) var preferred: NaiseVariant
    private(set) var files: [NaiseVariant: NaiseLocalOutput] = [:]
    private(set) var errors: [NaiseVariant: String] = [:]
    var saved: Set<URL> = []

    init(jobID: String = "", preferred: NaiseVariant = .master) {
        self.jobID = jobID
        self.preferred = preferred
    }

    var selected: NaiseLocalOutput? { files[preferred] ?? files[.master] ?? files[.whatsapp] }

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

private struct NaiseClipInfo {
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
    var frameRateLabel: String {
        guard fps.isFinite, fps > 0 else { return "—" }
        return fps.formatted(.number.precision(.fractionLength(0...3))) + " FPS"
    }
    var label: String { "\(width)×\(height) · \(frameRateLabel) · \(Int(duration.rounded()))s" }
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
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 600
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
    static func upload(video: URL, resolution: String, fps: Int, hdrMode: String, vividMode: String, base: String, token: String, onProgress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let boundary = "Naise-\(UUID().uuidString)"
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".multipart")
        defer { try? FileManager.default.removeItem(at: path) }
        FileManager.default.createFile(atPath: path.path, contents: nil)
        let output = try FileHandle(forWritingTo: path)
        defer { try? output.close() }
        func write(_ value: String) throws { try output.write(contentsOf: Data(value.utf8)) }
        func field(_ name: String, _ value: String) throws {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        try field("resolution", resolution)
        try field("fps", String(fps))
        try field("hdr_mode", hdrMode)
        try field("vivid_mode", vividMode)
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"input.mov\"\r\nContent-Type: application/octet-stream\r\n\r\n")
        let input = try FileHandle(forReadingFrom: video)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try write("\r\n--\(boundary)--\r\n")
        try output.synchronize()
        var req = try request("process", base: base, token: token, method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let progressDelegate = NaiseUploadProgressDelegate(onProgress: onProgress)
        let (data, response) = try await session.upload(for: req, fromFile: path, delegate: progressDelegate)
        try validated(response, data: data, expected: 202)
        return try JSONDecoder().decode(NaiseJobCreated.self, from: data).job_id
    }
    static func status(job: String, base: String, token: String) async throws -> NaiseJobStatus {
        let (data, response) = try await session.data(for: request("jobs/\(job)", base: base, token: token))
        try validated(response, data: data, expected: 200)
        return try JSONDecoder().decode(NaiseJobStatus.self, from: data)
    }
    static func downloadWhatsApp(
        job: String,
        base: String,
        token: String
    ) async throws -> URL {

        let (tempURL, response) = try await session.download(
            for: request(
                "jobs/\(job)/whatsapp",
                base: base,
                token: token
            )
        )

        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        try validated(response, data: Data(), expected: 200)
        try Task.checkCancellation()

        let attributes = try FileManager.default.attributesOfItem(
            atPath: tempURL.path
        )

        guard let size = attributes[.size] as? NSNumber,
              size.int64Value > 0,
              size.int64Value < 9_500_000 else {

            throw NSError(
                domain: "Naise+",
                code: 422,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid Auto HQ video size."
                ]
            )
        }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "NaisePlus_WhatsApp_\(UUID().uuidString).mp4"
            )

        try FileManager.default.moveItem(at: tempURL, to: dest)

        return dest
    }

    static func download(job: String, base: String, token: String) async throws -> URL {
        let (tempURL, response) = try await session.download(
            for: request("jobs/\(job)/download", base: base, token: token)
        )

        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        try validated(response, data: Data(), expected: 200)

        let attributes = try FileManager.default.attributesOfItem(
            atPath: tempURL.path
        )

        guard let size = attributes[.size] as? NSNumber,
              size.int64Value > 0 else {
            throw NSError(
                domain: "Naise+",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded video is empty."]
            )
        }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaisePlus_\(UUID().uuidString).mp4")

        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }
}

// MARK: - Naise+ v13 UI: matches the Light / Dark poster + web mockup polish (iOS 17+)
// v13: scales to fill every iPhone (no empty gap at the bottom), flexible video/preview height,
//      separate setting cards + separate result tiles like the mockup, Enhance & Export always full colour.
// v12: progress-fill export button, animated success badge, animated quality chart,
// dark-mode glow streak on Home, sharper before/after contrast. API logic unchanged.
struct ContentView: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("naiseServerURL") private var serverURL = ""
    @State private var serverToken = ""
    @AppStorage("naiseLastJobID") private var lastJobID = ""
    @AppStorage("naiseLastJobBase") private var lastJobBase = ""
    @AppStorage(NaiseAppearance.storageKey) private var appearanceRaw = NaiseAppearance.system.rawValue
    @State private var selected: PhotosPickerItem?
    @State private var inputURL: URL?
    @State private var outputs = NaiseResultFiles()
    @State private var clip = NaiseClipInfo()
    @State private var platform = "WhatsApp"
    @State private var resolution = "4K"
    @State private var aiEnhance = true
    @State private var hdrEnabled = true
    @State private var vividEnabled = true
    @State private var page = 0
    @State private var processing = false
    @State private var progress = 0
    @State private var stage = "Ready"
    @State private var failure: String?
    @State private var settings = false
    @State private var shareItem: NaiseShareItem?
    @State private var isSavingToPhotos = false
    @State private var player: AVPlayer?
    @State private var activeTask: Task<Void, Never>?
    @State private var showResultPlayer = false
    @State private var showTrimEditor = false
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double = 0
    @State private var isTrimming = false
    @State private var trimPlayer: AVPlayer?
    @State private var split: CGFloat = 0.5
    @State private var chartDrawn: CGFloat = 0
    @State private var badgePop = false
    @State private var sparklePulse = false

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
        ScrollView {
            Group {
                switch page {
                case 1: enhanceScreen
                case 2: resultScreen
                default: homeScreen
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .id(page)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) { navigationBar }
        .background { appBackground.ignoresSafeArea() }
        .foregroundStyle(ink)
        .tint(accent)
        .onChange(of: selected) { _, next in Task { await importVideo(next) } }
        .sheet(isPresented: $settings) { serverSettings }
        .sheet(item: $shareItem) { NaiseShareSheet(url: $0.url) }
        .sheet(isPresented: $showResultPlayer) {
            if let player {
                VideoPlayer(player: player)
                    .background(Color.black)
                    .presentationDetents([.large])
            }
        }
        .sheet(isPresented: $showTrimEditor, onDismiss: {
            trimPlayer?.pause()
            trimPlayer = nil
        }) {
            trimEditor
        }
        .alert("Naise+", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
        .task {
            serverToken = NaiseKeychain.loadAndMigrate()
            await resumeJobIfNeeded()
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
                .font(.system(size: size, weight: .semibold))
                .frame(width: 44, height: 44)
                .background { glass(Circle()) }
        }.buttonStyle(.plain)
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
        HStack(spacing: 0) {
            navItem("house.fill", "Home", 0)
            navItem("sparkles", "Enhance", 1)
            navItem("square.stack.3d.up", "Library", 2)
        }
        .padding(4)
        .frame(height: 64)
        .background { glass(Capsule()) }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func navItem(_ icon: String, _ label: String, _ destination: Int) -> some View {
        let on = page == destination
        return Button { page = destination } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 20))
                Text(label).font(.system(size: 12, weight: on ? .semibold : .medium))
            }
            .foregroundStyle(on ? ink : secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { if on { glass(Capsule(), strong: true) } }
        }.buttonStyle(.plain)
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
    private var homeScreen: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Color.clear.frame(width: 64, height: 52)
                Spacer(minLength: 0)
                Button { settings = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "crown.fill").font(.system(size: 18))
                        Text("Pro").font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background { glass(Capsule()) }
                }.buttonStyle(.plain)
                navCircle("gearshape", size: 19) { settings = true }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Video Enhancement").font(.system(size: 26, weight: .bold)).tracking(-0.6)
                Text("Enhance clarity, reduce noise, and make your videos look their best.")
                    .font(.system(size: 15))
                    .foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                PhotosPicker(selection: $selected, matching: .videos, preferredItemEncoding: .current) { toolTile("arrow.triangle.2.circlepath", "Replace") }
                    .buttonStyle(.plain).disabled(inputURL == nil || processing || isTrimming)
                Button { openTrimEditor() } label: { toolTile("scissors", "Trim") }
                    .buttonStyle(.plain).disabled(inputURL == nil || processing || isTrimming || clip.duration < 0.4)
            }

            surface(radius: 20) {
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "doc.zipper").foregroundStyle(secondary)
                        Text("Original Size").font(.system(size: 13)).foregroundStyle(secondary)
                        Spacer()
                        Text(inputURL == nil ? "—" : clip.originalSizeLabel)
                            .font(.system(size: 15, weight: .semibold))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 13)
                    statTriple([
                        ("timer", inputURL == nil ? "—" : mmss(clip.duration), "Duration"),
                        ("arrow.up.left.and.arrow.down.right", inputURL == nil ? "—" : "\(clip.width) × \(clip.height)", "Resolution"),
                        ("square.stack.3d.up", inputURL == nil ? "—" : clip.frameRateLabel, "Frame Rate")
                    ])
                }
            }

            PhotosPicker(selection: $selected, matching: .videos, preferredItemEncoding: .current) {
                metalLabel("Import Video", symbol: "plus")
            }.buttonStyle(.plain).disabled(processing || !lastJobID.isEmpty)
        }
    }

    // MARK: Trim
    private var trimEditor: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let trimPlayer {
                    VideoPlayer(player: trimPlayer)
                        .frame(maxHeight: 280)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Start")
                        Spacer()
                        Text(trimStart.formatted(.number.precision(.fractionLength(1))) + "s")
                            .monospacedDigit()
                    }
                    Slider(value: $trimStart, in: 0...max(0.1, trimEnd - 0.2), step: 0.1)
                    HStack {
                        Text("End")
                        Spacer()
                        Text(trimEnd.formatted(.number.precision(.fractionLength(1))) + "s")
                            .monospacedDigit()
                    }
                    Slider(value: $trimEnd, in: min(clip.duration, trimStart + 0.2)...max(0.2, clip.duration), step: 0.1)
                    Text("Selected duration: \(max(0, trimEnd - trimStart).formatted(.number.precision(.fractionLength(1))))s")
                        .font(.footnote)
                        .foregroundStyle(secondary)
                }
                Spacer(minLength: 0)
                Button {
                    Task { await applyTrim() }
                } label: {
                    if isTrimming {
                        ProgressView().tint(onMetal).frame(maxWidth: .infinity).frame(height: 50)
                    } else {
                        metalLabel("Apply Trim", symbol: "scissors")
                    }
                }
                .buttonStyle(.plain)
                .disabled(isTrimming || trimEnd - trimStart < 0.2 || trimEnd > clip.duration)
            }
            .padding(20)
            .navigationTitle("Trim Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showTrimEditor = false }
                        .disabled(isTrimming)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if let trimPlayer {
                            trimPlayer.seek(to: CMTime(seconds: trimStart, preferredTimescale: 600))
                            trimPlayer.play()
                        }
                    } label: { Image(systemName: "play.fill") }
                    .disabled(isTrimming)
                }
            }
            .onChange(of: trimStart) { _, value in
                if trimEnd - value < 0.2 { trimEnd = min(clip.duration, value + 0.2) }
            }
            .onChange(of: trimEnd) { _, value in
                if value - trimStart < 0.2 { trimStart = max(0, value - 0.2) }
            }
        }
        .presentationDetents([.large])
    }

    @MainActor private func openTrimEditor() {
        guard let inputURL, !processing, !isTrimming, clip.duration >= 0.4 else { return }
        trimStart = 0
        trimEnd = clip.duration
        trimPlayer = AVPlayer(url: inputURL)
        showTrimEditor = true
    }

    @MainActor private func applyTrim() async {
        guard let sourceURL = inputURL, !isTrimming else { return }
        let start = max(0, trimStart)
        let end = min(clip.duration, trimEnd)
        guard end - start >= 0.2 else {
            failure = "Choose a trim range of at least 0.2 seconds."
            return
        }
        isTrimming = true
        trimPlayer?.pause()
        defer { isTrimming = false }

        let asset = AVURLAsset(url: sourceURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            failure = "This video cannot be trimmed with the current export settings."
            return
        }
        // Keep the compressed source streams untouched where AVFoundation supports
        // passthrough. Prefer MOV for HEVC/HDR; fall back only to a supported container.
        let supportedTypes = exporter.supportedFileTypes
        let outputType: AVFileType
        let outputExtension: String
        if supportedTypes.contains(.mov) {
            outputType = .mov
            outputExtension = "mov"
        } else if supportedTypes.contains(.mp4) {
            outputType = .mp4
            outputExtension = "mp4"
        } else {
            failure = "This video format does not support a compatible passthrough trim. Original video is unchanged."
            return
        }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NaiseTrim-\(UUID().uuidString)")
            .appendingPathExtension(outputExtension)
        exporter.outputURL = outputURL
        exporter.outputFileType = outputType
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: end - start, preferredTimescale: 600)
        )
        exporter.shouldOptimizeForNetworkUse = true

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                exporter.exportAsynchronously {
                    if exporter.status == .completed {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: exporter.error ?? NSError(
                            domain: "NaiseTrim", code: Int(exporter.status.rawValue),
                            userInfo: [NSLocalizedDescriptionKey: "Video trim export failed."]
                        ))
                    }
                }
            }
            let trimmedAsset = AVURLAsset(url: outputURL)
            guard let track = try await trimmedAsset.loadTracks(withMediaType: .video).first else {
                throw NSError(domain: "NaiseTrim", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Trimmed video has no video track."])
            }
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let rotated = CGRect(origin: .zero, size: natural).applying(transform)
            let rate = try await track.load(.nominalFrameRate)
            let duration = try await trimmedAsset.load(.duration)
            let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let trimmedSeconds = CMTimeGetSeconds(duration)
            guard bytes > 0, trimmedSeconds.isFinite, trimmedSeconds > 0,
                  NaiseLocalOutput.isReadableVideoFile(outputURL) else {
                throw NSError(domain: "NaiseTrim", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Trimmed video failed validation; original video is unchanged."])
            }
            inputURL = outputURL
            clip = NaiseClipInfo(width: Int(abs(rotated.width)), height: Int(abs(rotated.height)),
                                 fps: Double(rate), duration: trimmedSeconds,
                                 originalBytes: bytes)
            player = nil
            progress = 0
            stage = "Ready"
            try? FileManager.default.removeItem(at: sourceURL)
            showTrimEditor = false
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            failure = "Could not trim video: \(error.localizedDescription)"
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

    private var aiEnhancementCard: some View {
        surface(radius: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").font(.system(size: 18)).frame(width: 24)
                    Text("AI Enhancement").font(.system(size: 16, weight: .semibold))
                    Spacer(minLength: 0)
                    Toggle("", isOn: $aiEnhance).labelsHidden().toggleStyle(NaiseToggleStyle())
                }
                HStack {
                    Text("HDR").font(.system(size: 14, weight: .medium))
                    Spacer()
                    Toggle("", isOn: $hdrEnabled).labelsHidden().toggleStyle(NaiseToggleStyle())
                }
                .disabled(processing)
                HStack {
                    Text("Vivid").font(.system(size: 14, weight: .medium))
                    Spacer()
                    Toggle("", isOn: $vividEnabled).labelsHidden().toggleStyle(NaiseToggleStyle())
                }
                .disabled(processing)
                if processing {
                    ProgressView(value: Double(progress), total: 100).tint(accent)
                    Text("\(stage) · \(progress)%").font(.system(size: 13)).foregroundStyle(secondary)
                } else {
                    ForEach(["Upscale & add detail", "Reduce noise & clean artifacts", "Improve color & dynamic range"], id: \.self) { line in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).frame(width: 24)
                            Text(line).font(.system(size: 12))
                        }
                        .opacity(aiEnhance ? 1 : 0.4)
                    }
                }
            }
            .padding(10)
        }
    }

    private var enhanceScreen: some View {
        VStack(spacing: 5) {
            header("Enhance")
            playerFrame(height: 125, radius: 24)
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 15)).foregroundStyle(accent)
                Text("Enhancement Settings").font(.system(size: 16, weight: .semibold))
                Spacer(minLength: 0)
            }
            VStack(spacing: 8) {
                Menu {
                    ForEach(["YouTube", "TikTok", "Instagram", "WhatsApp"], id: \.self) { name in
                        Button(name) { platform = name }
                    }
                } label: {
                    settingsRow("square.stack.3d.up", title: "Platform", subtitle: "Optimize for your target platform") {
                        HStack(spacing: 4) {
                            Text(platform)
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        }
                        .font(.system(size: 15))
                        .foregroundStyle(ink)
                    }
                }.buttonStyle(.plain)
                settingsRow("play.rectangle", title: "Resolution", subtitle: "Higher quality, larger size") {
                    segmented(["1080p", "4K"], selection: resolution) { resolution = $0 }
                }
                settingsRow("film", title: "Frame Rate", subtitle: "Smoother motion") {
                    Text("60 FPS")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.selText)
                        .padding(.horizontal, 9)
                        .frame(height: 32)
                        .background(theme.selFill, in: Capsule())
                        .padding(3)
                        .background(inactiveFill, in: Capsule())
                }
            }
            aiEnhancementCard
            if processing {
                exportProgressButton
                glassButton("Stop checking status", symbol: "pause.circle") {
                    activeTask?.cancel()
                    stage = "Stopping status checks"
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
            }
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
        if let file = outputs.selected {
            if file.variant == .master && outputs.errors[.whatsapp] != nil {
                subtitle = "Master ready. WhatsApp copy unavailable."
            } else if file.variant == .master && processing {
                subtitle = "Master ready to save or share."
            } else {
                subtitle = saved ? "\(file.variant.rawValue) saved to Photos." : "\(file.variant.rawValue) ready to save or share."
            }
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
                Menu {
                    ForEach(NaiseVariant.allCases, id: \.self) { variant in
                        Button {
                            outputs.select(variant)
                        } label: {
                            if variant == file?.variant {
                                Label(variant.rawValue, systemImage: "checkmark")
                            } else {
                                Text(variant.rawValue)
                            }
                        }.disabled(outputs.files[variant] == nil)
                    }
                } label: {
                    Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(secondary)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose output")
                .disabled(file == nil || isSavingToPhotos)
            }
            .padding(.horizontal, 10)
            .frame(height: 68)
        }
    }

    private var resultScreen: some View {
        let file = outputs.selected
        let saved = file.map { outputs.saved.contains($0.url) } ?? false

        return VStack(spacing: 10) {
            header("Result")

            if let file {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity)
                    .frame(height: 430)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

                glassButton(
                    isSavingToPhotos ? "SAVING..." : saved ? "SAVED TO PHOTOS" : "SAVE TO PHOTOS",
                    symbol: "square.and.arrow.down"
                ) {
                    outputs.select(file.variant)
                    Task { await saveToPhotos(file.url) }
                }
                .disabled(saved || isSavingToPhotos)

                metalButton("SHARE TO WHATSAPP", symbol: "square.and.arrow.up") {
                    guard validateResultAction(file) else { return }
                    shareItem = NaiseShareItem(url: file.url)
                }
                .disabled(isSavingToPhotos)
            } else {
                playerFrame(height: 430, radius: 24)

                glassButton("SAVE TO PHOTOS", symbol: "square.and.arrow.down") {}
                    .disabled(true)
                metalButton("SHARE TO WHATSAPP", symbol: "square.and.arrow.up") {}
                    .disabled(true)
            }
        }
        .onAppear {
            if let file {
                player = AVPlayer(url: file.url)
            }
        }
        .onDisappear {
            player?.pause()
        }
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
                    SecureField("X-API-Key (required)", text: $serverToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Quick Tunnel addresses can change when restarted. Only use a server you control.").font(.caption)
                }
                Section("Processing") {
                    Text("Resolution and FPS are sent to the backend. RIFE/NVENC and HDR behavior depend on the Windows backend, not the UI.")
                    if !lastJobID.isEmpty { Text("Last job: \(lastJobID)").font(.caption2).textSelection(.enabled) }
                    Button("Reconnect to last job") { settings = false; Task { await resumeJobIfNeeded() } }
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
            }
        }
    }
    @MainActor private func importVideo(_ item: PhotosPickerItem?) async {
        guard !isSavingToPhotos, !processing, lastJobID.isEmpty else { return }
        guard let item else { return }
        do {
            let picked = try await item.loadTransferable(type: NaisePickedVideo.self)
            guard let url = picked?.url else { throw NSError(domain: "Naise+", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not import clip"] ) }
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw NSError(domain: "Naise+", code: 4, userInfo: [NSLocalizedDescriptionKey: "Video track missing"] ) }
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let rotated = CGRect(origin: .zero, size: natural).applying(transform)
            let rate = try await track.load(.nominalFrameRate)
            let duration = try await asset.load(.duration)
            let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let originalBytes = (fileAttributes[.size] as? NSNumber)?.int64Value,
                  originalBytes > 0 else {
                throw NSError(domain: "Naise+", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "Could not read original video file size."])
            }
            guard !processing, !isSavingToPhotos, lastJobID.isEmpty, selected == item else {
                try? FileManager.default.removeItem(at: url)
                return
            }

            clip = NaiseClipInfo(width: Int(abs(rotated.width)), height: Int(abs(rotated.height)),
                                 fps: Double(rate), duration: max(0, CMTimeGetSeconds(duration)),
                                 originalBytes: originalBytes)
            outputs = NaiseResultFiles()
            inputURL = url; player = nil; progress = 0; stage = "Ready"
            page = 1
        } catch { failure = error.localizedDescription }
    }
    @MainActor
    private func beginProcessing() {

        guard let inputURL, !processing, !isSavingToPhotos else { return }

        guard lastJobID.isEmpty else {
            failure = "An existing job is waiting. Reconnect from Settings first."
            settings = true
            return
        }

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

        guard ["1080p", "4K"].contains(resolution) else {
            failure = "Select Full HD or 4K."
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
                  size.int64Value <= 60 * 1024 * 1024 else {

                failure = "Video exceeds the 60 MiB upload limit or is empty."
                return
            }

        } catch {

            failure = "Cannot access the selected video."
            return
        }

        activeTask?.cancel()

        processing = true
        progress = 0
        stage = "Uploading"
        outputs = NaiseResultFiles()
        player = nil
        let preferred: NaiseVariant = platform == "WhatsApp" ? .whatsapp : .master

        let selectedResolution = resolution
        let selectedHdrMode = hdrEnabled ? "on" : "off"
        let selectedVividMode = vividEnabled ? "on" : "off"

        activeTask = Task { @MainActor in

            defer {
                processing = false
            }

            var uploadCompleted = false

            do {

                let job = try await NaiseAPI.upload(
                    video: inputURL,
                    resolution: selectedResolution,
                    fps: 60,
                    hdrMode: selectedHdrMode,
                    vividMode: selectedVividMode,
                    base: base,
                    token: token,
                    onProgress: { sent, total in
                        let percent = total > 0
                            ? Int(Double(sent) / Double(total) * 20.0)
                            : 0
                        Task { @MainActor in
                            progress = max(progress, min(20, percent))
                            stage = "Uploading"
                        }
                    }
                )

                progress = max(progress, 20)
                stage = "Loading job"
                outputs = NaiseResultFiles(jobID: job, preferred: preferred)
                lastJobID = job
                lastJobBase = base

                uploadCompleted = true

                try await poll(
                    job: job,
                    base: base,
                    token: token
                )

            } catch is CancellationError {

                stage = "Interrupted"

            } catch {

                if Task.isCancelled {

                    stage = "Interrupted"

                } else if !uploadCompleted {

                    stage = "Failed"

                    failure = "Upload could not be confirmed: \(error.localizedDescription). The server may already have received the video."

                } else if lastJobID.isEmpty {

                    stage = "Failed"
                    failure = error.localizedDescription

                } else {

                    stage = "Interrupted"

                    failure = "\(error.localizedDescription). Reconnect to the existing job from Settings."
                }
            }
        }
    }

    private func isRetryableNetworkError(
        _ error: Error
    ) -> Bool {

        if let networkError = error as? URLError {

            switch networkError.code {

            case .timedOut,
                 .networkConnectionLost,
                 .notConnectedToInternet,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed:

                return true

            default:

                return false
            }
        }

        let nsError = error as NSError

        return nsError.domain == "Naise+" &&
            [408, 429, 500, 502, 503, 504,
             520, 521, 522, 523, 524]
            .contains(nsError.code)
    }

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

                guard lastJobID == job, outputs.jobID == job else { throw CancellationError() }

                // Older servers publish both download routes at the top-level ready state.
                // Try the outputs independently, even if one has a transient transfer failure.
                var transferError: Error?
                if status.isReady(.master) {
                    do { try await fetchOutput(.master, job: job, base: base, token: token) }
                    catch { transferError = error }
                }
                try Task.checkCancellation()
                if status.whatsapp_state == "failed" {
                    outputs.failed(.whatsapp, message: "Optimization unavailable.")
                } else if status.isReady(.whatsapp) {
                    do { try await fetchOutput(.whatsapp, job: job, base: base, token: token) }
                    catch { transferError = error }
                }
                if let transferError { throw transferError }

                switch status.state {
                case "queued":
                    stage = "Queued"
                case "processing":
                    stage = status.whatsapp_state == "processing" ? "Preparing WhatsApp copy" : status.stage ?? "Processing"
                case "ready":
                    lastJobID = ""
                    lastJobBase = ""
                    guard outputs.selected != nil else {
                        throw NSError(domain: "Naise+", code: 422, userInfo: [
                            NSLocalizedDescriptionKey: outputs.errors[.master] ?? "No valid video was downloaded."
                        ])
                    }
                    progress = 100
                    stage = "Ready"
                    return

                case "failed":

                    lastJobID = ""
                    lastJobBase = ""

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

                    lastJobID = ""
                    lastJobBase = ""

                    throw NSError(
                        domain: "Naise+",
                        code: nsError.code,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Job expired or no longer exists."
                        ]
                    )
                }

                guard isRetryableNetworkError(error),
                      retries < 5 else {

                    throw error
                }

                retries += 1

                let delay = min(
                    30,
                    2 * (1 << (retries - 1))
                )

                stage = "Reconnecting (\(retries)/5)"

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
            try Task.checkCancellation()
            guard lastJobID == job, outputs.jobID == job else { throw CancellationError() }
            let firstOutput = outputs.selected == nil
            outputs.accept(file)
            if firstOutput { page = 2 }
        } catch {
            if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
            try Task.checkCancellation()
            guard lastJobID == job, outputs.jobID == job else { throw CancellationError() }
            let code = (error as NSError).code
            if isRetryableNetworkError(error) || [401, 403].contains(code) { throw error }
            outputs.failed(variant, message: error.localizedDescription)
        }
    }

    @MainActor
    private func resumeJobIfNeeded() async {

        guard !lastJobID.isEmpty,
              !lastJobBase.isEmpty,
              !processing else {

            return
        }

        let job = lastJobID

        let base = lastJobBase
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let currentBase = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let token = serverToken
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard base == currentBase else {

            failure = "The saved job belongs to a different server URL. Restore the original server URL before reconnecting."

            return
        }

        guard !token.isEmpty else {

            failure = "Enter your API key before reconnecting."

            return
        }

        if outputs.jobID != job {
            outputs = NaiseResultFiles(jobID: job, preferred: platform == "WhatsApp" ? .whatsapp : .master)
            clip = NaiseClipInfo()
        }
        processing = true
        stage = "Reconnecting"
        page = outputs.selected == nil ? 1 : 2
        activeTask = Task { @MainActor in
            defer { processing = false }
            do {
                try await poll(job: job, base: base, token: token)
            } catch {
                stage = lastJobID.isEmpty ? "Failed" : "Interrupted"
                if !Task.isCancelled { failure = error.localizedDescription }
            }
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
