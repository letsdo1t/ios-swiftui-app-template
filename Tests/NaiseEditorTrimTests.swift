import XCTest
import AVFoundation
@testable import NaisePlus

final class NaiseEditorTrimTests: XCTestCase {
    private let full = CMTimeRange(start: CMTime(seconds: 2, preferredTimescale: 600),
                                   duration: CMTime(seconds: 10, preferredTimescale: 600))

    func testUnchangedPreservesSourceRange() throws {
        let result = try NaiseEditorTrim().range(in: full, frameRate: 60)
        XCTAssertEqual(result.start.seconds, 2, accuracy: 0.0001)
        XCTAssertEqual(result.duration.seconds, 10, accuracy: 0.0001)
    }

    func testTrimUsesSourceTrackOffset() throws {
        let result = try NaiseEditorTrim(start: 1.5, end: 4.0).range(in: full, frameRate: 60)
        XCTAssertEqual(result.start.seconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(result.duration.seconds, 2.5, accuracy: 0.0001)
    }

    func testTrimIsBounded() throws {
        let result = try NaiseEditorTrim(start: -2, end: 99).range(in: full, frameRate: 30)
        XCTAssertEqual(result.start.seconds, 2, accuracy: 0.001)
        XCTAssertEqual(result.duration.seconds, 10, accuracy: 0.001)
    }

    func testInvalidTrimRejected() {
        XCTAssertThrowsError(try NaiseEditorTrim(start: .nan, end: 5).range(in: full, frameRate: 60))
    }

    func testLocalLibraryToolsAreSixDistinctItems() {
        XCTAssertEqual(NaiseEditorTool.editingTools.map(\.rawValue), ["Text", "Song", "Cut", "Time", "Date", "Location"])
    }
}

final class NaiseSongLibraryTests: XCTestCase {
    @MainActor func testExplicitSavedFilePersistsAndCanBeRemoved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: input)
        }
        // Storage-only fixture; validation of actual audio is performed before import.
        try Data([1, 2, 3]).write(to: input)
        let library = NaiseSongLibrary(directory: directory)
        let song = try library.add(temporaryURL: input, title: "Local test", artist: "", duration: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: input.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.url(for: song).path))
        try library.toggleFavorite(song)
        let reopened = NaiseSongLibrary(directory: directory)
        XCTAssertEqual(reopened.songs.first?.title, "Local test")
        XCTAssertEqual(reopened.songs.first?.favorite, true)
        try reopened.remove(song)
        XCTAssertTrue(NaiseSongLibrary(directory: directory).songs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.url(for: song).path))
    }
}
