import SwiftUI
import AVFoundation
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import UIKit
import Combine

enum NaiseEditorTool: String, Identifiable {
    case preview = "Preview", text = "Text", music = "Song", cut = "Cut"
    case time = "Time", date = "Date", location = "Location"
    static let editingTools: [Self] = [.text, .music, .cut, .time, .date, .location]
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .preview: return "play.rectangle"
        case .text: return "textformat"
        case .music: return "music.note"
        case .cut: return "scissors"
        case .time: return "clock"
        case .date: return "calendar"
        case .location: return "mappin.and.ellipse"
        }
    }
}

struct NaiseEditorRequest: Identifiable {
    let id = UUID()
    let source: NaiseLocalOutput
    let tool: NaiseEditorTool
    let maxBytes: Int64?
}

private enum NaiseEditorFont: String, CaseIterable {
    case modern = "Modern", classic = "Classic", mono = "Mono"
    func font(_ size: CGFloat) -> UIFont {
        switch self {
        case .modern: return .systemFont(ofSize: size, weight: .semibold)
        case .classic: return UIFont(name: "Georgia-Italic", size: size) ?? .italicSystemFont(ofSize: size)
        case .mono: return .monospacedSystemFont(ofSize: size, weight: .medium)
        }
    }
}

private enum NaiseEditorColor: String, CaseIterable {
    case white, black, yellow, pink, cyan
    var uiColor: UIColor {
        switch self {
        case .white: return .white
        case .black: return .black
        case .yellow: return .systemYellow
        case .pink: return .systemPink
        case .cyan: return .systemCyan
        }
    }
}

// Measure the actual text, not the available canvas width. The same geometry
// is used for the live image, draggable hit region and exported composition.
struct NaiseOverlayTextLayout {
    let textRect: CGRect
    let backgroundRect: CGRect

    static func measure(_ string: NSAttributedString, canvas: CGSize, pointSize: CGFloat) -> Self {
        let padding = max(1, pointSize * 0.16)
        let limit = max(1, canvas.width * 0.88 - 2 * padding)
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let measured = string.boundingRect(with: CGSize(width: limit, height: canvas.height),
                                          options: options, context: nil)
        let width = min(limit, max(1, ceil(measured.width) + 2))
        let wrapped = string.boundingRect(with: CGSize(width: width, height: canvas.height),
                                         options: options, context: nil)
        let height = max(1, min(canvas.height * 0.90, ceil(wrapped.height) + 2))
        let rect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
        return Self(textRect: rect, backgroundRect: rect.insetBy(dx: -padding, dy: -padding))
    }
}

private struct NaiseEditorText: Equatable {
    var value = ""
    var font: NaiseEditorFont = .modern
    var color: NaiseEditorColor = .white
    var scale = 0.065
    var x = 0.5
    var y = 0.42
    var radians = 0.0
    var background = false
    var alignment = 1

    var hasText: Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var backgroundColor: UIColor {
        color == .black ? UIColor.white.withAlphaComponent(0.88) : UIColor.black.withAlphaComponent(0.72)
    }

    @MainActor func attributedText(pointSize: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment == 0 ? .left : alignment == 2 ? .right : .center
        style.lineBreakMode = .byWordWrapping
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
        shadow.shadowBlurRadius = pointSize * 0.10
        shadow.shadowOffset = CGSize(width: 0, height: pointSize * 0.04)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font.font(pointSize), .foregroundColor: color.uiColor,
            .paragraphStyle: style, .shadow: shadow
        ]
        return NSAttributedString(string: value, attributes: attributes)
    }

    @MainActor func layout(size: CGSize, pointSize: CGFloat? = nil) -> NaiseOverlayTextLayout {
        let points = pointSize ?? max(8, min(size.width, size.height) * CGFloat(scale))
        return NaiseOverlayTextLayout.measure(attributedText(pointSize: points), canvas: size, pointSize: points)
    }

    // One rasterizer serves both the live overlay and the final composition.
    // Normalized coordinates are relative to the actual displayed video, not the phone.
    @MainActor func draw(size: CGSize, context: CGContext) {
        guard hasText, size.width >= 1, size.height >= 1 else { return }
        let pointSize = max(8, min(size.width, size.height) * CGFloat(scale))
        let string = attributedText(pointSize: pointSize)
        let bounds = NaiseOverlayTextLayout.measure(string, canvas: size, pointSize: pointSize)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: size.width * CGFloat(x), y: size.height * CGFloat(y))
        context.rotate(by: CGFloat(radians))
        if background {
            backgroundColor.setFill()
            UIBezierPath(roundedRect: bounds.backgroundRect, cornerRadius: pointSize * 0.22).fill()
        }
        string.draw(with: bounds.textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }

    static func stamp(y: Double) -> Self {
        var item = Self()
        item.scale = 0.038
        item.x = 0.49
        item.y = y
        item.alignment = 0
        return item
    }

    @MainActor static func render(_ overlays: [Self], size: CGSize) -> UIImage? {
        guard overlays.contains(where: { $0.hasText }), size.width >= 1, size.height >= 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            for overlay in overlays { overlay.draw(size: size, context: renderer.cgContext) }
        }
    }
}

/// Start and end are in source-video seconds, never output aspect ratio.
struct NaiseEditorTrim: Equatable {
    var start: Double = 0
    var end: Double? = nil
    var changed: Bool { start > 0 || end != nil }

    func range(in full: CMTimeRange, frameRate: Double) throws -> CMTimeRange {
        let duration = full.duration.seconds
        guard duration.isFinite, duration > 0, frameRate.isFinite, frameRate > 0,
              start.isFinite, (end ?? duration).isFinite else {
            throw naiseEditorError("Invalid trim range.")
        }
        if !changed { return full }
        let rate = CMTimeScale(max(1, min(120, frameRate.rounded())))
        let minimum = min(duration, 1 / Double(rate))
        let boundedStart = max(0, min(start, duration - minimum))
        let boundedEnd = max(boundedStart + minimum, min(end ?? duration, duration))
        let offset = CMTime(seconds: boundedStart, preferredTimescale: rate)
        let finish = CMTimeMinimum(full.duration, CMTime(seconds: boundedEnd, preferredTimescale: rate))
        let length = finish - offset
        guard length > .zero else { throw naiseEditorError("Choose a longer clip.") }
        return CMTimeRange(start: full.start + offset, duration: length)
    }
}

private struct NaiseEditorMix: Equatable {
    var songURL: URL?
    var songStart = 0.0
    var songVolume = 0.8
    var originalVolume = 1.0
    var fadeIn = 1.0
    var fadeOut = 1.0
    var changed: Bool { songURL != nil || originalVolume != 1 }
}

private func naiseEditorError(_ message: String) -> NSError {
    NSError(domain: "NaiseLocalEditor", code: 710, userInfo: [NSLocalizedDescriptionKey: message])
}

// The Photos picker grants access only to the chosen video. Keep its temporary
// representation alive until extraction finishes; never send it to the server.
private final class NaiseAudioSourceVideo: Transferable, Sendable {
    let url: URL

    private init(url: URL) { self.url = url }

    deinit { try? FileManager.default.removeItem(at: url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("NaisePicker_\(UUID().uuidString)")
                .appendingPathExtension(ext)
            do {
                try FileManager.default.copyItem(at: received.file, to: copy)
                return NaiseAudioSourceVideo(url: copy)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }
    }
}

// Reusable by the editor and regression tests. Only an audio track is placed in
// this composition, so the chosen video's pictures cannot enter the result.
enum NaiseVideoAudioExtractor {
    @MainActor static func extract(from source: URL, to output: URL) async throws -> Double {
        guard source.standardizedFileURL != output.standardizedFileURL,
              !FileManager.default.fileExists(atPath: output.path) else {
            throw naiseEditorError("Choose a new temporary audio output.")
        }
        let asset = AVURLAsset(url: source)
        guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw naiseEditorError("The selected video has no audio track.")
        }
        let range = try await audio.load(.timeRange)
        guard range.duration.seconds.isFinite, range.duration.seconds > 0 else {
            throw naiseEditorError("The selected video has no playable audio.")
        }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw naiseEditorError("Cannot prepare audio from this video.")
        }
        try track.insertTimeRange(range, of: audio, at: .zero)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A),
              exporter.supportedFileTypes.contains(.m4a) else {
            throw naiseEditorError("Cannot extract audio from this video.")
        }
        exporter.metadata = []
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: output) } }
        try Task.checkCancellation()
        try await NaiseLocalVideoExporter.run(exporter, url: output, fileType: .m4a) { _ in }
        try Task.checkCancellation()

        let extracted = AVURLAsset(url: output)
        let audioTracks = try await extracted.loadTracks(withMediaType: .audio)
        let videoTracks = try await extracted.loadTracks(withMediaType: .video)
        guard videoTracks.isEmpty, let extractedTrack = audioTracks.first else {
            throw naiseEditorError("The extracted file is not audio-only.")
        }
        let duration = try await extractedTrack.load(.timeRange).duration.seconds
        guard duration.isFinite, duration > 0 else {
            throw naiseEditorError("The extracted audio is empty.")
        }
        completed = true
        return duration
    }
}

struct NaiseLocalEditorView: View {
    let request: NaiseEditorRequest
    @Binding var outputs: NaiseResultFiles
    let platform: String
    let onApply: @MainActor (NaiseLocalOutput, NaiseLocalOutput) -> Bool
    let onSave: @MainActor (NaiseLocalOutput) async throws -> Void
    let onShare: @MainActor (NaiseLocalOutput, NaiseShareDestination?) async throws -> Bool

    @State private var source: NaiseLocalOutput
    @State private var activeAction: PreviewAction?
    @State private var choosingDestination = false
    @State private var pendingVersion: NaiseLocalOutput?

    private enum PreviewAction: Equatable {
        case apply, save, share
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var tool: NaiseEditorTool
    @State private var overlay = NaiseEditorText()
    @State private var timeOverlay = NaiseEditorText.stamp(y: 0.71)
    @State private var dateOverlay = NaiseEditorText.stamp(y: 0.76)
    @State private var locationOverlay = NaiseEditorText.stamp(y: 0.81)
    @State private var trim = NaiseEditorTrim()
    @State private var sourceDuration = 0.0
    @State private var showSongLibrary = false
    @State private var librarySearch = ""
    @State private var libraryFilter = "Recent"
    @State private var deleteSong: NaiseSavedSong?
    @State private var manualLocation = ""
    @State private var showManualLocation = false
    @StateObject private var library = NaiseSongLibrary()
    @StateObject private var location = NaiseEditorLocation()
    @State private var mix = NaiseEditorMix()
    @State private var player = AVPlayer()
    @State private var showingAudioPicker = false
    @State private var audioVideoSelection: PhotosPickerItem?
    @State private var importingVideoAudio = false
    @State private var songName = ""
    @State private var songDuration = 0.0
    @State private var waveform: [CGFloat] = []
    @State private var duration = 0.0
    @State private var position = 0.0
    @State private var playing = false
    @State private var scrubbing = false
    @State private var ready = false
    @State private var exporting = false
    @State private var importing = false
    @State private var progress = 0.0
    @State private var errorMessage: String?
    @State private var confirmDiscard = false
    @State private var dragOrigin: CGPoint?
    @State private var startScale: Double?
    @State private var startRotation: Double?
    @GestureState private var fingersOnCanvas = false
    @State private var draggingOverlay = false
    @State private var overTrash = false
    @FocusState private var editingText: Bool
    @State private var keyboardFrame = CGRect.null
    @State private var unobscuredTextSize = CGSize.zero

    init(request: NaiseEditorRequest, outputs: Binding<NaiseResultFiles>, platform: String,
         onApply: @escaping @MainActor (NaiseLocalOutput, NaiseLocalOutput) -> Bool,
         onSave: @escaping @MainActor (NaiseLocalOutput) async throws -> Void,
         onShare: @escaping @MainActor (NaiseLocalOutput, NaiseShareDestination?) async throws -> Bool) {
        self.request = request
        self._outputs = outputs
        self.platform = platform
        self.onApply = onApply
        self.onSave = onSave
        self.onShare = onShare
        _source = State(initialValue: request.source)
        _tool = State(initialValue: request.tool)
    }

    private var overlays: [NaiseEditorText] { [overlay, timeOverlay, dateOverlay, locationOverlay] }
    private var changed: Bool { mix.changed || trim.changed || overlays.contains(where: { $0.hasText }) }
    private var busy: Bool { exporting || importing || activeAction != nil }
    private var readyForAction: Bool { ready && !busy && !location.loading }
    private var saved: Bool { !changed && outputs.saved.contains(source.url) }
    private var shareTitle: String {
        NaiseSocialPolicy.shareTitle(for: platform)
    }
    private var destinations: [NaiseShareDestination] { NaiseShareDestination.options(for: platform) }
    private var theme: NaiseTheme { NaiseTheme(isDark: true) }
    private func overlayBinding(for item: NaiseEditorTool) -> Binding<NaiseEditorText>? {
        switch item {
        case .text: return $overlay
        case .time: return $timeOverlay
        case .date: return $dateOverlay
        case .location: return $locationOverlay
        default: return nil
        }
    }
    private struct PreviewSettings: Equatable {
        let sourceURL: URL
        let mix: NaiseEditorMix
        let trim: NaiseEditorTrim
    }
    private var ratio: CGFloat { CGFloat(source.width) / CGFloat(max(1, source.height)) }
    private var maxSongStart: Double { max(0, songDuration - min(duration, songDuration)) }
    private var ink: Color { .white }
    private var typingOnVideo: Bool { tool == .text && editingText }

    var body: some View {
        immersiveEditor
        .preferredColorScheme(.dark)
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            NaiseOrientation.lock(landscape: source.width > source.height)
        }
        .task {
            // The page behind is portrait, and iOS can refuse a turn while this screen is
            // still opening. Asking again does nothing if it already turned.
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { NaiseOrientation.lock(landscape: source.width > source.height) }
        }
        .task {
            if request.tool == .music && mix.songURL == nil {
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled && tool == .music && mix.songURL == nil { showSongLibrary = true }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                NaiseOrientation.lock(landscape: source.width > source.height)
            } else if phase == .background { player.pause() }
        }
        .onChange(of: location.label) { _, label in
            if let label, !busy { locationOverlay.value = label }
        }
        .onChange(of: location.error) { _, message in
            if message != nil && tool == .location { editLocationName() }
        }
        .sheet(isPresented: $showSongLibrary) { songLibrarySheet }
        .alert("Location", isPresented: $showManualLocation) {
            TextField("Enter a place", text: $manualLocation)
            Button("Add") {
                locationOverlay.value = manualLocation.trimmingCharacters(in: .whitespacesAndNewlines)
                if !locationOverlay.hasText && tool == .location { finishTool() }
            }
            if locationOverlay.hasText {
                Button("Use current location") { requestLocation() }
            }
            Button("Cancel", role: .cancel) {
                if !locationOverlay.hasText && tool == .location { finishTool() }
            }
        } message: {
            Text(location.error ?? "Only the label you choose is added to the video.")
        }
        // Let the system keyboard cover the full-size text canvas instead of
        // reducing its proposed layout height.
        .ignoresSafeArea(.keyboard, edges: tool == .text || tool == .location ? .bottom : [])
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let value = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue {
                keyboardFrame = value.cgRectValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardFrame = .null
        }
        .onReceive(NotificationCenter.default.publisher(for: NaiseShareReturn.tikTokFailed)) { note in
            errorMessage = note.object as? String
        }
        .onReceive(NotificationCenter.default.publisher(for: NaiseShareReturn.storyRefused)) { _ in
            errorMessage = "Facebook did not open Story for this app. Choose Reels, or touch and hold Share for the iOS menu."
        }
        .foregroundStyle(.white)
        .tint(.white)
        .interactiveDismissDisabled(true)
        .task(id: PreviewSettings(sourceURL: source.url, mix: mix, trim: trim)) { await refreshPreview() }
        .task {
            while !Task.isCancelled {
                if !scrubbing {
                    let seconds = player.currentTime().seconds
                    if seconds.isFinite { position = min(max(0, seconds), max(duration, 0)) }
                }
                playing = player.timeControlStatus == .playing
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        .onDisappear {
            if !showSongLibrary && activeAction == nil {
                player.pause()
                player.replaceCurrentItem(with: nil)
                location.cancel()
            }
        }
        .onChange(of: audioVideoSelection) { _, selected in
            guard let selected else { return }
            // Clearing the selection also permits choosing the same video again.
            audioVideoSelection = nil
            guard !busy else { return }
            importing = true
            importingVideoAudio = true
            Task { await importVideoSong(selected) }
        }
        .alert("Editor", isPresented: Binding(get: { errorMessage != nil && !showSongLibrary }, set: { if !$0 && !showSongLibrary { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .confirmationDialog("Discard these edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard edits", role: .destructive) {
                if let file = pendingVersion {
                    pendingVersion = nil
                    selectVersion(file)
                } else { dismiss() }
            }
            Button("Keep editing", role: .cancel) { pendingVersion = nil }
        }
    }

    private var exportStatus: some View {
        VStack(spacing: 5) {
            ProgressView(value: progress).tint(ink)
            Text("Creating edited video…").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func keyboardOverlap(in frame: CGRect) -> CGFloat {
        guard typingOnVideo, !keyboardFrame.isNull,
              keyboardFrame.intersects(frame) else { return 0 }
        return max(0, min(frame.height, frame.maxY - keyboardFrame.minY))
    }

    private var immersiveEditor: some View {
        GeometryReader { space in
            // Also retain the last keyboard-free canvas height as a fallback
            // for hosting controllers that still report a reduced proposal.
            let sameWidth = abs(unobscuredTextSize.width - space.size.width) < 2
            let fullHeight = typingOnVideo && sameWidth
                ? max(space.size.height, unobscuredTextSize.height)
                : space.size.height
            let canvasSize = CGSize(width: space.size.width, height: max(1, fullHeight))
            let frame = CGRect(origin: space.frame(in: .global).origin, size: canvasSize)
            let obstruction = keyboardOverlap(in: frame)
            ZStack {
                preview(showPlaybackControls: false)
                    .frame(width: canvasSize.width, height: canvasSize.height)
                    .allowsHitTesting(!busy)
                VStack(spacing: 8) {
                    header
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    Spacer(minLength: 0)
                    if typingOnVideo {
                        // The compact type controls sit ABOVE the keyboard, not
                        // in a layout panel that pushes the underlying video up.
                        if obstruction > 0 && canvasSize.height - obstruction >= 148 {
                            typingStyleBar
                                .padding(.horizontal, 12)
                                .padding(.bottom, obstruction + 4)
                        }
                    } else {
                        editorDock(wide: canvasSize.width > canvasSize.height,
                                   availableHeight: canvasSize.height)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .opacity(draggingOverlay ? 0 : 1)
                            .allowsHitTesting(!draggingOverlay)
                    }
                }
                .frame(width: canvasSize.width, height: canvasSize.height)
                if draggingOverlay && !typingOnVideo {
                    Image(systemName: "trash")
                        .font(.system(size: 22, weight: .medium))
                        .frame(width: 60, height: 60)
                        .background(overTrash ? Color.red : Color.black.opacity(0.6), in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1) }
                        .scaleEffect(overTrash ? 1.25 : 1)
                        .position(x: canvasSize.width / 2, y: canvasSize.height - Self.trashInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.16), value: draggingOverlay)
            .animation(.easeOut(duration: 0.16), value: overTrash)
            .sensoryFeedback(.impact, trigger: overTrash)
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .top)
            .onChange(of: space.size, initial: true) { _, size in
                if !typingOnVideo && size.width > 1 && size.height > 1 {
                    unobscuredTextSize = size
                }
            }
        }
    }

    private func editorDock(wide: Bool, availableHeight: CGFloat) -> some View {
        VStack(spacing: 6) {
            if tool == .preview {
                playbackBar.frame(maxWidth: 1100)
                if wide {
                    HStack(spacing: 8) {
                        toolbar
                        outputActions.frame(maxWidth: 300)
                    }
                    .frame(maxWidth: 1100)
                } else {
                    toolbar.frame(maxWidth: 650)
                    outputActions.frame(maxWidth: 650)
                }
            } else {
                // While editing, hide unrelated tools and output buttons.
                // Fit short panels to their contents; only long panels scroll.
                let limit = min(wide ? 110 : 225, max(52, availableHeight - (wide ? 108 : 120)))
                if tool == .location && location.loading {
                    ProgressView("Finding location…")
                        .font(.caption)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                // Stamps have no panel: they are adjusted with fingers only.
                if ![NaiseEditorTool.time, .date, .location].contains(tool) {
                    ViewThatFits(in: .vertical) {
                        controls.fixedSize(horizontal: false, vertical: true)
                        ScrollView { controls }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(maxHeight: limit)
                    }
                    .frame(maxHeight: limit)
                    .frame(maxWidth: wide ? 460 : 560)
                }
                playbackBar.frame(maxWidth: wide ? 460 : 560)
            }
            if exporting { exportStatus }
        }
    }

    private var typingStyleBar: some View {
        VStack(spacing: 3) {
        HStack(spacing: 5) {
            ForEach(NaiseEditorFont.allCases, id: \.self) { font in
                Button(font.rawValue) { overlay.font = font }
                    .font(.system(size: 12, weight: .medium, design: font == .classic ? .serif : font == .mono ? .monospaced : .default))
                    .foregroundStyle(overlay.font == font ? Color.black : Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(overlay.font == font ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 9))
                    .buttonStyle(.plain)
            }
            Menu {
                ForEach(NaiseEditorColor.allCases, id: \.self) { color in
                    Button(color.rawValue.capitalized) { overlay.color = color }
                }
            } label: {
                Circle().fill(Color(uiColor: overlay.color.uiColor))
                    .frame(width: 22, height: 22)
                    .overlay { Circle().strokeBorder(.white.opacity(0.8), lineWidth: 1) }
                    .frame(width: 38, height: 38)
            }
            .accessibilityLabel("Text color")
            Button { overlay.background.toggle() } label: {
                Image(systemName: overlay.background ? "square.fill" : "square")
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 38)
            }
            .accessibilityLabel("Text background")
        }
        }
        .padding(5)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 15))
    }

    private func finishTool() {
        editingText = false
        dragOrigin = nil; startScale = nil; startRotation = nil
        tool = .preview
    }

    private var header: some View {
        ZStack {
            if tool == .preview {
                versionMenu
            } else {
                Text(tool.rawValue)
                    .font(.system(size: 17, weight: .semibold))
                    .shadow(color: .black.opacity(0.7), radius: 4)
            }
            HStack {
                Button {
                    if tool != .preview {
                        finishTool()
                    } else {
                        pendingVersion = nil
                        if changed { confirmDiscard = true } else { dismiss() }
                    }
                } label: {
                    Image(systemName: tool == .preview ? "xmark" : "chevron.left")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.55), in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
                }
                .accessibilityLabel(tool == .preview ? "Close preview" : "Back to preview")
                .disabled(busy)
                Spacer()
                Button("Done") {
                    if tool != .preview { finishTool() }
                    else if changed { Task { await perform(.apply) } }
                    else { dismiss() }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 20)
                .frame(height: 44)
                .background { Capsule().fill(theme.metalGradient) }
                .overlay { Capsule().strokeBorder(.white.opacity(0.55), lineWidth: 1) }
                .disabled(busy || (!ready && !typingOnVideo) || location.loading)
            }
        }
        .buttonStyle(NaisePressStyle())
        .frame(height: 44)
    }

    private var versionMenu: some View {
        Menu {
            Section("\(source.dimensions) · \(source.rateLabel) · \(source.sizeLabel)") {
                Text(source.color)
            }
            if let original = outputs.files[source.variant] {
                Button { requestVersion(original) } label: {
                    if source.url == original.url { Label("Optimized video", systemImage: "checkmark") }
                    else { Text("Optimized video") }
                }
            }
            if let edited = outputs.editedFiles[source.variant] {
                Button { requestVersion(edited) } label: {
                    if source.url == edited.url { Label("Edited video", systemImage: "checkmark") }
                    else { Text("Edited video") }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("Preview").font(.system(size: 19, weight: .semibold))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.7), radius: 4)
        }
        .disabled(busy)
        .accessibilityLabel("Preview video details and version")
    }

    private var outputActions: some View {
        HStack(spacing: 8) {
            Button {
                Task { await perform(.save) }
            } label: {
                Label(activeAction == .save ? "Saving…" : saved ? "Saved" : "Save to Photos",
                      systemImage: saved ? "checkmark" : "square.and.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .foregroundStyle(.black)
                    .background { Capsule().fill(theme.metalGradient) }
            }
            .disabled(!readyForAction || saved)
            .opacity(saved ? 0.75 : 1)

            Button {
                if destinations.count > 1 {
                    choosingDestination = true
                } else {
                    Task { await perform(.share, destination: destinations.first) }
                }
            } label: {
                Label(activeAction == .share ? "Opening…" : shareTitle,
                      systemImage: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.6), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.32), lineWidth: 1) }
            }
            .disabled(!readyForAction)
            .accessibilityHint("Opens the video in the selected app, or the iOS share menu when that is not supported.")
            .contextMenu {
                Button("Share via iOS Menu") { Task { await perform(.share, fullMenu: true) } }
                    .disabled(!readyForAction)
                if !NaiseShareTrial.options(for: platform).isEmpty {
                    Menu("Share Tests") {
                        ForEach(NaiseShareTrial.options(for: platform)) { trial in
                            Button(trial.title) { Task { await perform(.share, trial: trial) } }
                                .disabled(!readyForAction)
                        }
                    }
                }
                Button("Copy Share Report") { UIPasteboard.general.string = NaiseShareReport.text }
            }
            .confirmationDialog(shareTitle, isPresented: $choosingDestination, titleVisibility: .visible) {
                ForEach(destinations) { destination in
                    Button(destination.title) { Task { await perform(.share, destination: destination) } }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .buttonStyle(NaisePressStyle())
    }

    private func requestVersion(_ file: NaiseLocalOutput) {
        guard !busy, file.url != source.url else { return }
        if changed {
            pendingVersion = file
            confirmDiscard = true
        } else { selectVersion(file) }
    }

    private func selectVersion(_ file: NaiseLocalOutput) {
        guard !busy, file.jobID == outputs.jobID,
              NaiseLocalOutput.isReadableVideoFile(file.url) else {
            errorMessage = "This video copy is no longer available."
            return
        }
        if outputs.files[file.variant]?.url == file.url {
            outputs.selectOriginal(file.variant)
        } else if outputs.editedFiles[file.variant]?.url == file.url {
            outputs.selectEdited(file.variant)
        } else {
            errorMessage = "This video copy has changed."
            return
        }
        useOutput(file)
    }

    // A committed file becomes the new source. Reset only transient editor
    // settings, never the song library or the original optimized video.
    private func useOutput(_ file: NaiseLocalOutput) {
        player.pause()
        player.replaceCurrentItem(with: AVPlayerItem(url: file.url))
        ready = false
        source = file
        mix = NaiseEditorMix()
        trim = NaiseEditorTrim()
        overlay = NaiseEditorText()
        timeOverlay = NaiseEditorText.stamp(y: 0.71)
        dateOverlay = NaiseEditorText.stamp(y: 0.76)
        locationOverlay = NaiseEditorText.stamp(y: 0.81)
        location.cancel()
        songName = ""
        songDuration = 0
        waveform = []
        position = 0
        duration = 0
        sourceDuration = 0
        dragOrigin = nil
        startScale = nil
        startRotation = nil
        tool = .preview
        editingText = false
    }

    @MainActor private func perform(_ action: PreviewAction, destination: NaiseShareDestination? = nil,
                                    fullMenu: Bool = false, trial: NaiseShareTrial? = nil) async {
        guard readyForAction else { return }
        activeAction = action
        editingText = false
        player.pause()
        defer { activeAction = nil }
        do {
            let file = try await commitEditsIfNeeded()
            try Task.checkCancellation()
            switch action {
            case .apply: tool = .preview
            case .save: try await onSave(file)
            case .share:
                if let trial {
                    try await NaiseShareTrialRunner.run(trial, file: file, platform: platform)
                    return
                }
                let openedDirectly = try await onShare(file, destination)
                if !openedDirectly {
                    guard outputs.selected?.url == file.url, scenePhase == .active else {
                        throw naiseEditorError("Sharing was interrupted. Try again.")
                    }
                    try await NaiseShareMenu.present(file.url, platform: fullMenu ? nil : platform)
                }
            }
        } catch is CancellationError {} catch {
            errorMessage = error.localizedDescription
        }
    }

    private func preview(showPlaybackControls: Bool = true) -> some View {
        GeometryReader { geo in
            let width = max(1, min(geo.size.width, geo.size.height * ratio))
            let height = width / max(0.01, ratio)
            let size = CGSize(width: width, height: height)
            let videoTop = geo.frame(in: .global).minY + (geo.size.height - height) / 2
            // Clip only the on-screen input to the visible upper portion while
            // typing. Do not move the normalized text used for video export.
            let visibleTextBottom = typingOnVideo && !keyboardFrame.isNull
                ? max(0, min(height, keyboardFrame.minY - videoTop - 58))
                : height
            let margin = typingMargin(size: size, visibleBottom: visibleTextBottom)
            let yRange: ClosedRange<Double> = typingOnVideo && visibleTextBottom < height
                ? Double(margin / height)...Double(max(margin, visibleTextBottom - margin) / height)
                : 0.05...0.95
            let canvas = geo.frame(in: .global)
            let trash = CGPoint(x: canvas.midX, y: canvas.maxY - Self.trashInset)
            let canAdjust = overlayBinding(for: tool)?.wrappedValue.hasText == true
            ZStack {
                Color.black
                ZStack {
                    NaisePlayerSurface(player: player)
                    if let image = NaiseEditorText.render(typingOnVideo ? Array(overlays.dropFirst()) : overlays, size: size) {
                        Image(uiImage: image).resizable().allowsHitTesting(false)
                    }
                    if !typingOnVideo {
                        ForEach([NaiseEditorTool.text, .time, .date, .location]) { item in
                            if let binding = overlayBinding(for: item), binding.wrappedValue.hasText {
                                overlayHandle(item, binding: binding, size: size, trash: trash)
                            }
                        }
                    }
                    if tool == .text && !overlay.hasText && !typingOnVideo {
                        Button { beginTyping() } label: {
                            Label("Add text", systemImage: "textformat")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(.black.opacity(0.60), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    if tool == .text {
                        canvasTextField(size: size, visibleBottom: visibleTextBottom)
                            .onAppear {
                                if !overlay.hasText && !busy { beginTyping() }
                            }
                    }
                }
                .frame(width: width, height: height)
                .clipped()
                .contentShape(Rectangle())
                // The selected overlay follows fingers anywhere on the video, so small
                // text can still be pinched. While typing, the gesture must run
                // alongside the text field's own touch handling.
                .gesture(overlayGesture(for: tool, size: size, yRange: yRange, trash: trash),
                         including: canAdjust && !typingOnVideo ? .all : .subviews)
                .simultaneousGesture(overlayGesture(for: tool, size: size, yRange: yRange, trash: trash),
                                     including: canAdjust && typingOnVideo ? .all : .subviews)
                .onChange(of: fingersOnCanvas) { _, active in
                    // Also runs when the system cancels a gesture and onEnded is skipped.
                    if !active {
                        dragOrigin = nil; startScale = nil; startRotation = nil
                        draggingOverlay = false; overTrash = false
                    }
                }
                if !ready { ProgressView().tint(.white) }
                if showPlaybackControls && !typingOnVideo {
                    playbackBar
                        .padding(8)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
    }

    private static let trashInset: CGFloat = 80

    private func overlayGesture(for item: NaiseEditorTool, size: CGSize,
                                yRange: ClosedRange<Double>, trash: CGPoint) -> some Gesture {
        func isOverTrash(_ point: CGPoint) -> Bool {
            !typingOnVideo && hypot(point.x - trash.x, point.y - trash.y) < 55
        }
        let drag = DragGesture(minimumDistance: 6, coordinateSpace: .global).onChanged { change in
            guard !busy, let binding = overlayBinding(for: item) else { return }
            if dragOrigin == nil {
                // Start from where the text is shown, which the keyboard may have raised.
                let shownY = min(yRange.upperBound, max(yRange.lowerBound, binding.wrappedValue.y))
                dragOrigin = CGPoint(x: CGFloat(binding.wrappedValue.x), y: CGFloat(shownY))
            }
            guard let origin = dragOrigin else { return }
            binding.wrappedValue.x = min(0.95, max(0.05, Double(origin.x + change.translation.width / size.width)))
            binding.wrappedValue.y = min(yRange.upperBound, max(yRange.lowerBound,
                Double(origin.y + change.translation.height / size.height)))
            draggingOverlay = true
            overTrash = isOverTrash(change.location)
        }.onEnded { change in
            defer { draggingOverlay = false; overTrash = false; dragOrigin = nil }
            guard !busy, isOverTrash(change.location), let binding = overlayBinding(for: item) else { return }
            // Drop on the trash to remove; style and position return to their defaults.
            switch item {
            case .text: binding.wrappedValue = NaiseEditorText()
            case .time: binding.wrappedValue = .stamp(y: 0.71)
            case .date: binding.wrappedValue = .stamp(y: 0.76)
            default: binding.wrappedValue = .stamp(y: 0.81)
            }
            if tool == item { finishTool() }
        }
        let pinch = MagnificationGesture().onChanged { factor in
            guard !busy, let binding = overlayBinding(for: item) else { return }
            if startScale == nil { startScale = binding.wrappedValue.scale }
            binding.wrappedValue.scale = min(0.20, max(0.025, (startScale ?? binding.wrappedValue.scale) * Double(factor)))
        }
        let twist = RotationGesture().onChanged { angle in
            guard !busy, let binding = overlayBinding(for: item) else { return }
            if startRotation == nil { startRotation = binding.wrappedValue.radians }
            binding.wrappedValue.radians = (startRotation ?? binding.wrappedValue.radians) + angle.radians
        }
        return drag.simultaneously(with: pinch.simultaneously(with: twist))
            .updating($fingersOnCanvas) { _, active, _ in active = true }
    }

    private func typingMargin(size: CGSize, visibleBottom: CGFloat) -> CGFloat {
        let pointSize = max(CGFloat(8), min(size.width, size.height) * CGFloat(overlay.scale))
        let room = min(size.height, max(0, visibleBottom))
        return min(room / 2, max(24, pointSize * 1.6))
    }

    private func overlayHandle(_ item: NaiseEditorTool, binding: Binding<NaiseEditorText>, size: CGSize, trash: CGPoint) -> some View {
        let value = binding.wrappedValue
        let bounds = value.layout(size: size).backgroundRect
        // The canvas gesture already moves the selected overlay.
        let mask: GestureMask = item == tool ? .subviews : .all
        // Give the main text enough room for two fingers; stamps sit close together.
        let minimum = item == .text ? CGSize(width: 120, height: 90) : CGSize(width: 44, height: 44)
        return Color.clear
            .frame(width: max(minimum.width, bounds.width), height: max(minimum.height, bounds.height))
            .contentShape(Rectangle())
            .rotationEffect(.radians(value.radians))
            .gesture(overlayGesture(for: item, size: size, yRange: 0.05...0.95, trash: trash), including: mask)
            .onTapGesture { tapOverlay(item) }
            .accessibilityLabel(value.value)
            .accessibilityHint(item == .text ? "Tap to edit; drag, pinch or rotate" : "Tap to select, tap again to change color; drag, pinch or rotate")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tapOverlay(item) }
            .position(x: size.width * CGFloat(value.x), y: size.height * CGFloat(value.y))
    }

    private var playbackBar: some View {
        HStack(spacing: 8) {
            Button { togglePlayback() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 28, height: 32)
            }.accessibilityLabel(playing ? "Pause" : "Play")
            Text(clock(position)).font(.caption2.monospacedDigit())
            Slider(value: $position, in: 0...max(0.01, duration), onEditingChanged: { active in
                scrubbing = active
                if !active { player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
            })
            Text(clock(duration)).font(.caption2.monospacedDigit())
        }
        .tint(.white)
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(.black.opacity(0.65), in: Capsule())
        .disabled(!ready || busy)
    }

    private func beginTyping() {
        guard tool == .text, !busy else { return }
        player.pause()
        editingText = true
    }

    private func canvasFont(size: CGFloat) -> Font {
        switch overlay.font {
        case .modern: return .system(size: size, weight: .semibold)
        case .classic: return .custom("Georgia-Italic", size: size)
        case .mono: return .system(size: size, weight: .medium, design: .monospaced)
        }
    }

    private func canvasTextField(size: CGSize, visibleBottom: CGFloat) -> some View {
        // Same minimum as the export renderer, so resizing is always visible.
        let pointSize = max(CGFloat(8), min(size.width, size.height) * CGFloat(overlay.scale))
        let alignment: TextAlignment = overlay.alignment == 0 ? .leading : overlay.alignment == 2 ? .trailing : .center
        let naturalY = size.height * CGFloat(overlay.y)
        let room = min(size.height, max(0, visibleBottom))
        let margin = typingMargin(size: size, visibleBottom: visibleBottom)
        let liveY = typingOnVideo && room < size.height
            ? max(margin, min(naturalY, room - margin))
            : naturalY
        let snug = overlay.layout(size: size, pointSize: pointSize).textRect
        let fieldWidth = min(size.width * 0.88, max(overlay.hasText ? 28 : 104, snug.width + 8))
        return TextField("Type here", text: $overlay.value, prompt: Text("Type here").foregroundColor(.white.opacity(0.85)), axis: .vertical)
            .focused($editingText)
            .font(canvasFont(size: pointSize))
            .multilineTextAlignment(alignment)
            .foregroundStyle(Color(uiColor: overlay.color.uiColor))
            .tint(.white)
            .lineLimit(1...6)
            .padding(4)
            .frame(width: max(1, fieldWidth))
            .background(overlay.background && overlay.hasText ? Color(uiColor: overlay.backgroundColor) : Color.clear,
                        in: RoundedRectangle(cornerRadius: max(3, pointSize * 0.22)))
            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            .rotationEffect(.radians(overlay.radians))
            .position(x: size.width * CGFloat(overlay.x), y: liveY)
            .opacity(typingOnVideo ? 1 : 0)
            .allowsHitTesting(typingOnVideo)
            .accessibilityHidden(!typingOnVideo)
            .accessibilityLabel("Type text on video")
    }

    private func tapOverlay(_ item: NaiseEditorTool) {
        guard !busy else { return }
        guard item != .text, let binding = overlayBinding(for: item) else { openTool(item); return }
        if tool == item {
            let colors = NaiseEditorColor.allCases
            let index = colors.firstIndex(of: binding.wrappedValue.color) ?? 0
            binding.wrappedValue.color = colors[(index + 1) % colors.count]
        } else {
            // Select without refreshing the stamped time or date.
            editingText = false
            dragOrigin = nil; startScale = nil; startRotation = nil
            tool = item
        }
    }

    private func openTool(_ item: NaiseEditorTool) {
        guard !busy else { return }
        editingText = false
        dragOrigin = nil; startScale = nil; startRotation = nil
        tool = item
        if item == .text {
            beginTyping()
        } else if item == .time {
            timeOverlay.value = Date().formatted(date: .omitted, time: .shortened)
        } else if item == .date {
            dateOverlay.value = Date().formatted(date: .abbreviated, time: .omitted)
        } else if item == .location {
            // First tap adds the current place; a later tap edits its name.
            if locationOverlay.hasText { editLocationName() } else { requestLocation() }
        } else if item == .music && mix.songURL == nil {
            player.pause()
            showSongLibrary = true
        }
    }

    private func requestLocation() {
        location.request()
        // An immediate repeat of the same error does not trigger onChange.
        if location.error != nil { editLocationName() }
    }

    private func editLocationName() {
        manualLocation = locationOverlay.value
        showManualLocation = true
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            ForEach(NaiseEditorTool.editingTools) { item in
                Button {
                    openTool(item)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.system(size: 21, weight: .medium))
                        Text(item.rawValue).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity).frame(height: 53)
                    .background {
                        if tool == item { RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.19)) }
                    }
                }.buttonStyle(NaisePressStyle())
            }
        }
        .padding(5)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.28), lineWidth: 1) }
        .disabled(busy)
    }

    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch tool {
            case .text:
                Button { beginTyping() } label: {
                    Label(overlay.hasText ? "Edit text" : "Add text", systemImage: "textformat")
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                }.buttonStyle(.plain)
                HStack(spacing: 4) {
                    ForEach(NaiseEditorFont.allCases, id: \.self) { font in
                        Button(font.rawValue) { overlay.font = font }
                            .font(.system(size: 13, design: font == .classic ? .serif : font == .mono ? .monospaced : .default))
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(overlay.font == font ? ink.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
                            .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 10) {
                    ForEach(NaiseEditorColor.allCases, id: \.self) { color in
                        Button { overlay.color = color } label: {
                            Circle().fill(Color(uiColor: color.uiColor)).frame(width: 23, height: 23)
                                .overlay { Circle().strokeBorder(.gray, lineWidth: 1) }
                                .padding(3).overlay { if overlay.color == color { Circle().strokeBorder(ink, lineWidth: 1.5) } }
                        }.buttonStyle(.plain).accessibilityLabel(color.rawValue)
                    }
                }
            case .preview:
                EmptyView()
            case .music:
                Button {
                    player.pause()
                    showSongLibrary = true
                } label: {
                    HStack {
                        Image(systemName: "music.note")
                        Text(songName.isEmpty ? "Choose song" : songName).lineLimit(1)
                        Spacer()
                        Image(systemName: "music.note.list")
                    }.padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
                if importing { ProgressView(importingVideoAudio ? "Extracting audio…" : "Loading song…") }
                if mix.songURL != nil {
                    waveformView
                    if maxSongStart > 0 {
                        HStack {
                            Text(clock(mix.songStart)).font(.caption.monospacedDigit())
                            Slider(value: $mix.songStart, in: 0...max(0.01, maxSongStart))
                            Text(clock(min(songDuration, mix.songStart + duration))).font(.caption.monospacedDigit())
                        }
                        Text("Drag to choose the part of the song").font(.caption2).foregroundStyle(.secondary)
                    }
                    valueSlider("Volume", value: $mix.songVolume, range: 0...1, suffix: "%", multiplier: 100)
                    valueSlider("Fade in", value: $mix.fadeIn, range: 0...5, suffix: "s")
                    valueSlider("Fade out", value: $mix.fadeOut, range: 0...5, suffix: "s")
                    Button("Remove song", role: .destructive) { removeSong() }.font(.caption)
                }
                Toggle("Mute original audio", isOn: Binding(get: { mix.originalVolume == 0 }, set: { mix.originalVolume = $0 ? 0 : 1 }))
                valueSlider("Original volume", value: $mix.originalVolume, range: 0...1, suffix: "%", multiplier: 100)
            case .cut:
                trimControls
            case .time:
                EmptyView()
            case .date:
                EmptyView()
            case .location:
                EmptyView()
            }
        }
        .padding(10)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.20), lineWidth: 1) }
        .disabled(busy)
    }

    private var trimMinimum: Double { min(sourceDuration, max(0.10, 1 / max(1, source.frameRate))) }

    private var trimControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if sourceDuration > trimMinimum, ready {
                let finish = trim.end ?? sourceDuration
                HStack {
                    Text("Trim").font(.headline)
                    Spacer()
                    Text(String(format: "%.2f s", max(0, finish - trim.start))).monospacedDigit()
                }
                HStack {
                    Text("Start").font(.caption)
                    Slider(value: Binding(
                        get: { trim.start },
                        set: { trim.start = min(max(0, $0), max(0, finish - trimMinimum)) }
                    ), in: 0...max(0.001, finish - trimMinimum))
                    Text(String(format: "%.2f", trim.start)).font(.caption.monospacedDigit())
                }
                HStack {
                    Text("End").font(.caption)
                    Slider(value: Binding(
                        get: { min(sourceDuration, trim.end ?? sourceDuration) },
                        set: { value in
                            let end = min(sourceDuration, max(trim.start + trimMinimum, value))
                            trim.end = end >= sourceDuration - 0.001 ? nil : end
                        }
                    ), in: min(sourceDuration, trim.start + trimMinimum)...max(sourceDuration, trim.start + trimMinimum + 0.001))
                    Text(String(format: "%.2f", finish)).font(.caption.monospacedDigit())
                }
                Button("Reset cut") { trim = NaiseEditorTrim() }
                    .font(.caption)
            } else {
                Text("Video is too short to trim or is still loading.").font(.caption)
            }
        }
    }

    private var filteredSongs: [NaiseSavedSong] {
        let query = librarySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.songs
            .filter { libraryFilter != "Favorites" || $0.favorite }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.artist.localizedCaseInsensitiveContains(query) }
            .sorted { libraryFilter == "Added" ? $0.added > $1.added : $0.lastUsed > $1.lastUsed }
    }

    private var songLibrarySheet: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button {
                        showingAudioPicker = true
                    } label: {
                        Label("Files", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                            .padding(12)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }.buttonStyle(.plain)
                    videoAudioPicker
                }
                .disabled(busy)
                .padding(.horizontal, 14)
                Picker("Filter", selection: $libraryFilter) {
                    Text("Recent").tag("Recent")
                    Text("Added").tag("Added")
                    Text("Favorites").tag("Favorites")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                if importing {
                    ProgressView(importingVideoAudio ? "Extracting audio…" : "Loading song…")
                }
                if filteredSongs.isEmpty {
                    ContentUnavailableView(library.songs.isEmpty ? "No songs yet" : "No matching songs",
                        systemImage: "music.note.list",
                        description: Text(library.songs.isEmpty ? "Import your audio files or audio from Photos once. Your saved songs will appear here." : "Try a different search or filter."))
                } else {
                    List {
                        ForEach(filteredSongs) { song in
                            songRow(song)
                        }
                    }
                    .listStyle(.plain)
                }
                Text("Your local library · Commercial catalog not connected")
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
            .navigationTitle("Song Library")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $librarySearch, prompt: "Search songs or artists")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showSongLibrary = false }.disabled(importing)
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(importing)
        .fileImporter(isPresented: $showingAudioPicker, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            Task { await importSong(result) }
        }
        .confirmationDialog("Delete this saved song?", isPresented: Binding(
            get: { deleteSong != nil }, set: { if !$0 { deleteSong = nil } }
        ), titleVisibility: .visible, presenting: deleteSong) { song in
            Button("Delete song", role: .destructive) {
                do { try library.remove(song) } catch { errorMessage = error.localizedDescription }
                deleteSong = nil
            }
            Button("Cancel", role: .cancel) { deleteSong = nil }
        } message: { _ in Text("This removes the saved file from NAISE+ only.") }
        .alert("Song Library", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func songRow(_ song: NaiseSavedSong) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await chooseSavedSong(song) }
            } label: {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(theme.metalGradient)
                        .frame(width: 44, height: 44)
                        .overlay { Image(systemName: "music.note").foregroundStyle(.black) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(song.artist.isEmpty ? clock(song.duration) : "\(song.artist) · \(clock(song.duration))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if mix.songURL == library.url(for: song) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white)
                    } else {
                        Image(systemName: "plus.circle")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(importing)
            Button {
                do { try library.toggleFavorite(song) } catch { errorMessage = error.localizedDescription }
            } label: {
                Image(systemName: song.favorite ? "heart.fill" : "heart")
                    .frame(width: 30, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(song.favorite ? "Remove favorite" : "Favorite")
            Menu {
                Button("Delete saved song", role: .destructive) { deleteSong = song }
                    .disabled(mix.songURL == library.url(for: song) || importing)
            } label: {
                Image(systemName: "ellipsis").frame(width: 25, height: 44)
            }
            .accessibilityLabel("Song options")
        }
    }

    @MainActor private func chooseSavedSong(_ song: NaiseSavedSong) async {
        guard !busy else { return }
        importing = true
        defer { importing = false }
        do {
            let url = library.url(for: song)
            guard FileManager.default.fileExists(atPath: url.path) else { throw naiseEditorError("Saved song is missing.") }
            let samples = await Task.detached(priority: .utility) { NaiseLocalVideoExporter.waveform(url) }.value
            try Task.checkCancellation()
            try library.markUsed(song)
            songName = song.title
            songDuration = song.duration
            waveform = samples
            mix.songStart = 0
            mix.songURL = url
            showSongLibrary = false
        } catch { errorMessage = error.localizedDescription }
    }

    private var videoAudioPicker: some View {
        PhotosPicker(selection: $audioVideoSelection, matching: .videos, preferredItemEncoding: .current) {
            HStack {
                Image(systemName: "film")
                Text("Extract audio from video")
                Spacer()
                Image(systemName: "plus")
            }.padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain)
    }

    private var waveformView: some View {
        GeometryReader { geo in
            let start = songDuration > 0 ? mix.songStart / songDuration : 0
            let span = songDuration > 0 ? min(duration, songDuration) / songDuration : 1
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7).fill(ink.opacity(0.07))
                Canvas { context, size in
                    guard !waveform.isEmpty else { return }
                    let step = size.width / CGFloat(waveform.count)
                    for (index, amplitude) in waveform.enumerated() {
                        let height = max(1, amplitude * size.height * 0.85)
                        let x = CGFloat(index) * step
                        context.fill(Path(roundedRect: CGRect(x: x, y: (size.height - height) / 2,
                            width: max(1, step * 0.65), height: height), cornerRadius: 1), with: .color(ink.opacity(0.65)))
                    }
                }
                RoundedRectangle(cornerRadius: 5).strokeBorder(ink, lineWidth: 1.5)
                    .background(ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .frame(width: max(2, geo.size.width * CGFloat(span)))
                    .offset(x: geo.size.width * CGFloat(start))
                if waveform.isEmpty { Text("Audio timing").font(.caption).frame(maxWidth: .infinity) }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { change in
                mix.songStart = min(maxSongStart, max(0, Double(change.location.x / max(1, geo.size.width)) * songDuration - duration / 2))
            })
        }.frame(height: 50)
    }

    private func valueSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, suffix: String, multiplier: Double = 1) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: multiplier == 100 ? "%.0f%@" : "%.1f%@", value.wrappedValue * multiplier, suffix))
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.caption)
            Slider(value: value, in: range)
        }
    }

    private func clock(_ seconds: Double) -> String {
        let value = seconds.isFinite ? Int(max(0, seconds)) : 0
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    private func togglePlayback() {
        guard ready, !busy else { return }
        if player.timeControlStatus == .playing { player.pause() }
        else {
            if position >= duration - 0.1 { player.seek(to: .zero) }
            player.play()
        }
    }

    @MainActor private func refreshPreview() async {
        do {
            // Debounce slider drags, keeping the current video playhead and playback state.
            try await Task.sleep(for: .milliseconds(160))
            let snapshot = PreviewSettings(sourceURL: source.url, mix: mix, trim: trim)
            let built = try await NaiseLocalVideoExporter.compose(sourceURL: source.url, mix: snapshot.mix,
                                                                 trim: snapshot.trim, frameRate: source.frameRate)
            try Task.checkCancellation()
            guard snapshot == PreviewSettings(sourceURL: source.url, mix: mix, trim: trim) else { return }
            let time = player.currentTime().seconds
            let resume = player.timeControlStatus == .playing
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.audioMix
            sourceDuration = built.sourceDuration.seconds
            duration = built.duration.seconds
            player.replaceCurrentItem(with: item)
            if time.isFinite, time > 0 {
                await player.seek(to: CMTime(seconds: min(time, duration), preferredTimescale: 600))
            }
            guard !Task.isCancelled, snapshot == PreviewSettings(sourceURL: source.url, mix: mix, trim: trim) else { return }
            ready = true
            if resume && !busy { player.play() }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { ready = false; player.pause(); errorMessage = error.localizedDescription }
        }
    }

    @MainActor private func importSong(_ result: Result<[URL], Error>) async {
        guard !busy else { return }
        importing = true
        defer { importing = false }
        var temp: URL?
        do {
            guard let picked = try result.get().first else { return }
            let access = picked.startAccessingSecurityScopedResource()
            defer { if access { picked.stopAccessingSecurityScopedResource() } }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("naise-song-\(UUID().uuidString)")
                .appendingPathExtension(picked.pathExtension.isEmpty ? "m4a" : picked.pathExtension)
            temp = url
            try await Task.detached(priority: .utility) {
                try FileManager.default.copyItem(at: picked, to: url)
            }.value
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.hasProtectedContent) == false else {
                throw naiseEditorError("This protected audio cannot be imported. Choose an unrestricted local audio file.")
            }
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw naiseEditorError("The selected file has no audio track.")
            }
            let range = try await track.load(.timeRange)
            guard range.duration.seconds.isFinite && range.duration.seconds > 0 else {
                throw naiseEditorError("The selected song has an invalid duration.")
            }
            let samples = await Task.detached(priority: .utility) { NaiseLocalVideoExporter.waveform(url) }.value
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            let titleItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first
            let artistItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtist).first
            let title = titleItem?.stringValue
            let artist = artistItem?.stringValue
            try Task.checkCancellation()
            let entry = try library.add(temporaryURL: url,
                title: title ?? picked.deletingPathExtension().lastPathComponent,
                artist: artist ?? "", duration: range.duration.seconds)
            temp = nil
            songDuration = entry.duration
            songName = entry.title
            waveform = samples
            mix.songStart = 0
            mix.songURL = library.url(for: entry)
            showSongLibrary = false
        } catch {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            if (error as NSError).code != NSUserCancelledError { errorMessage = error.localizedDescription }
        }
    }

    @MainActor private func importVideoSong(_ selected: PhotosPickerItem) async {
        defer {
            importingVideoAudio = false
            importing = false
        }
        var temp: URL?
        do {
            guard let video = try await selected.loadTransferable(type: NaiseAudioSourceVideo.self) else {
                throw naiseEditorError("Photos could not provide the selected video.")
            }
            // Remove the temporary source video whether extraction succeeds or fails.
            defer { try? FileManager.default.removeItem(at: video.url) }
            let audioURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("naise-song-\(UUID().uuidString).m4a")
            temp = audioURL
            let extractedDuration = try await NaiseVideoAudioExtractor.extract(from: video.url, to: audioURL)
            let samples = await Task.detached(priority: .utility) {
                NaiseLocalVideoExporter.waveform(audioURL)
            }.value
            try Task.checkCancellation()
            let entry = try library.add(temporaryURL: audioURL,
                title: "Audio from video · " + Date().formatted(date: .abbreviated, time: .shortened),
                artist: "", duration: extractedDuration)
            temp = nil
            songDuration = entry.duration
            songName = entry.title
            waveform = samples
            mix.songStart = 0
            mix.songURL = library.url(for: entry)
            showSongLibrary = false
        } catch {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            if !(error is CancellationError), (error as NSError).code != NSUserCancelledError {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func removeSong() {
        mix.songURL = nil
        mix.songStart = 0
        songName = ""
        songDuration = 0
        waveform = []
    }

    @MainActor private func commitEditsIfNeeded() async throws -> NaiseLocalOutput {
        guard outputs.selected?.url == source.url else { throw naiseEditorError("Result has changed. Original kept.") }
        guard changed else { return source }
        guard !exporting, !importing, ready else { throw naiseEditorError("Preview is not ready.") }
        exporting = true
        player.pause()
        progress = 0.08
        defer { exporting = false }
        var temp: URL?
        do {
            let url = try await NaiseLocalVideoExporter.export(source: source, mix: mix, overlays: overlays,
                                                               trim: trim, maxBytes: request.maxBytes) { value in
                progress = value
            }
            temp = url
            let file = try await NaiseLocalOutput.inspect(url, job: source.jobID, variant: source.variant)
            guard source.frameRate > 0, file.frameRate > 0,
                  file.width == source.width, file.height == source.height,
                  NaiseSocialPolicy.matchesFrameRate(file.frameRate, selected: Int(source.frameRate.rounded())) else {
                throw naiseEditorError("Edited video did not preserve the original resolution or frame rate. Original kept.")
            }
            if source.color.contains("HDR"),
               (!source.color.contains("10-bit") || file.color != source.color) {
                throw naiseEditorError("HDR could not be verified after editing. Original kept.")
            }
            if source.color == "SDR", file.color.contains("HDR") {
                throw naiseEditorError("Unexpected HDR conversion. Original kept.")
            }
            if let limit = request.maxBytes, file.bytes > limit {
                throw naiseEditorError("Edited video exceeds the selected platform size limit. Original kept. Try a shorter or smaller input.")
            }
            try Task.checkCancellation()
            guard onApply(file, source) else { throw naiseEditorError("Result has changed. Original kept.") }
            temp = nil
            useOutput(file)
            return file
        } catch {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            throw error
        }
    }
}

private enum NaiseLocalVideoExporter {
    struct Built {
        let composition: AVMutableComposition
        let videoTrack: AVMutableCompositionTrack
        let sourceVideo: AVAssetTrack
        let audioMix: AVMutableAudioMix
        let duration: CMTime
        let sourceDuration: CMTime
        let hasAudio: Bool
    }

    static func waveform(_ url: URL) -> [CGFloat] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { return [] }
        let count = 100
        var peaks = [Float](repeating: 0, count: count)
        // A bounded set of samples provides a preview without decoding an entire long song.
        for bucket in 0..<count {
            let start = AVAudioFramePosition(Double(file.length) * Double(bucket) / Double(count))
            file.framePosition = min(start, file.length - 1)
            let remaining = file.length - file.framePosition
            do { try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(2048), remaining))) }
            catch { return [] }
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { continue }
            for frame in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
                for channel in 0..<Int(buffer.format.channelCount) {
                    peaks[bucket] = max(peaks[bucket], abs(samples[channel][frame]))
                }
            }
        }
        let maxPeak = max(0.001, peaks.max() ?? 1)
        return peaks.map { CGFloat(min(1, $0 / maxPeak)) }
    }

    @MainActor static func compose(sourceURL: URL, mix: NaiseEditorMix, trim: NaiseEditorTrim, frameRate: Double) async throws -> Built {
        let source = AVURLAsset(url: sourceURL)
        guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else {
            throw naiseEditorError("The enhanced video has no video track.")
        }
        let fullRange = try await sourceVideo.load(.timeRange)
        let videoRange = try trim.range(in: fullRange, frameRate: frameRate)
        let duration = videoRange.duration
        guard duration.seconds.isFinite && duration.seconds > 0 else { throw naiseEditorError("Invalid video duration.") }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw naiseEditorError("Cannot create a video track.")
        }
        try video.insertTimeRange(videoRange, of: sourceVideo, at: .zero)
        video.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audioMix = AVMutableAudioMix()
        var inputs: [AVMutableAudioMixInputParameters] = []
        let originalAudio = try await source.loadTracks(withMediaType: .audio).first
        let originalGain = originalAudio == nil ? 0 : mix.originalVolume
        let songGain = mix.songURL == nil ? 0 : mix.songVolume
        let gainSum = max(1, originalGain + songGain)
        if mix.originalVolume > 0, let original = originalAudio,
           let destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let originalRange = try await original.load(.timeRange)
            let range = originalRange.intersection(videoRange)
            if range.duration > .zero {
                let offset = range.start - videoRange.start
                try destination.insertTimeRange(range, of: original, at: offset)
                let input = AVMutableAudioMixInputParameters(track: destination)
                // Headroom when overlaying a second track prevents the sum clipping.
                input.setVolume(Float(originalGain / gainSum), at: .zero)
                inputs.append(input)
            }
        }
        if let url = mix.songURL {
            let asset = AVURLAsset(url: url)
            guard let song = try await asset.loadTracks(withMediaType: .audio).first,
                  let destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw naiseEditorError("The selected song cannot be read.")
            }
            let range = try await song.load(.timeRange)
            let offset = CMTime(seconds: max(0, min(mix.songStart, max(0, range.duration.seconds - min(range.duration.seconds, duration.seconds)))), preferredTimescale: 600)
            let length = CMTimeMinimum(duration, range.duration - offset)
            guard length > .zero else { throw naiseEditorError("Selected audio range is empty.") }
            try destination.insertTimeRange(CMTimeRange(start: range.start + offset, duration: length), of: song, at: .zero)
            let input = AVMutableAudioMixInputParameters(track: destination)
            let volume = Float(songGain / gainSum)
            let fadeIn = min(mix.fadeIn, length.seconds / 2)
            let fadeOut = min(mix.fadeOut, length.seconds / 2)
            if fadeIn > 0 {
                input.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                    timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: fadeIn, preferredTimescale: 600)))
            } else { input.setVolume(volume, at: .zero) }
            if fadeOut > 0 {
                let fade = CMTime(seconds: fadeOut, preferredTimescale: 600)
                input.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                    timeRange: CMTimeRange(start: length - fade, duration: fade))
            }
            inputs.append(input)
        }
        audioMix.inputParameters = inputs
        return Built(composition: composition, videoTrack: video, sourceVideo: sourceVideo,
                     audioMix: audioMix, duration: duration, sourceDuration: fullRange.duration, hasAudio: !inputs.isEmpty)
    }

    @MainActor static func run(_ session: AVAssetExportSession, url: URL, fileType: AVFileType,
                               progress: @escaping (Double) -> Void) async throws {
        session.outputURL = url
        session.outputFileType = fileType
        session.shouldOptimizeForNetworkUse = true
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
        defer { monitor.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                if session.status == .completed { continuation.resume() }
                else { continuation.resume(throwing: session.error ?? naiseEditorError("Video export failed.")) }
            }
        }
    }

    @MainActor static func export(source: NaiseLocalOutput, mix: NaiseEditorMix, overlays: [NaiseEditorText],
                                  trim: NaiseEditorTrim, maxBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> URL {
        let built = try await compose(sourceURL: source.url, mix: mix, trim: trim, frameRate: source.frameRate)
        let directory = FileManager.default.temporaryDirectory
        let output = directory.appendingPathComponent("naise-edited-\(UUID().uuidString).mp4")
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: output) } }
        let hasOverlays = overlays.contains(where: { $0.hasText })
        if !hasOverlays && !trim.changed {
            // Render only the audio mix, then mux it with the ORIGINAL compressed video.
            // Passthrough ignores audioMix, so the audio must be mixed in a separate pass.
            let audioURL = directory.appendingPathComponent("naise-mixed-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: audioURL) }
            let mux = AVMutableComposition()
            guard let video = mux.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw naiseEditorError("Cannot prepare the edited video.")
            }
            try video.insertTimeRange(CMTimeRange(start: .zero, duration: built.duration), of: built.videoTrack, at: .zero)
            video.preferredTransform = built.videoTrack.preferredTransform
            if built.hasAudio {
                // The M4A preset exports audio only from the composition and applies the mix.
                guard let render = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A),
                      render.supportedFileTypes.contains(.m4a) else {
                    throw naiseEditorError("Cannot render the audio mix.")
                }
                render.audioMix = built.audioMix
                try await run(render, url: audioURL, fileType: .m4a) { progress(0.1 + 0.5 * $0) }
                let asset = AVURLAsset(url: audioURL)
                guard let audio = try await asset.loadTracks(withMediaType: .audio).first,
                      let destination = mux.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw naiseEditorError("Mixed audio file is invalid.")
                }
                let range = try await audio.load(.timeRange)
                try destination.insertTimeRange(CMTimeRange(start: range.start, duration: CMTimeMinimum(range.duration, built.duration)), of: audio, at: .zero)
            }
            progress(0.65)
            guard let exporter = AVAssetExportSession(asset: mux, presetName: AVAssetExportPresetPassthrough),
                  exporter.supportedFileTypes.contains(.mp4) else {
                throw naiseEditorError("This video cannot be copied without re-encoding.")
            }
            try await run(exporter, url: output, fileType: .mp4) { progress(0.65 + 0.27 * $0) }
        } else {
            let sourceTrack = built.sourceVideo
            let size = try await sourceTrack.load(.naturalSize)
            let transform = try await sourceTrack.load(.preferredTransform)
            let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
            let display = bounds.size
            guard display.width > 0, display.height > 0 else { throw naiseEditorError("Invalid video size.") }
            let composition = AVMutableVideoComposition()
            composition.renderSize = display
            let rate = Int(source.frameRate.rounded())
            guard NaiseSocialPolicy.matchesFrameRate(source.frameRate, selected: rate) else {
                throw naiseEditorError("Source video does not have the selected 30 or 60 FPS frame rate.")
            }
            composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(rate))
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: built.duration)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: built.videoTrack)
            layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)), at: .zero)
            instruction.layerInstructions = [layer]
            composition.instructions = [instruction]
            let descriptions = try await sourceTrack.load(.formatDescriptions)
            let evidence = descriptions.map { NaiseLocalOutput.ColorEvidence($0) }
            func same(_ values: [String?]) -> String? {
                guard let first = values.first ?? nil, values.allSatisfy({ $0 == first }) else { return nil }
                return first
            }
            composition.colorPrimaries = same(evidence.map(\.primaries))
            composition.colorTransferFunction = same(evidence.map(\.transfer))
            composition.colorYCbCrMatrix = same(evidence.map(\.matrix))
            if hasOverlays {
                let parent = CALayer()
                parent.frame = CGRect(origin: .zero, size: display)
                let video = CALayer()
                video.frame = parent.bounds
                parent.addSublayer(video)
                let overlay = CALayer()
                overlay.frame = parent.bounds
                guard let renderedText = NaiseEditorText.render(overlays, size: display)?.cgImage else {
                    throw naiseEditorError("Could not render the overlays.")
                }
                overlay.contents = renderedText
                overlay.contentsGravity = .resize
                parent.addSublayer(overlay)
                composition.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
            }
            let codec = descriptions.first.map { CMFormatDescriptionGetMediaSubType($0) }
            let preset = codec == kCMVideoCodecType_H264 ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
            guard let exporter = AVAssetExportSession(asset: built.composition, presetName: preset),
                  exporter.supportedFileTypes.contains(.mp4) else {
                throw naiseEditorError("This device cannot export the selected video format.")
            }
            exporter.videoComposition = composition
            exporter.audioMix = built.audioMix
            if let maxBytes { exporter.fileLengthLimit = maxBytes }
            progress(0.25)
            try await run(exporter, url: output, fileType: .mp4) { progress(0.25 + 0.67 * $0) }
        }
        progress(0.94)
        // Never silently change the source codec, including WhatsApp's compatibility output.
        let result = AVURLAsset(url: output)
        guard let track = try await result.loadTracks(withMediaType: .video).first,
              let originalDescription = try await built.sourceVideo.load(.formatDescriptions).first,
              let newDescription = try await track.load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(originalDescription) == CMFormatDescriptionGetMediaSubType(newDescription) else {
            throw naiseEditorError("Could not preserve the original video codec. Original kept.")
        }
        let actualRange = try await track.load(.timeRange)
        let actualDuration = actualRange.duration.seconds
        guard actualDuration.isFinite, abs(actualDuration - built.duration.seconds) <= 0.08 else {
            throw naiseEditorError("Edited video duration changed. Original kept.")
        }
        completed = true
        progress(1)
        return output
    }
}
