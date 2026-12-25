import SwiftUI
import AVFoundation

/// Explicitly imported user files only. These are saved library items, not
/// temporary editor cache. No external streaming, remote downloads or credentials.
struct NaiseSavedSong: Codable, Identifiable, Equatable {
    let id: UUID
    let filename: String
    let title: String
    let artist: String
    let duration: Double
    let added: Date
    var lastUsed: Date
    var favorite: Bool
}

@MainActor final class NaiseSongLibrary: ObservableObject {
    @Published private(set) var songs: [NaiseSavedSong] = []
    private let directory: URL
    private var index: URL { directory.appendingPathComponent("index.json") }

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NaiseSongLibrary", isDirectory: true)) {
        self.directory = directory
        if let data = try? Data(contentsOf: index),
           let decoded = try? JSONDecoder().decode([NaiseSavedSong].self, from: data) {
            songs = decoded.filter { item in
                item.duration.isFinite && item.duration > 0 &&
                item.filename == URL(fileURLWithPath: item.filename).lastPathComponent &&
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(item.filename).path)
            }
        }
    }

    func url(for song: NaiseSavedSong) -> URL { directory.appendingPathComponent(song.filename) }

    /// Owns the already-inspected local temporary file after the move succeeds.
    func add(temporaryURL: URL, title: String, artist: String, duration: Double) throws -> NaiseSavedSong {
        guard duration.isFinite, duration > 0 else { throw libraryError("Invalid song duration.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let ext = temporaryURL.pathExtension.isEmpty ? "m4a" : temporaryURL.pathExtension
        let filename = id.uuidString + "." + ext
        let destination = directory.appendingPathComponent(filename)
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        let now = Date()
        let entry = NaiseSavedSong(id: id, filename: filename, title: title, artist: artist,
                                  duration: duration, added: now, lastUsed: now, favorite: false)
        var updated = songs
        updated.append(entry)
        do { try write(updated) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
        return entry
    }

    func markUsed(_ song: NaiseSavedSong) throws {
        var updated = songs
        guard let i = updated.firstIndex(where: { $0.id == song.id }) else { throw libraryError("Song not found.") }
        updated[i].lastUsed = Date()
        try write(updated)
    }

    func toggleFavorite(_ song: NaiseSavedSong) throws {
        var updated = songs
        guard let i = updated.firstIndex(where: { $0.id == song.id }) else { return }
        updated[i].favorite.toggle()
        try write(updated)
    }

    func remove(_ song: NaiseSavedSong) throws {
        guard songs.contains(where: { $0.id == song.id }) else { return }
        let updated = songs.filter { $0.id != song.id }
        try write(updated)
        // Index removal happens first so a failed file deletion cannot corrupt it.
        let path = url(for: song)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    private func write(_ items: [NaiseSavedSong]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(items)
        try data.write(to: index, options: .atomic)
        songs = items
    }

    private func libraryError(_ message: String) -> NSError {
        NSError(domain: "NaiseSongLibrary", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
