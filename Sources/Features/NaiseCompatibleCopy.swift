import AVFoundation
import CoreMedia

/// Makes a temporary smaller copy for platforms documented at 1080p. The master file is only
/// read: it is never changed, moved or deleted, and the length is never trimmed.
enum NaiseCompatibleCopy {
    /// Fits the short side and keeps the shape. Encoders need even sizes. Nil means no copy is needed.
    static func size(width: Int, height: Int, maxShortSide: Int) -> CGSize? {
        let short = min(width, height)
        guard short > maxShortSide, maxShortSide >= 2 else { return nil }
        let scale = Double(maxShortSide) / Double(short)
        func even(_ value: Int) -> Double { max(2, (Double(value) * scale / 2).rounded() * 2) }
        return CGSize(width: even(width), height: even(height))
    }

    /// Keeps the codec family, frame rate, audio and color tags (including HLG) of the source.
    static func make(from source: URL, frameRate: Double, maxShortSide: Int, maxBytes: Int64) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw failure("The video track could not be read.")
        }
        let (natural, transform, range, formats) = try await track.load(
            .naturalSize, .preferredTransform, .timeRange, .formatDescriptions)
        let duration = try await asset.load(.duration)
        let bounds = CGRect(origin: .zero, size: natural).applying(transform).standardized
        guard let target = size(width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()),
                                maxShortSide: maxShortSide),
              frameRate.isFinite, frameRate >= 1 else {
            throw failure("A compatible copy could not be prepared.")
        }

        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform
            .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTimeMaximum(duration, range.end))
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = target
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(frameRate.rounded()))
        composition.instructions = [instruction]
        if let color = formats.first.map({ NaiseLocalOutput.ColorEvidence($0) }) {
            composition.colorPrimaries = color.primaries
            composition.colorTransferFunction = color.transfer
            composition.colorYCbCrMatrix = color.matrix
        }

        let isH264 = formats.first.map { CMFormatDescriptionGetMediaSubType($0) } == kCMVideoCodecType_H264
        let preset = isH264 ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: preset),
              session.supportedFileTypes.contains(.mp4) else {
            throw failure("This iPhone cannot prepare a compatible copy.")
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("naise-share-\(UUID().uuidString).mp4")
        session.videoComposition = composition
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.fileLengthLimit = maxBytes
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: output) } }
        await withTaskCancellationHandler {
            await session.export()
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw session.error ?? failure("The compatible copy could not be created.")
        }
        // The size limit can end an export early. Never share a shortened video.
        let copied = try await AVURLAsset(url: output).load(.duration).seconds
        guard copied.isFinite, abs(copied - duration.seconds) <= 0.1 else {
            throw failure("The full video does not fit this platform's size limit.")
        }
        finished = true
        return output
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "Naise+", code: 422, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
