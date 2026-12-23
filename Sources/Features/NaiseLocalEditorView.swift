import SwiftUI
import AVFoundation
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import UIKit
import Combine

enum NaiseEditorTool: String, CaseIterable, Identifiable {
    case text = "Text", music = "Music", audio = "Audio"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .text: return "textformat"
        case .music: return "music.note"
        case .audio: return "waveform"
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

    // One rasterizer serves both the live overlay and the final composition.
    // Normalized coordinates are relative to the actual displayed video, not the phone.
    @MainActor func image(size: CGSize) -> UIImage? {
        guard hasText, size.width >= 1, size.height >= 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let unit = min(size.width, size.height)
        let pointSize = max(8, unit * CGFloat(scale))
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
        let string = NSAttributedString(string: value, attributes: attributes)
        let width = size.width * 0.88
        let measured = string.boundingRect(with: CGSize(width: width, height: size.height),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let height = min(size.height * 0.9, ceil(measured.height + 2))
        let rect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            context.translateBy(x: size.width * CGFloat(x), y: size.height * CGFloat(y))
            context.rotate(by: CGFloat(radians))
            if background {
                UIColor.black.withAlphaComponent(0.55).setFill()
                UIBezierPath(roundedRect: rect.insetBy(dx: -pointSize * 0.12, dy: -pointSize * 0.12),
                             cornerRadius: pointSize * 0.16).fill()
            }
            string.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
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
    let onApply: (NaiseLocalOutput) -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var tool: NaiseEditorTool
    @State private var overlay = NaiseEditorText()
    @State private var mix = NaiseEditorMix()
    @State private var player = AVPlayer()
    @State private var showingAudioPicker = false
    @State private var audioVideoSelection: PhotosPickerItem?
    @State private var importingVideoAudio = false
    @State private var songName = ""
    @State private var importedSongs: Set<URL> = []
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
    @FocusState private var editingText: Bool
    @State private var keyboardFrame = CGRect.null
    @State private var unobscuredTextSize = CGSize.zero

    init(request: NaiseEditorRequest, onApply: @escaping (NaiseLocalOutput) -> Bool) {
        self.request = request
        self.onApply = onApply
        _tool = State(initialValue: request.tool)
    }

    private var changed: Bool { mix.changed || overlay.hasText }
    private var ratio: CGFloat { CGFloat(request.source.width) / CGFloat(max(1, request.source.height)) }
    private var maxSongStart: Double { max(0, songDuration - min(duration, songDuration)) }
    private var ink: Color { scheme == .dark ? .white : .black }
    private var typingOnVideo: Bool { tool == .text && editingText }

    var body: some View {
        GeometryReader { geo in
            if tool == .text {
                immersiveTextEditor
            } else {
                let wide = geo.size.width > 600 && geo.size.width > geo.size.height
                VStack(spacing: 10) {
                    header
                    if wide {
                        HStack(alignment: .top, spacing: 12) {
                            preview().frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(!exporting)
                            ScrollView { VStack(spacing: 12) { toolbar; controls } }
                                .frame(width: min(340, geo.size.width * 0.47))
                        }
                    } else {
                        GeometryReader { space in
                            let available = max(0, space.size.height - 81)
                            let previewFloor = min(CGFloat(140), available * 0.38)
                            let panelHeight = min(preferredPanelHeight, max(0, available - previewFloor))
                            VStack(spacing: 10) {
                                preview()
                                    .frame(height: max(0, available - panelHeight))
                                    .allowsHitTesting(!exporting)
                                toolbar.frame(height: 61)
                                ScrollView { controls }
                                    .scrollIndicators(.visible)
                                    .scrollBounceBehavior(.basedOnSize)
                                    .frame(height: panelHeight)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    if exporting { exportStatus }
                }
                .padding(12)
            }
        }
        // Let the system keyboard cover the full-size text canvas instead of
        // reducing its proposed layout height. Music/Audio retain their own layout.
        .ignoresSafeArea(.keyboard, edges: tool == .text ? .bottom : [])
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let value = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue {
                keyboardFrame = value.cgRectValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardFrame = .null
        }
        .background {
            LinearGradient(colors: scheme == .dark ? [Color(white: 0.16), .black] : [Color(white: 0.92), .white],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
        }
        .foregroundStyle(ink)
        .tint(ink)
        .interactiveDismissDisabled(true)
        .task(id: mix) { await refreshPreview() }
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
            player.pause()
            player.replaceCurrentItem(with: nil)
            for url in importedSongs { try? FileManager.default.removeItem(at: url) }
        }
        .fileImporter(isPresented: $showingAudioPicker, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            Task { await importSong(result) }
        }
        .onChange(of: audioVideoSelection) { _, selected in
            guard let selected else { return }
            // Clearing the selection also permits choosing the same video again.
            audioVideoSelection = nil
            guard !importing, !exporting else { return }
            importing = true
            importingVideoAudio = true
            Task { await importVideoSong(selected) }
        }
        .alert("Editor", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .confirmationDialog("Discard these edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard edits", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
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

    private var immersiveTextEditor: some View {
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
                    .allowsHitTesting(!exporting)
                VStack(spacing: 8) {
                    header
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .background(.black.opacity(0.52), in: Capsule())
                        .padding(.horizontal, 12)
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
                        if canvasSize.width > 600 {
                            HStack {
                                Spacer(minLength: 0)
                                ScrollView { textCanvasControls }
                                    .scrollBounceBehavior(.basedOnSize)
                                    .frame(width: min(320, canvasSize.width * 0.47),
                                           height: min(245, max(100, canvasSize.height - 76)))
                            }
                            .padding(.trailing, 12)
                            .padding(.bottom, 8)
                        } else {
                            textCanvasControls
                                .padding(.horizontal, 12)
                                .padding(.bottom, 8)
                        }
                    }
                }
                .frame(width: canvasSize.width, height: canvasSize.height)
            }
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .top)
            .onChange(of: space.size, initial: true) { _, size in
                if !typingOnVideo && size.width > 1 && size.height > 1 {
                    unobscuredTextSize = size
                }
            }
        }
    }

    private var textCanvasControls: some View {
        VStack(spacing: 6) {
            playbackBar
            toolbar
            controls
            if exporting { exportStatus }
        }
    }

    private var typingStyleBar: some View {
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
        .padding(5)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 15))
    }

    private var preferredPanelHeight: CGFloat {
        switch tool {
        case .text: return 182
        case .music: return mix.songURL != nil ? 365 : (importing ? 162 : 126)
        case .audio: return 132
        }
    }

    private var header: some View {
        HStack {
            Button("Cancel") {
                editingText = false
                if changed { confirmDiscard = true } else { dismiss() }
            }.disabled(exporting || importing)
            Spacer()
            Text(tool.rawValue).font(.headline)
            Spacer()
            Button(typingOnVideo ? "Done" : changed ? "Apply" : "Done") {
                if typingOnVideo {
                    // Finish typing, not the entire edit. Let the user position and
                    // style the text, listen to music, and apply when satisfied.
                    editingText = false
                    return
                }
                if changed { Task { await export() } } else { dismiss() }
            }
            .fontWeight(.semibold)
            .disabled(exporting || importing || (!ready && !typingOnVideo))
        }
        .frame(height: 42)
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
                ? max(0, min(height, keyboardFrame.minY - videoTop - 54))
                : height
            ZStack {
                Color.black
                ZStack {
                    NaisePlayerSurface(player: player)
                    if !typingOnVideo, let image = overlay.image(size: size) {
                        Image(uiImage: image).resizable().allowsHitTesting(false)
                    }
                    if tool == .text, overlay.hasText, !typingOnVideo {
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture().onChanged { change in
                                if dragOrigin == nil { dragOrigin = CGPoint(x: CGFloat(overlay.x), y: CGFloat(overlay.y)) }
                                guard let origin = dragOrigin else { return }
                                overlay.x = min(0.95, max(0.05, Double(origin.x + change.translation.width / width)))
                                overlay.y = min(0.95, max(0.05, Double(origin.y + change.translation.height / height)))
                            }.onEnded { _ in dragOrigin = nil })
                            .simultaneousGesture(MagnificationGesture().onChanged { value in
                                if startScale == nil { startScale = overlay.scale }
                                overlay.scale = min(0.20, max(0.025, (startScale ?? overlay.scale) * Double(value)))
                            }.onEnded { _ in startScale = nil })
                            .simultaneousGesture(RotationGesture().onChanged { angle in
                                if startRotation == nil { startRotation = overlay.radians }
                                overlay.radians = (startRotation ?? overlay.radians) + angle.radians
                            }.onEnded { _ in startRotation = nil })
                            .onTapGesture { beginTyping() }
                            .accessibilityLabel("Tap to edit, drag, pinch or rotate text")
                            .accessibilityAction { beginTyping() }
                    } else if tool == .text && !editingText {
                        Button { beginTyping() } label: {
                            Label("Add text", systemImage: "textformat")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 15).padding(.vertical, 9)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    if tool == .text {
                        // This field stays mounted while entering and leaving focus.
                        // It is positioned within the fitted video, not below it.
                        canvasTextField(size: size, visibleBottom: visibleTextBottom)
                    }
                }.frame(width: width, height: height).clipped()
                if !ready { ProgressView().tint(.white) }
                if showPlaybackControls && !typingOnVideo {
                    playbackBar
                        .padding(8)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
        }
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
        .disabled(!ready || exporting)
    }

    private func beginTyping() {
        guard tool == .text, !exporting, !importing else { return }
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
        // Slightly magnify tiny type while the keyboard is visible for legibility.
        // Actual size and normalized position remain unchanged for the raster/export.
        let pointSize = max(CGFloat(14), min(size.width, size.height) * CGFloat(overlay.scale))
        let alignment: TextAlignment = overlay.alignment == 0 ? .leading : overlay.alignment == 2 ? .trailing : .center
        let naturalY = size.height * CGFloat(overlay.y)
        let room = min(size.height, max(0, visibleBottom))
        let margin = min(room / 2, max(24, pointSize * 1.6))
        let liveY = typingOnVideo && room < size.height
            ? max(margin, min(naturalY, room - margin))
            : naturalY
        return TextField("Type here", text: $overlay.value, prompt: Text("Type here").foregroundColor(.white.opacity(0.85)), axis: .vertical)
            .focused($editingText)
            .font(canvasFont(size: pointSize))
            .multilineTextAlignment(alignment)
            .foregroundStyle(Color(uiColor: overlay.color.uiColor))
            .tint(.white)
            .lineLimit(1...6)
            .padding(4)
            .frame(width: max(1, size.width * 0.88))
            .background(overlay.background ? Color.black.opacity(0.55) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            .rotationEffect(.radians(overlay.radians))
            .position(x: size.width * CGFloat(overlay.x), y: liveY)
            .opacity(typingOnVideo ? 1 : 0)
            .allowsHitTesting(typingOnVideo)
            .accessibilityHidden(!typingOnVideo)
            .accessibilityLabel("Type text on video")
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            ForEach(NaiseEditorTool.allCases) { item in
                Button {
                    if item == .text && tool == .text {
                        beginTyping()
                    } else {
                        editingText = false
                        tool = item
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.system(size: 21, weight: .medium))
                        Text(item.rawValue).font(.caption)
                    }
                    .frame(maxWidth: .infinity).frame(height: 53)
                    .background {
                        if tool == item { RoundedRectangle(cornerRadius: 12).fill(ink.opacity(0.13)) }
                    }
                }.buttonStyle(.plain)
            }
        }.padding(4).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 17))
        .disabled(exporting || importing)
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
                    Spacer(minLength: 0)
                    Button { overlay.alignment = (overlay.alignment + 1) % 3 } label: {
                        Image(systemName: ["text.alignleft", "text.aligncenter", "text.alignright"][overlay.alignment])
                    }.accessibilityLabel("Text alignment")
                    Button { overlay.background.toggle() } label: {
                        Image(systemName: overlay.background ? "square.fill" : "square")
                    }.accessibilityLabel("Text background")
                    Button { overlay = NaiseEditorText() } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }.accessibilityLabel("Reset text")
                }
                HStack { Image(systemName: "textformat.size"); Slider(value: $overlay.scale, in: 0.025...0.20) }
            case .music:
                Button {
                    showingAudioPicker = true
                } label: {
                    HStack {
                        Image(systemName: "music.note")
                        Text(songName.isEmpty ? "Choose song from Files" : songName).lineLimit(1)
                        Spacer()
                        Image(systemName: "plus")
                    }.padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
                videoAudioPicker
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
            case .audio:
                Toggle("Mute original audio", isOn: Binding(get: { mix.originalVolume == 0 }, set: { mix.originalVolume = $0 ? 0 : 1 }))
                valueSlider("Original volume", value: $mix.originalVolume, range: 0...1, suffix: "%", multiplier: 100)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .disabled(exporting || importing)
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
        guard ready else { return }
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
            let snapshot = mix
            let built = try await NaiseLocalVideoExporter.compose(sourceURL: request.source.url, mix: snapshot)
            try Task.checkCancellation()
            guard snapshot == mix else { return }
            let time = player.currentTime().seconds
            let resume = player.timeControlStatus == .playing
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.audioMix
            duration = built.duration.seconds
            player.replaceCurrentItem(with: item)
            if time.isFinite, time > 0 {
                await player.seek(to: CMTime(seconds: min(time, duration), preferredTimescale: 600))
            }
            guard !Task.isCancelled, snapshot == mix else { return }
            ready = true
            if resume && !exporting { player.play() }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { ready = false; player.pause(); errorMessage = error.localizedDescription }
        }
    }

    @MainActor private func importSong(_ result: Result<[URL], Error>) async {
        guard !importing, !exporting else { return }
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
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw naiseEditorError("The selected file has no audio track.")
            }
            let range = try await track.load(.timeRange)
            guard range.duration.seconds.isFinite && range.duration.seconds > 0 else {
                throw naiseEditorError("The selected song has an invalid duration.")
            }
            let samples = await Task.detached(priority: .utility) { NaiseLocalVideoExporter.waveform(url) }.value
            importedSongs.insert(url)
            songDuration = range.duration.seconds
            songName = picked.lastPathComponent
            waveform = samples
            mix.songStart = 0
            mix.songURL = url
            temp = nil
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
            importedSongs.insert(audioURL)
            songDuration = extractedDuration
            songName = "Audio from video"
            waveform = samples
            mix.songStart = 0
            mix.songURL = audioURL
            temp = nil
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

    @MainActor private func export() async {
        guard !exporting, !importing, ready, changed else { return }
        exporting = true
        player.pause()
        progress = 0.08
        defer { exporting = false }
        var temp: URL?
        do {
            let url = try await NaiseLocalVideoExporter.export(source: request.source, mix: mix, text: overlay,
                                                               maxBytes: request.maxBytes) { value in
                progress = value
            }
            temp = url
            let file = try await NaiseLocalOutput.inspect(url, job: request.source.jobID, variant: request.source.variant)
            guard request.source.frameRate > 0, file.frameRate > 0,
                  file.width == request.source.width, file.height == request.source.height,
                  NaiseSocialPolicy.matchesFrameRate(file.frameRate, selected: Int(request.source.frameRate.rounded())) else {
                throw naiseEditorError("Edited video did not preserve the original resolution or frame rate. Original kept.")
            }
            if request.source.color.contains("HDR"),
               (!request.source.color.contains("10-bit") || file.color != request.source.color) {
                throw naiseEditorError("HDR could not be verified after editing. Original kept.")
            }
            if request.source.color == "SDR", file.color.contains("HDR") {
                throw naiseEditorError("Unexpected HDR conversion. Original kept.")
            }
            if let limit = request.maxBytes, file.bytes > limit {
                throw naiseEditorError("Edited video exceeds the selected platform size limit. Original kept. Try a shorter or smaller input.")
            }
            guard onApply(file) else { throw naiseEditorError("Result has changed. Original kept.") }
            temp = nil
            dismiss()
        } catch {
            if let temp { try? FileManager.default.removeItem(at: temp) }
            errorMessage = error.localizedDescription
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

    @MainActor static func compose(sourceURL: URL, mix: NaiseEditorMix) async throws -> Built {
        let source = AVURLAsset(url: sourceURL)
        guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else {
            throw naiseEditorError("The enhanced video has no video track.")
        }
        let videoRange = try await sourceVideo.load(.timeRange)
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
                     audioMix: audioMix, duration: duration, hasAudio: !inputs.isEmpty)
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

    @MainActor static func export(source: NaiseLocalOutput, mix: NaiseEditorMix, text: NaiseEditorText,
                                  maxBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> URL {
        let built = try await compose(sourceURL: source.url, mix: mix)
        let directory = FileManager.default.temporaryDirectory
        let output = directory.appendingPathComponent("naise-edited-\(UUID().uuidString).mp4")
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: output) } }
        if !text.hasText {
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
            let parent = CALayer()
            parent.frame = CGRect(origin: .zero, size: display)
            let video = CALayer()
            video.frame = parent.bounds
            parent.addSublayer(video)
            let overlay = CALayer()
            overlay.frame = parent.bounds
            guard let renderedText = text.image(size: display)?.cgImage else {
                throw naiseEditorError("Could not render the text overlay.")
            }
            overlay.contents = renderedText
            overlay.contentsGravity = .resize
            parent.addSublayer(overlay)
            composition.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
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
