import Foundation
import UIKit

/// OS-managed downloads for the current in-memory export only. No saved jobs,
/// API keys, or reconnection data are persisted. An orphaned transfer is discarded.
final class NaiseBackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let identifier = "com.naiseplus.active-export-download.v1"
    static let shared = NaiseBackgroundDownloads()

    private struct Pending {
        let continuation: CheckedContinuation<URL, Error>
        let expectedURL: URL
        var result: Result<URL, Error>?
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var eventsCompletion: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        config.urlCache = nil
        config.httpCookieStorage = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    private final class CancellationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDownloadTask?
        private var cancelled = false

        func start(_ task: URLSessionDownloadTask) {
            lock.lock()
            self.task = task
            task.resume()
            if cancelled { task.cancel() }
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            task?.cancel()
            lock.unlock()
        }
    }

    @MainActor
    func download(_ request: URLRequest) async throws -> URL {
        try Task.checkCancellation()
        guard let expectedURL = request.url, expectedURL.scheme == "https",
              request.value(forHTTPHeaderField: "X-API-Key") == nil,
              request.value(forHTTPHeaderField: "Authorization") != nil else {
            throw NSError(domain: "Naise+", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Invalid background download credentials."
            ])
        }
        let gate = CancellationGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                lock.lock()
                pending[task.taskIdentifier] = Pending(continuation: continuation, expectedURL: expectedURL, result: nil)
                lock.unlock()
                gate.start(task)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    /// iOS may relaunch the process to deliver outstanding session events.
    /// We receive and release them, but deliberately do not restore previous jobs.
    @MainActor
    func attachCompletion(_ completion: @escaping () -> Void) {
        lock.lock()
        eventsCompletion = completion
        lock.unlock()
        _ = session
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = pending[downloadTask.taskIdentifier] else { return }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            // Resumed HTTP transfers may finish with 206. Accept only if the
            // OS-delivered file contains the entire resource, not just a range.
            let isCompleteRange: Bool = {
                guard response.statusCode == 206,
                      let value = response.value(forHTTPHeaderField: "Content-Range"),
                      let total = Int64(value.split(separator: "/").last ?? ""),
                      let attributes = try? FileManager.default.attributesOfItem(atPath: location.path),
                      let size = attributes[.size] as? NSNumber else { return false }
                return total > 0 && size.int64Value == total
            }()
            guard response.statusCode == 200 || isCompleteRange else {
                throw NSError(domain: "Naise+", code: response.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Download server returned \(response.statusCode)."
                ])
            }
            // Background URLSession can follow redirects. Use only a scoped
            // expiring download ticket, and reject content from any other URL.
            guard response.url == entry.expectedURL else { throw URLError(.redirectToNonExistentLocation) }
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("NaiseBG-\(UUID().uuidString).mp4")
            try FileManager.default.moveItem(at: location, to: destination)
            entry.result = .success(destination)
        } catch {
            entry.result = .failure(error)
        }
        pending[downloadTask.taskIdentifier] = entry
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = pending.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry else { return }
        if let error {
            if case .success(let url)? = entry.result { try? FileManager.default.removeItem(at: url) }
            entry.continuation.resume(throwing: error)
        } else if let result = entry.result {
            entry.continuation.resume(with: result)
        } else {
            entry.continuation.resume(throwing: URLError(.badServerResponse))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let completion = eventsCompletion
        eventsCompletion = nil
        lock.unlock()
        if let completion { DispatchQueue.main.async { completion() } }
    }
}

/// A short, system-limited grace period to finish any in-flight request.
/// Expiry ends the grace period; it must NOT cancel the backend job.
@MainActor
final class NaiseProcessingGrace {
    static let shared = NaiseProcessingGrace()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Naise active export") {
            Task { @MainActor in self.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let current = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}
