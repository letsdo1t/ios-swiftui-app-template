import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import Photos
import UIKit

/// Local, post-enhancement editor. It never writes to or replaces the Enhanced source.
struct NaiseLocalEditorView: View {
    let sourceURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var showingAudioPicker = false
    @State private var songURL: URL?
    @State private var songName = "No song selected"
    @State private var muteOriginal = false
    @State private var songVolume: Double = 0.8
    @State private var fadeInDuration: Double = 1.0
    @State private var fadeOutDuration: Double = 1.0
    @State private var overlayText = ""
    @State private var isExporting = false
    @State private var progress = 0.0
    @State private var errorMessage: String?
    @State private var exportedURL: URL?

    var body: some View {
        NavigationStack {
            Form {
                Section("ADD SONG") {
                    HStack {
                        Image(systemName: "music.note")
                        Text(songName).lineLimit(1)
                    }
                    Button("Choose audio file") { showingAudioPicker = true }
                    if songURL != nil {
                        VStack(alignment: .leading) {
                            Text("Song volume: \(Int(songVolume * 100))%")
                            Slider(value: $songVolume, in: 0...1)
                            Text("Fade in: \(fadeInDuration, specifier: "%.1f") sec")
                            Slider(value: $fadeInDuration, in: 0...5, step: 0.5)
                            Text("Fade out: \(fadeOutDuration, specifier: "%.1f") sec")
                            Slider(value: $fadeOutDuration, in: 0...5, step: 0.5)
                        }
                        Button("Remove song", role: .destructive) {
                            songURL = nil
                            songName = "No song selected"
                        }
                    }
                }

                Section("ORIGINAL AUDIO") {
                    Toggle("Mute Original Audio", isOn: $muteOriginal)
                    Text("The added song remains audible when the original audio is muted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("ADD TEXT") {
                    TextField("Enter text to display on video", text: $overlayText, axis: .vertical)
                        .lineLimit(1...4)
                }

                if isExporting {
                    Section("EXPORT") {
                        ProgressView(value: progress)
                        Text("Creating a separate edited copy…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if let exportedURL {
                    Section("READY") {
                        Label("Edited video created", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        ShareLink(item: exportedURL) { Label("Share edited video", systemImage: "square.and.arrow.up") }
                        Button("Save edited video to Photos") { Task { await saveToPhotos(exportedURL) } }
                    }
                }
            }
            .navigationTitle("Edit Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isExporting ? "Exporting…" : "Export") { Task { await export() } }
                        .disabled(isExporting || (songURL == nil && !muteOriginal && overlayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .fileImporter(isPresented: $showingAudioPicker, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
                do {
                    guard let picked = try result.get().first else { return }
                    let access = picked.startAccessingSecurityScopedResource()
                    defer { if access { picked.stopAccessingSecurityScopedResource() } }
                    let ext = picked.pathExtension.isEmpty ? "m4a" : picked.pathExtension
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent("naise-song-\(UUID().uuidString).\(ext)")
                    try FileManager.default.copyItem(at: picked, to: destination)
                    songURL = destination
                    songName = picked.lastPathComponent
                } catch { errorMessage = error.localizedDescription }
            }
            .alert("Editor", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    @MainActor
    private func export() async {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            errorMessage = "Enhanced source video could not be found."
            return
        }
        isExporting = true
        progress = 0.05
        defer { isExporting = false }
        do {
            let result = try await NaiseLocalVideoExporter.export(
                sourceURL: sourceURL,
                songURL: songURL,
                muteOriginal: muteOriginal,
                songVolume: Float(songVolume),
                fadeInDuration: fadeInDuration,
                fadeOutDuration: fadeOutDuration,
                text: overlayText
            ) { value in
                Task { @MainActor in progress = value }
            }
            exportedURL = result
            progress = 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func saveToPhotos(_ url: URL) async {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        } catch { errorMessage = "Could not save video to Photos: \(error.localizedDescription)" }
    }
}

private enum NaiseLocalVideoExporter {
    static func export(sourceURL: URL, songURL: URL?, muteOriginal: Bool, songVolume: Float,
                       fadeInDuration: Double, fadeOutDuration: Double, text: String,
                       progress: @escaping (Double) -> Void) async throws -> URL {
        let source = AVURLAsset(url: sourceURL)
        guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "NaiseLocalEditor", code: 702, userInfo: [NSLocalizedDescriptionKey: "The Enhanced video has no video track."])
        }
        let sourceDescriptions = try await sourceVideo.load(.formatDescriptions)
        let sourceColorEvidence = sourceDescriptions.map { NaiseLocalOutput.ColorEvidence($0) }

        let duration = try await source.load(.duration)
        let naturalSize = try await sourceVideo.load(.naturalSize)
        let preferredTransform = try await sourceVideo.load(.preferredTransform)
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let renderSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        guard renderSize.width > 0, renderSize.height > 0 else {
            throw NSError(domain: "NaiseLocalEditor", code: 703, userInfo: [NSLocalizedDescriptionKey: "Invalid video dimensions."])
        }

        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "NaiseLocalEditor", code: 704, userInfo: [NSLocalizedDescriptionKey: "Could not create output video track."])
        }
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sourceVideo, at: .zero)

        let audioMix = AVMutableAudioMix()
        var audioParameters: [AVMutableAudioMixInputParameters] = []
        if let originalAudio = try await source.loadTracks(withMediaType: .audio).first,
           let destinationAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let originalAudioRange = try await originalAudio.load(.timeRange)
            let originalInsertDuration = CMTimeMinimum(duration, originalAudioRange.duration)
            if originalInsertDuration > .zero {
                try destinationAudio.insertTimeRange(CMTimeRange(start: originalAudioRange.start, duration: originalInsertDuration), of: originalAudio, at: .zero)
            }
            let parameters = AVMutableAudioMixInputParameters(track: destinationAudio)
            parameters.setVolume(muteOriginal ? 0 : 1, at: .zero)
            audioParameters.append(parameters)
        }
        if let songURL {
            let songAsset = AVURLAsset(url: songURL)
            guard let songTrack = try await songAsset.loadTracks(withMediaType: .audio).first,
                  let destinationSong = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw NSError(domain: "NaiseLocalEditor", code: 705, userInfo: [NSLocalizedDescriptionKey: "The selected file does not contain a usable audio track."])
            }
            let songDuration = try await songAsset.load(.duration)
            let insertDuration = CMTimeMinimum(duration, songDuration)
            try destinationSong.insertTimeRange(CMTimeRange(start: .zero, duration: insertDuration), of: songTrack, at: .zero)
            let parameters = AVMutableAudioMixInputParameters(track: destinationSong)
            let clampedVolume = max(0, min(1, songVolume))
            let songSeconds = CMTimeGetSeconds(insertDuration)
            let safeSongSeconds = songSeconds.isFinite ? max(0, songSeconds) : 0
            let maxNonOverlappingFade = safeSongSeconds / 2
            let fadeIn = min(max(0, fadeInDuration), maxNonOverlappingFade)
            let fadeOut = min(max(0, fadeOutDuration), maxNonOverlappingFade)
            if fadeIn > 0 {
                parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: clampedVolume,
                    timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: fadeIn, preferredTimescale: 600)))
            } else {
                parameters.setVolume(clampedVolume, at: .zero)
            }
            if fadeOut > 0, safeSongSeconds > fadeOut {
                let fadeStart = CMTime(seconds: safeSongSeconds - fadeOut, preferredTimescale: 600)
                parameters.setVolumeRamp(fromStartVolume: clampedVolume, toEndVolume: 0,
                    timeRange: CMTimeRange(start: fadeStart, duration: CMTime(seconds: fadeOut, preferredTimescale: 600)))
            }
            audioParameters.append(parameters)
        }
        audioMix.inputParameters = audioParameters

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        let normalizedTransform = preferredTransform.concatenating(CGAffineTransform(translationX: -transformed.minX, y: -transformed.minY))
        layerInstruction.setTransform(normalizedTransform, at: .zero)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        let frameRate = try await sourceVideo.load(.nominalFrameRate)
        let exportFPS = frameRate > 0 ? max(1, Int32(frameRate.rounded())) : 60
        videoComposition.frameDuration = CMTime(value: 1, timescale: exportFPS)
        videoComposition.instructions = [instruction]
        // Preserve the source color metadata. Never label SDR or unknown footage as HLG.
        // Only propagate a value when every source format description agrees.
        let primariesValues = Set(sourceColorEvidence.compactMap(\.primaries))
        let transferValues = Set(sourceColorEvidence.compactMap(\.transfer))
        let matrixValues = Set(sourceColorEvidence.compactMap(\.matrix))
        videoComposition.colorPrimaries =
            !sourceColorEvidence.isEmpty && sourceColorEvidence.allSatisfy { $0.primaries != nil } && primariesValues.count == 1
            ? primariesValues.first : nil
        videoComposition.colorTransferFunction =
            !sourceColorEvidence.isEmpty && sourceColorEvidence.allSatisfy { $0.transfer != nil } && transferValues.count == 1
            ? transferValues.first : nil
        videoComposition.colorYCbCrMatrix =
            !sourceColorEvidence.isEmpty && sourceColorEvidence.allSatisfy { $0.matrix != nil } && matrixValues.count == 1
            ? matrixValues.first : nil

        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanText.isEmpty {
            let parent = CALayer()
            let videoLayer = CALayer()
            parent.frame = CGRect(origin: .zero, size: renderSize)
            videoLayer.frame = parent.frame
            parent.addSublayer(videoLayer)
            let textLayer = CATextLayer()
            textLayer.string = cleanText
            textLayer.alignmentMode = .center
            textLayer.foregroundColor = UIColor.white.cgColor
            textLayer.backgroundColor = UIColor.black.withAlphaComponent(0.42).cgColor
            textLayer.cornerRadius = 10
            textLayer.font = UIFont.boldSystemFont(ofSize: max(24, renderSize.width * 0.055))
            textLayer.fontSize = max(24, renderSize.width * 0.055)
            textLayer.contentsScale = UIScreen.main.scale
            textLayer.frame = CGRect(x: renderSize.width * 0.06, y: renderSize.height * 0.08,
                                     width: renderSize.width * 0.88, height: max(54, renderSize.height * 0.12))
            textLayer.isWrapped = true
            parent.addSublayer(textLayer)
            videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parent)
        }

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw NSError(domain: "NaiseLocalEditor", code: 706, userInfo: [NSLocalizedDescriptionKey: "This device cannot create an HEVC HDR export for the editor."])
        }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("naise-edited-\(UUID().uuidString).mov")
        exporter.outputURL = outputURL
        exporter.outputFileType = .mov
        exporter.videoComposition = videoComposition
        exporter.audioMix = audioMix
        exporter.shouldOptimizeForNetworkUse = true
        progress(0.2)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed: continuation.resume()
                case .failed, .cancelled: continuation.resume(throwing: exporter.error ?? NSError(domain: "NaiseLocalEditor", code: 707, userInfo: [NSLocalizedDescriptionKey: "Video export failed."]))
                default: continuation.resume(throwing: NSError(domain: "NaiseLocalEditor", code: 708, userInfo: [NSLocalizedDescriptionKey: "Video export ended unexpectedly."]))
                }
            }
        }
        progress(0.85)
        let resultAsset = AVURLAsset(url: outputURL)
        guard let resultVideo = try await resultAsset.loadTracks(withMediaType: .video).first else {
            try? FileManager.default.removeItem(at: outputURL)
            throw NSError(domain: "NaiseLocalEditor", code: 709, userInfo: [NSLocalizedDescriptionKey: "Exported file has no video track."])
        }
        progress(1)
        return outputURL
    }

}
