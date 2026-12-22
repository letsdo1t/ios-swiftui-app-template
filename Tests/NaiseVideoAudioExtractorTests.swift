import XCTest
import AVFoundation
@testable import NaisePlus

final class NaiseVideoAudioExtractorTests: XCTestCase {
    // Self-generated 32x32 blue video and 523 Hz test tone. No user media.
    private static let toneVideo = """
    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
    USUSUSUSUSVFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFwAAAAlMGBf//T9xF
    6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjQgcjMxMDggMzFlMTlmOSAtIEguMjY0L01QRUct
    NCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjMgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9y
    Zy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0xIGRlYmxvY2s9MDowOjAgYW5hbHlz
    ZT0wOjAgbWU9ZGlhIHN1Ym1lPTAgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MCBt
    ZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlzPTAgOHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9
    MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9MCB0aHJlYWRzPTEgbG9va2FoZWFk
    X3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAg
    Ymx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0wIHdlaWdodHA9MCBr
    ZXlpbnQ9MjUwIGtleWludF9taW49OCBzY2VuZWN1dD0wIGludHJhX3JlZnJlc2g9MCByYz1jcmYg
    bWJ0cmVlPTAgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlw
    X3JhdGlvPTEuNDAgYXE9MACAAAAAFWWIhDoRigACMXHAAEPKOAAIBcnXXgEEmtqZca6LQdpE2Wg8
    3E6f/3v/W9caviO3T5//vf+36mr4Xev4//sf+f6lzpen5//vf/jcTWr0gfs8Ru7txRRRRRRrNuWv
    6Ab8og/2Fv0t+nLjsHYuS7JeqXJaBgYXZs0bNjZbZE2RjZeN1yzCcC1hsmgve0J6kjnyiRfKuVHJ
    OQZLcdp5Wb7+V8GR2nv379+/eb77772/fv3l2+pbAb8DFdVffVTfVTdSGm5omfiY0qlVJRRamJEg
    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
    """
    private static let silentVideo = """
    AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAApNtZGF0AAACUwYF//9P
    3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBF
    Ry00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4u
    b3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTAgcmVmPTEgZGVibG9jaz0wOjA6MCBhbmFs
    eXNlPTA6MCBtZT1kaWEgc3VibWU9MCBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0w
    IG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MCA4eDhkY3Q9MCBjcW09MCBkZWFkem9u
    ZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0wIHRocmVhZHM9MSBsb29rYWhl
    YWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBkZWNpbWF0ZT0xIGludGVybGFjZWQ9
    MCBibHVyYXlfY29tcGF0PTAgY29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTAgd2VpZ2h0cD0w
    IGtleWludD0yNTAga2V5aW50X21pbj04IHNjZW5lY3V0PTAgaW50cmFfcmVmcmVzaD0wIHJjPWNy
    ZiBtYnRyZWU9MCBjcmY9MjMuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQg
    aXBfcmF0aW89MS40MCBhcT0wAIAAAAAVZYiEOhGKAAIxccAAQ8o4AAgFyddeAAAABUGaIDaLAAAA
    BUGaQDqLAAAABUGaYDqLAAADMW1vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAAAA+gAAAH0AAEAAAEA
    AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAA
    AAAAAAAAAAAAAAAAAAAAAAIAAAJcdHJhawAAAFx0a2hkAAAAAwAAAAAAAAAAAAAAAQAAAAAAAAH0
    AAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAgAAAA
    IAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAAB9AAAAAAAAQAAAAAB1G1kaWEAAAAgbWRoZAAA
    AAAAAAAAAAAAAAAAQAAAACAAVcQAAAAAAC1oZGxyAAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAVmlk
    ZW9IYW5kbGVyAAAAAX9taW5mAAAAFHZtaGQAAAABAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAA
    AAAAAAEAAAAMdXJsIAAAAAEAAAE/c3RibAAAALdzdHNkAAAAAAAAAAEAAACnYXZjMQAAAAAAAAAB
    AAAAAAAAAAAAAAAAAAAAAAAgACAASAAAAEgAAAAAAAAAARVMYXZjNjEuMTkuMTAxIGxpYngyNjQA
    AAAAAAAAAAAAABj//wAAAC1hdmNDAULACv/hABZnQsAK2iWwEQAAAwABAAADABCPEiagAQAEaM4P
    yAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAACiwAAAosAAAABhzdHRzAAAAAAAAAAEAAAAE
    AAAIAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAEAAAAAQAAACRz
    dHN6AAAAAAAAAAAAAAAEAAACcAAAAAkAAAAJAAAACQAAABRzdGNvAAAAAAAAAAEAAAAwAAAAYXVk
    dGEAAABZbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAA
    ACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2MS43LjEwMw==
    """

    private func fixture(_ base64: String, at url: URL) throws -> Data {
        let data = try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        try data.write(to: url)
        return data
    }

    @MainActor func testExtractsAudioWithoutVideoAndPreservesSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        let output = directory.appendingPathComponent("song.m4a")
        let bytes = try fixture(Self.toneVideo, at: source)
        let sourceAsset = AVURLAsset(url: source)
        let sourceVideoTracks = try await sourceAsset.loadTracks(withMediaType: .video)
        XCTAssertEqual(sourceVideoTracks.count, 1)

        let duration = try await NaiseVideoAudioExtractor.extract(from: source, to: output)
        let extracted = AVURLAsset(url: output)
        let videoTracks = try await extracted.loadTracks(withMediaType: .video)
        let audioTracks = try await extracted.loadTracks(withMediaType: .audio)
        XCTAssertTrue(videoTracks.isEmpty)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertEqual(duration, 0.5, accuracy: 0.15)
        XCTAssertEqual(try Data(contentsOf: source), bytes)

        let audio = try AVAudioFile(forReading: output)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
        try audio.read(into: buffer)
        XCTAssertGreaterThan(buffer.frameLength, 0)
        let samples = try XCTUnwrap(buffer.floatChannelData)
        let peak = (0..<Int(buffer.frameLength)).map { abs(samples[0][$0]) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.005, "Extracted audio must contain the tone, not silence.")
    }

    @MainActor func testSilentVideoIsRejectedWithoutOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("silent.mp4")
        let output = directory.appendingPathComponent("song.m4a")
        let bytes = try fixture(Self.silentVideo, at: source)
        do {
            _ = try await NaiseVideoAudioExtractor.extract(from: source, to: output)
            XCTFail("Silent videos cannot be imported as music.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no audio track"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor func testExistingAudioOutputIsNotOverwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        let output = directory.appendingPathComponent("song.m4a")
        _ = try fixture(Self.toneVideo, at: source)
        let sentinel = Data([1, 2, 3])
        try sentinel.write(to: output)
        do {
            _ = try await NaiseVideoAudioExtractor.extract(from: source, to: output)
            XCTFail("Existing output must not be overwritten.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("new temporary audio output"))
        }
        XCTAssertEqual(try Data(contentsOf: output), sentinel)
    }
}
