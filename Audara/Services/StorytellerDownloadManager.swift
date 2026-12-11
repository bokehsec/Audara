//
//  StorytellerDownloadManager.swift
//  Audara
//
//  ST-04: background downloads of Storyteller audiobook packages. Downloads continue while
//  the app is in the background (background URLSession), respect the Wi-Fi/cellular choice
//  made by the caller (decision D5), and hand the finished file to a per-job staging path.
//  A download interrupted by termination is not resumed across launches in this milestone:
//  the import job is marked failed at next launch and can be retried.
//

import Foundation
import os

enum StorytellerDownloadError: Error, Equatable {
    case http(Int)
    case cancelled
    case transport(URLError.Code)
    case missingFile
}

struct StorytellerDownloadedFile {
    let url: URL
    /// Original server filename, used for Storyteller position locators.
    let remoteFilename: String?
    let mimeType: String?
}

/// Download seam so the import pipeline can be tested without a network.
protocol StorytellerPackageDownloading: AnyObject {
    func download(
        _ request: URLRequest,
        jobID: String,
        to destination: URL,
        allowsCellular: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> StorytellerDownloadedFile
}

final class StorytellerDownloadManager: NSObject, URLSessionDownloadDelegate, StorytellerPackageDownloading, @unchecked Sendable {
    static let shared = StorytellerDownloadManager()
    static let sessionIdentifier = "com.audara.storyteller.downloads"

    /// Set by the app delegate when the system relaunches the app for session events.
    var backgroundCompletionHandler: (() -> Void)?

    private let logger = Logger(subsystem: "com.audara.app", category: "storyteller-download")
    private let lock = NSLock()
    private var continuations: [String: CheckedContinuation<StorytellerDownloadedFile, Error>] = [:]
    private var destinations: [String: URL] = [:]
    private var progressHandlers: [String: @Sendable (Int64, Int64) -> Void] = [:]
    private var tasks: [String: URLSessionDownloadTask] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Recreates the session at launch so completion events for downloads that finished
    /// while the app was not running are delivered (and their staging files discarded).
    func activate() { _ = session }

    /// Downloads `request` to `destination`. `jobID` identifies the download for cancellation.
    func download(
        _ request: URLRequest,
        jobID: String,
        to destination: URL,
        allowsCellular: Bool,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> StorytellerDownloadedFile {
        var request = request
        request.allowsCellularAccess = allowsCellular
        // A Wi-Fi connection can be marked "expensive" (for example a hotspot).
        // The user's setting governs cellular access, not all expensive networks.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                task.taskDescription = jobID
                lock.lock()
                continuations[jobID] = continuation
                destinations[jobID] = destination
                progressHandlers[jobID] = progress
                tasks[jobID] = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel(jobID: jobID)
        }
    }

    func cancel(jobID: String) {
        lock.lock()
        let task = tasks[jobID]
        lock.unlock()
        task?.cancel()
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let jobID = downloadTask.taskDescription else { return }
        lock.lock()
        let handler = progressHandlers[jobID]
        lock.unlock()
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let jobID = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let response = downloadTask.response
        lock.lock()
        let destination = destinations[jobID]
        let continuation = continuations.removeValue(forKey: jobID)
        cleanUp(jobID)
        lock.unlock()

        guard let continuation else {
            // Finished after a relaunch with nobody waiting; the job was already failed.
            try? FileManager.default.removeItem(at: location)
            return
        }
        guard (200..<300).contains(status) else {
            continuation.resume(throwing: StorytellerDownloadError.http(status))
            return
        }
        guard let destination else {
            continuation.resume(throwing: StorytellerDownloadError.missingFile)
            return
        }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            let remoteFilename = response?.suggestedFilename
            let extensionName = (remoteFilename as NSString?)?.pathExtension.lowercased() ?? ""
            let fileURL = extensionName.isEmpty ? destination : destination.deletingPathExtension().appendingPathExtension(extensionName)
            try? FileManager.default.removeItem(at: fileURL)
            try FileManager.default.moveItem(at: location, to: fileURL)
            continuation.resume(returning: StorytellerDownloadedFile(
                url: fileURL, remoteFilename: remoteFilename, mimeType: response?.mimeType))
        } catch {
            continuation.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let jobID = task.taskDescription else { return }
        lock.lock()
        let continuation = continuations.removeValue(forKey: jobID)
        cleanUp(jobID)
        lock.unlock()
        let urlError = error as? URLError
        if urlError?.code == .cancelled {
            continuation?.resume(throwing: StorytellerDownloadError.cancelled)
        } else {
            logger.error("Storyteller download failed: \(error.localizedDescription, privacy: .public)")
            continuation?.resume(throwing: StorytellerDownloadError.transport(urlError?.code ?? .unknown))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }

    private func cleanUp(_ jobID: String) {
        destinations[jobID] = nil
        progressHandlers[jobID] = nil
        tasks[jobID] = nil
    }
}
