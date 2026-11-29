#if os(iOS)
import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

private struct DownloadSpeedTelemetry {
    var lastBytes: Int64
    var lastDate: Date
    var startedBytes: Int64
    var startedAt: Date
    var smoothedSpeed: Double
    var lastPositiveAt: Date
}

/// Owns a system-managed background URLSession download queue.
///
/// The host app must forward
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
/// to `handleEventsForBackgroundURLSession(identifier:completionHandler:)`.
/// Keep the manager alive for the app lifetime and keep its identifier stable.
public final class BackgroundDownloadManager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultIdentifier = "com.ahmiidev.zelto.background-downloads"
    /// Keep two files active at once; additional items wait without losing saved progress.
    public static let maximumConcurrentDownloads = 2

    private let store: DownloadStore
    private let identifier: String
    private let lock = NSLock()
    private var session: URLSession!
    private var parallelDownloads: BackgroundParallelDownloadCoordinator!
    private var backgroundEventsCompletion: (() -> Void)?
    private var fileMoveResults: [UUID: Bool] = [:]
    private var fileResponseResults: [UUID: (statusCode: Int, expectedBytes: Int64?)] = [:]
    private var pausingTaskIDs: Set<UUID> = []
    private var deletingTaskIDs: Set<UUID> = []
    private var downloadOffsets: [UUID: Int64] = [:]
    private var lastProgressPersistAt: [UUID: Date] = [:]
    private var lastLiveActivityUpdates: [UUID: Date] = [:]
    private var speedTelemetry: [UUID: DownloadSpeedTelemetry] = [:]
    private var startingTaskIDs: Set<UUID> = []
    private var isSchedulingQueuedDownloads = false
    private let updates = BackgroundStoreUpdateQueue()

    public init(store: DownloadStore, identifier: String = BackgroundDownloadManager.defaultIdentifier) {
        self.store = store
        self.identifier = identifier
        super.init()

        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.parallelDownloads = BackgroundParallelDownloadCoordinator(store: store) { [weak self] id in
            Task {
                guard let self, let latest = await store.task(id: id) else { return }
                self.recordParallelSpeedSample(id: id, bytesWritten: latest.bytesWritten)
                await self.syncLiveActivity(for: latest)
                if latest.status != .downloading { await self.startQueuedDownloads() }
            }
        }
    }

    /// Starts a queued/paused task using iOS-managed background downloading.
    /// Existing URLSession resume data is preferred when available.
    @discardableResult
    public func enqueue(id: UUID) async throws -> Int {
        let existingTasks = await allDownloadTasks()
        var runningSingleIDs: Set<UUID> = []
        for task in existingTasks {
            guard let taskID = Self.parseTaskDescription(task.taskDescription)?.id,
                  let saved = await store.task(id: taskID),
                  saved.status == .downloading else { continue }
            runningSingleIDs.insert(taskID)
        }
        let runningIDs = runningSingleIDs.union(await parallelDownloads.runningTaskIDs())

        guard let reservation = reserveSlot(for: id, runningIDs: runningIDs) else {
            try await moveTaskToQueue(id: id)
            return -1
        }
        if !reservation && !runningIDs.contains(id) && lock.withLock({ startingTaskIDs.contains(id) }) {
            return -1
        }
        defer {
            if reservation {
                lock.withLock { startingTaskIDs.remove(id) }
            }
        }

        // Reuse transfers already owned by the background daemon. This avoids
        // duplicate downloads when the app is opened before relaunch reconciliation.
        if let existing = existingTasks.first(where: {
            Self.parseTaskDescription($0.taskDescription)?.id == id
        }) {
            if let saved = await store.task(id: id),
               saved.status == .paused || saved.status == .queued {
                _ = try? await store.update(id: id) { value in
                    if value.status == .paused || value.status == .queued {
                        try value.start()
                    }
                }
            }
            if existing.state == .suspended { existing.resume() }
            if let latest = await store.task(id: id) {
                resetSpeedTelemetry(id: id, bytesWritten: latest.bytesWritten)
                await syncLiveActivity(for: latest, force: true)
            }
            return existing.taskIdentifier
        }

        guard let saved = await store.task(id: id) else { throw DownloadStoreError.taskNotFound }
        if saved.status == .failed {
            _ = try await store.update(id: id) { try $0.retry() }
        }
        let active = try await store.update(id: id) { try $0.start() }
        let telemetryStart = Date()
        lock.withLock {
            speedTelemetry[id] = DownloadSpeedTelemetry(
                lastBytes: active.bytesWritten,
                lastDate: telemetryStart,
                startedBytes: active.bytesWritten,
                startedAt: telemetryStart,
                smoothedSpeed: 0,
                lastPositiveAt: telemetryStart
            )
        }

        // The range coordinator probes and restores its manifest before starting
        // fresh network work. Ignore those reconciliation bytes during that phase.
        resetSpeedTelemetry(id: id, bytesWritten: active.bytesWritten, warmupDuration: 60)
        if let parallelTaskIdentifier = try await parallelDownloads.enqueue(task: active) {
            if let latest = await store.task(id: id) {
                resetSpeedTelemetry(id: id, bytesWritten: latest.bytesWritten)
                await syncLiveActivity(for: latest, force: true)
            }
            return parallelTaskIdentifier
        }

        let downloadTask: URLSessionDownloadTask
        var telemetryOffset = active.bytesWritten
        if let resumeData = active.resumeData, !resumeData.isEmpty {
            downloadTask = session.downloadTask(withResumeData: resumeData)
            lock.withLock { downloadOffsets[id] = active.bytesWritten }
        } else {
            let destination = URL(fileURLWithPath: active.destinationPath)
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            var offset = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let strongETag = active.etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
            let validator = strongETag ?? active.lastModified
            if offset > 0, validator == nil {
                // Never append an unverified partial file.
                try? FileManager.default.removeItem(at: destination)
                offset = 0
            }
            var request = URLRequest(url: active.sourceURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 60
            if offset > 0, let validator {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
            lock.withLock { downloadOffsets[id] = offset }
            telemetryOffset = offset
            downloadTask = session.downloadTask(with: request)
        }
        resetSpeedTelemetry(id: id, bytesWritten: telemetryOffset)
        let strongETag = active.etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let validatorKind: String? = telemetryOffset > 0
            ? (strongETag != nil ? "e" : (active.lastModified != nil ? "m" : nil))
            : nil
        downloadTask.taskDescription = Self.makeTaskDescription(
            id: id, destinationPath: active.destinationPath, validatorKind: validatorKind
        )
        downloadTask.resume()
        await syncLiveActivity(for: active, force: true)
        return downloadTask.taskIdentifier
    }

    /// Cancels an active transfer, removes its saved metadata, and deletes
    /// the destination file. Late URLSession callbacks are ignored for this ID.
    public func delete(id: UUID) async throws {
        guard let saved = await store.task(id: id) else { throw DownloadStoreError.taskNotFound }
        await parallelDownloads.delete(id: id)
        let tasks = await allDownloadTasks()
        if let active = tasks.first(where: { Self.parseTaskDescription($0.taskDescription)?.id == id }) {
            lock.withLock { deletingTaskIDs.insert(id) }
            active.cancel()
        }
        await syncLiveActivity(for: saved, statusOverride: "Removed", force: true)
        try await store.remove(id: id)
        if FileManager.default.fileExists(atPath: saved.destinationPath) {
            try FileManager.default.removeItem(atPath: saved.destinationPath)
        }
        await startQueuedDownloads()
    }

    /// Requests a cooperative pause. iOS may provide opaque resume data; if it
    /// does not, the next enqueue safely restarts using a fresh request.
    public func pause(id: UUID) async throws {
        if await parallelDownloads.hasActiveTask(id: id) {
            await parallelDownloads.pause(id: id)
            if let latest = await store.task(id: id) {
                await syncLiveActivity(for: latest, force: true)
            }
            await startQueuedDownloads()
            return
        }
        let tasks = await allDownloadTasks()
        guard let task = tasks.first(where: { Self.parseTaskDescription($0.taskDescription)?.id == id }) else {
            _ = try await store.update(id: id) { value in
                if value.status == .downloading { try value.pause() }
            }
            if let latest = await store.task(id: id) {
                await syncLiveActivity(for: latest, force: true)
            }
            await startQueuedDownloads()
            return
        }

        lock.withLock { pausingTaskIDs.insert(id) }
        await withCheckedContinuation { continuation in
            task.cancel { [weak self] resumeData in
                guard let self else { continuation.resume(); return }
                Task {
                    let response = task.response as? HTTPURLResponse
                    let requestedOffset = self.lock.withLock { self.downloadOffsets[id] ?? 0 }
                    let effectiveOffset = response?.statusCode == 200 ? 0 : requestedOffset
                    let received = max(0, task.countOfBytesReceived)
                    let resumableBytes = (resumeData?.isEmpty == false)
                        ? effectiveOffset + received
                        : 0
                    _ = try? await self.store.update(id: id) { value in
                        guard value.status == .downloading else { return }
                        if resumeData?.isEmpty == false {
                            value.bytesWritten = max(value.bytesWritten, resumableBytes)
                            if let etag = response?.value(forHTTPHeaderField: "ETag") { value.etag = etag }
                            if let modified = response?.value(forHTTPHeaderField: "Last-Modified") { value.lastModified = modified }
                            try value.pause(resumeData: resumeData)
                        } else {
                            // URLSession's temporary download file is not a durable
                            // destination. If it cannot produce resume data, do not
                            // persist transient network bytes as completed progress.
                            value.bytesWritten = 0
                            value.etag = nil
                            value.lastModified = nil
                            try value.pause()
                        }
                    }
                    if let latest = await self.store.task(id: id) {
                        await self.syncLiveActivity(for: latest, force: true)
                    }
                    self.lock.withLock {
                        self.pausingTaskIDs.remove(id)
                        self.downloadOffsets.removeValue(forKey: id)
                        self.lastProgressPersistAt.removeValue(forKey: id)
                    }
                    continuation.resume()
                }
            }
        }
        await startQueuedDownloads()
    }

    /// Call from the app delegate when iOS relaunches the app for background
    /// URLSession events. Retains the completion handler until delegate events
    /// and their durable metadata updates have finished.
    public func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == BackgroundParallelDownloadCoordinator.defaultIdentifier {
            parallelDownloads.handleEvents(identifier: identifier, completionHandler: completionHandler)
            return
        }
        guard identifier == self.identifier else {
            completionHandler()
            return
        }
        lock.lock()
        backgroundEventsCompletion = completionHandler
        lock.unlock()
    }

    /// Reconciles persisted in-flight tasks with tasks still owned by the
    /// background transfer daemon after an app relaunch.
    public func reconcileAfterRelaunch() async {
        // Restore the range-based session first. Its manifest is the durable
        // source of truth for completed segments and in-flight range tasks.
        await parallelDownloads.reconcileAfterRelaunch()

        let activeTasks = await allDownloadTasks()
        let activeIDs = Set(activeTasks.compactMap {
            Self.parseTaskDescription($0.taskDescription)?.id
        })

        for id in activeIDs {
            guard let latest = await store.task(id: id),
                  let active = activeTasks.first(where: {
                      Self.parseTaskDescription($0.taskDescription)?.id == id
                  }) else { continue }

            // A restored HTTP Range task already owns its partial response in
            // the background daemon. Rebuild its offset before progress callbacks.
            let requestedOffset: Int64 = {
                guard let raw = active.originalRequest?.value(forHTTPHeaderField: "Range"),
                      raw.lowercased().hasPrefix("bytes="),
                      let first = raw.dropFirst(6).split(separator: "-", maxSplits: 1).first,
                      let value = Int64(first) else { return 0 }
                return max(0, value)
            }()
            lock.withLock { downloadOffsets[id] = requestedOffset }

            // Do not turn a connectivity-suspended transfer into a user pause.
            // Only an explicitly persisted .paused state remains paused.
            let shouldResume = latest.status != .paused || active.state == .running
            if shouldResume {
                if latest.status == .paused {
                    _ = try? await store.update(id: id) { value in
                        if value.status == .paused { try value.start() }
                    }
                }
                if active.state == .suspended { active.resume() }
            } else if active.state == .running {
                active.suspend()
            }
            if let current = await store.task(id: id) {
                await syncLiveActivity(for: current, force: true)
            }
        }

        // A single-stream task no longer owned by URLSession cannot continue in
        // the daemon. Recover it as paused, preserving only bytes that are
        // actually on disk (or a valid opaque URLSession resume payload).
        let parallelIDs = await parallelDownloads.runningTaskIDs()
        for saved in await store.allTasks()
        where saved.status == .downloading &&
              !activeIDs.contains(saved.id) &&
              !parallelIDs.contains(saved.id) {
            let destination = URL(fileURLWithPath: saved.destinationPath)
            let diskSize = ((try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let hasResumeData = saved.resumeData?.isEmpty == false
            let hasValidator = saved.etag.map { !$0.hasPrefix("W/") } == true || saved.lastModified != nil
            let canKeepDiskBytes = diskSize > 0 &&
                (saved.expectedBytes.map { diskSize <= $0 } ?? true) && hasValidator

            if !hasResumeData && !canKeepDiskBytes && diskSize > 0 {
                try? FileManager.default.removeItem(at: destination)
            }
            _ = try? await store.update(id: saved.id) { value in
                guard value.status == .downloading else { return }
                if !hasResumeData {
                    if canKeepDiskBytes {
                        value.bytesWritten = diskSize
                    } else {
                        value.bytesWritten = 0
                        value.etag = nil
                        value.lastModified = nil
                        value.resumeData = nil
                    }
                }
                try value.pause(resumeData: hasResumeData ? saved.resumeData : nil)
            }
        }

        await startQueuedDownloads()
    }

    /// Returns true when a new slot was reserved, false when this ID is already running,
    /// and nil when the managed concurrency limit has been reached.
    private func reserveSlot(for id: UUID, runningIDs: Set<UUID>) -> Bool? {
        lock.withLock {
            if runningIDs.contains(id) { return false }
            if startingTaskIDs.contains(id) { return false }
            let occupied = runningIDs.union(startingTaskIDs)
            guard occupied.count < Self.maximumConcurrentDownloads else { return nil }
            startingTaskIDs.insert(id)
            return true
        }
    }

    private func moveTaskToQueue(id: UUID) async throws {
        _ = try await store.update(id: id) { value in
            switch value.status {
            case .paused:
                try value.queue()
            case .failed:
                try value.retry()
            case .downloading:
                try value.pause()
                try value.queue()
            case .queued, .completed:
                break
            }
        }
    }

    private func runningTaskIDs() async -> Set<UUID> {
        let singleTasks = await allDownloadTasks()
        var singleIDs: Set<UUID> = []
        for task in singleTasks {
            guard let id = Self.parseTaskDescription(task.taskDescription)?.id,
                  let saved = await store.task(id: id),
                  saved.status == .downloading else { continue }
            singleIDs.insert(id)
        }
        return singleIDs.union(await parallelDownloads.runningTaskIDs())
    }

    /// Starts queued downloads whenever an active item completes, pauses, or is deleted.
    private func startQueuedDownloads() async {
        let shouldStart = lock.withLock { () -> Bool in
            guard !isSchedulingQueuedDownloads else { return false }
            isSchedulingQueuedDownloads = true
            return true
        }
        guard shouldStart else { return }
        defer { lock.withLock { isSchedulingQueuedDownloads = false } }

        let queued = await store.allTasks().filter { $0.status == .queued }
        for item in queued {
            let running = await runningTaskIDs()
            let starting = lock.withLock { startingTaskIDs }
            if running.union(starting).count >= Self.maximumConcurrentDownloads { break }
            do {
                let identifier = try await enqueue(id: item.id)
                if identifier == -1 { break }
            } catch {
                let message = error.localizedDescription
                _ = try? await store.update(id: item.id) { value in
                    if value.status == .queued {
                        try value.markFailed(message: message)
                    }
                }
            }
        }
    }

    private func allDownloadTasks() async -> [URLSessionDownloadTask] {
        await withCheckedContinuation { continuation in
            session.getTasksWithCompletionHandler { _, _, downloads in
                continuation.resume(returning: downloads)
            }
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        guard let id = Self.parseTaskDescription(downloadTask.taskDescription)?.id else { return }
        if lock.withLock({ deletingTaskIDs.contains(id) }) { return }
        let responseStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let offset = lock.withLock { downloadOffsets[id] ?? 0 }
        let effectiveOffset = responseStatus == 200 ? 0 : offset
        let expected = totalBytesExpectedToWrite > 0
            ? (responseStatus == 206 ? (taskResponseTotal(downloadTask.response) ?? totalBytesExpectedToWrite + effectiveOffset) : totalBytesExpectedToWrite)
            : nil
        let currentBytes = effectiveOffset + totalBytesWritten
        let now = Date()
        lock.withLock {
            var sample = speedTelemetry[id] ?? DownloadSpeedTelemetry(
                lastBytes: currentBytes,
                lastDate: now,
                startedBytes: effectiveOffset,
                startedAt: now,
                smoothedSpeed: 0,
                lastPositiveAt: now
            )
            let elapsed = now.timeIntervalSince(sample.lastDate)
            if elapsed >= 0.25 {
                let delta = max(0, currentBytes - sample.lastBytes)
                let measured = Double(delta) / elapsed
                if measured > 0 {
                    sample.smoothedSpeed = sample.smoothedSpeed == 0
                        ? measured
                        : sample.smoothedSpeed * 0.65 + measured * 0.35
                    sample.lastPositiveAt = now
                } else if now.timeIntervalSince(sample.lastPositiveAt) >= 1.25 {
                    sample.smoothedSpeed = 0
                }
                sample.lastBytes = currentBytes
                sample.lastDate = now
            }
            speedTelemetry[id] = sample
        }
        // Avoid an atomic JSON write for every tiny URLSession callback. The
        // latest byte count is still persisted regularly, while completion and
        // recovery paths always perform their own durable writes.
        let shouldPersist = lock.withLock { () -> Bool in
            let previous = lastProgressPersistAt[id] ?? .distantPast
            guard now.timeIntervalSince(previous) >= 0.6 else { return false }
            lastProgressPersistAt[id] = now
            return true
        }
        guard shouldPersist else { return }
        updates.enqueue { [weak self, store] in
            _ = try? await store.update(id: id) { task in
                guard task.status == .downloading else { return }
                if responseStatus == 200 && task.bytesWritten > 0 {
                    task.bytesWritten = 0
                    task.etag = nil
                    task.lastModified = nil
                    task.resumeData = nil
                }
                try task.recordProgress(bytesWritten: max(task.bytesWritten, effectiveOffset + totalBytesWritten),
                                        expectedBytes: expected)
            }
            if let latest = await store.task(id: id) {
                await self?.syncLiveActivity(for: latest)
            }
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        // iOS requires the temporary download file to be moved before this
        // delegate callback returns. The destination is embedded in taskDescription
        // so this operation does not need an asynchronous store lookup.
        guard let metadata = Self.parseTaskDescription(downloadTask.taskDescription) else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            lock.withLock {
                fileMoveResults[metadata.id] = false
                fileResponseResults[metadata.id] = (statusCode: 0, expectedBytes: nil)
            }
            try? FileManager.default.removeItem(at: location)
            return
        }

        let statusCode = response.statusCode
        let responseExpectedBytes: Int64?
        if statusCode == 206,
           let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let total = Self.contentRangeTotal(contentRange) {
            responseExpectedBytes = total
        } else {
            responseExpectedBytes = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        }

        lock.lock()
        guard !deletingTaskIDs.contains(metadata.id) else {
            lock.unlock()
            try? FileManager.default.removeItem(at: location)
            return
        }
        fileResponseResults[metadata.id] = (statusCode: statusCode, expectedBytes: responseExpectedBytes)

        if statusCode == 206,
           let requestedValidator = downloadTask.originalRequest?.value(forHTTPHeaderField: "If-Range") {
            let matchesValidator = HTTPDownloadResponseValidator.matchesResumeValidator(
                expectedETag: metadata.validatorKind == "e" ? requestedValidator : nil,
                expectedLastModified: metadata.validatorKind == "m" ? requestedValidator : nil,
                etag: response.value(forHTTPHeaderField: "ETag"),
                lastModified: response.value(forHTTPHeaderField: "Last-Modified")
            )
            guard matchesValidator else {
                fileMoveResults[metadata.id] = false
                fileResponseResults[metadata.id] = (statusCode: 0, expectedBytes: responseExpectedBytes)
                lock.unlock()
                try? FileManager.default.removeItem(at: location)
                return
            }
        }

        // URLSessionDownloadTask can finish without a transport error even when
        // the server returned an HTTP error page (for example, a 9-byte 404).
        // Never move an error response into the user's Downloads folder.
        guard statusCode == 200 || statusCode == 206 else {
            fileMoveResults[metadata.id] = false
            lock.unlock()
            try? FileManager.default.removeItem(at: location)
            return
        }

        let destination = URL(fileURLWithPath: metadata.destinationPath)
        let moved: Bool
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if statusCode == 206 {
                let expectedStart = Self.contentRangeStart(response.value(forHTTPHeaderField: "Content-Range") ?? "")
                let existingSize = ((try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
                guard let expectedStart, expectedStart == existingSize else {
                    throw HTTPDownloadError.invalidContentRange
                }
                if !FileManager.default.fileExists(atPath: destination.path) {
                    _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
                }
                let output = try FileHandle(forWritingTo: destination)
                let input = try FileHandle(forReadingFrom: location)
                defer { try? output.close(); try? input.close() }
                try output.seekToEnd()
                while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try output.write(contentsOf: chunk)
                }
                try FileManager.default.removeItem(at: location)
            } else {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: location, to: destination)
            }
            moved = true
        } catch {
            moved = false
        }
        fileMoveResults[metadata.id] = moved
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           didCompleteWithError error: Error?) {
        guard let metadata = Self.parseTaskDescription(task.taskDescription) else { return }
        let id = metadata.id
        lock.lock()
        let wasPausing = pausingTaskIDs.contains(id)
        let wasDeleting = deletingTaskIDs.remove(id) != nil
        let fileMoved = fileMoveResults.removeValue(forKey: id) ?? false
        let responseResult = fileResponseResults.removeValue(forKey: id)
        let requestedOffset = downloadOffsets.removeValue(forKey: id) ?? 0
        lastProgressPersistAt.removeValue(forKey: id)
        lock.unlock()

        if wasDeleting || wasPausing { return }
        let responseStatus = (task.response as? HTTPURLResponse)?.statusCode
        let receivedBytes = max(0, task.countOfBytesReceived)
        updates.enqueue { [weak self, store] in
            _ = try? await store.update(id: id) { value in
                guard value.status == .downloading else { return }
                if let error {
                    let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                    if let resumeData, !resumeData.isEmpty {
                        let effectiveOffset = responseStatus == 200 ? 0 : requestedOffset
                        value.bytesWritten = max(value.bytesWritten, effectiveOffset + receivedBytes)
                        try value.pause(resumeData: resumeData)
                    } else {
                        // Without URLSession resume data, the daemon's temporary
                        // file is not a durable partial. Do not advertise bytes
                        // that cannot actually be resumed.
                        value.bytesWritten = 0
                        value.etag = nil
                        value.lastModified = nil
                        value.resumeData = nil
                        try value.pause()
                    }
                } else if let responseResult,
                          responseResult.statusCode != 200 && responseResult.statusCode != 206 {
                    try value.markFailed(message: responseResult.statusCode == 0
                        ? "The server returned an invalid HTTP response."
                        : "The server returned HTTP \(responseResult.statusCode), not a downloadable file.")
                    try? FileManager.default.removeItem(atPath: metadata.destinationPath)
                } else if fileMoved {
                    let attributes = try FileManager.default.attributesOfItem(atPath: metadata.destinationPath)
                    guard let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0 else {
                        try value.markFailed(message: "Downloaded file size could not be verified.")
                        try? FileManager.default.removeItem(atPath: metadata.destinationPath)
                        return
                    }
                    let expected = value.expectedBytes.flatMap { $0 > 0 ? $0 : nil }
                        ?? responseResult?.expectedBytes
                    if let message = HTTPDownloadResponseValidator.failureMessage(
                        statusCode: responseResult?.statusCode ?? 200,
                        expectedBytes: expected,
                        actualBytes: size,
                        fileURL: URL(fileURLWithPath: metadata.destinationPath)
                    ) {
                        try value.markFailed(message: message)
                        try? FileManager.default.removeItem(atPath: metadata.destinationPath)
                        return
                    }
                    try value.complete(actualBytes: size)
                } else {
                    try value.markFailed(message: "iOS background download completed but its temporary file could not be moved.")
                }
            }
            if let latest = await store.task(id: id) {
                await self?.syncLiveActivity(for: latest, force: true)
                if latest.status == .completed {
                    self?.postDownloadNotification(for: latest, completed: true)
                } else if latest.status == .failed {
                    self?.postDownloadNotification(for: latest, completed: false)
                }
            }
            await self?.startQueuedDownloads()
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        updates.enqueue { [weak self] in
            guard let self else { return }
            let completion = self.lock.withLock {
                let handler = self.backgroundEventsCompletion
                self.backgroundEventsCompletion = nil
                return handler
            }
            if let completion {
                DispatchQueue.main.async(execute: DispatchWorkItem(block: completion))
            }
        }
    }

    /// Starts a fresh measurement window at a known durable byte offset.
    /// Restored bytes are progress, not network throughput from this session.
    private func resetSpeedTelemetry(id: UUID, bytesWritten: Int64, warmupDuration: TimeInterval = 0) {
        let now = Date()
        lock.withLock {
            speedTelemetry[id] = DownloadSpeedTelemetry(
                lastBytes: bytesWritten,
                lastDate: now,
                startedBytes: bytesWritten,
                startedAt: now.addingTimeInterval(warmupDuration),
                smoothedSpeed: 0,
                lastPositiveAt: now
            )
        }
    }

    /// Parallel transfers report aggregate bytes through the coordinator's
    /// durable store updates. Feed those samples into the same smoothed
    /// telemetry used by single-stream downloads and Live Activity.
    private func recordParallelSpeedSample(id: UUID, bytesWritten: Int64) {
        let now = Date()
        lock.withLock {
            var sample = speedTelemetry[id] ?? DownloadSpeedTelemetry(
                lastBytes: bytesWritten,
                lastDate: now,
                startedBytes: bytesWritten,
                startedAt: now,
                smoothedSpeed: 0,
                lastPositiveAt: now
            )
            let elapsed = now.timeIntervalSince(sample.lastDate)
            if now.timeIntervalSince(sample.startedAt) < 2.0 {
                // Warm up after resume/reconciliation so recovered manifest bytes
                // cannot be mistaken for a burst of newly transferred data.
                sample.lastBytes = bytesWritten
                sample.lastDate = now
                sample.smoothedSpeed = 0
            } else if elapsed >= 0.25 {
                let delta = max(0, bytesWritten - sample.lastBytes)
                let measured = Double(delta) / elapsed
                if measured > 0 {
                    sample.smoothedSpeed = sample.smoothedSpeed == 0
                        ? measured
                        : sample.smoothedSpeed * 0.65 + measured * 0.35
                    sample.lastPositiveAt = now
                } else if now.timeIntervalSince(sample.lastPositiveAt) >= 1.25 {
                    sample.smoothedSpeed = 0
                }
                sample.lastBytes = bytesWritten
                sample.lastDate = now
            }
            speedTelemetry[id] = sample
        }
    }

    private func syncLiveActivity(for task: DownloadTask, statusOverride: String? = nil,
                                  force: Bool = false) async {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            await syncLiveActivityAvailable(for: task, statusOverride: statusOverride, force: force)
        }
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.1, *)
    private func syncLiveActivityAvailable(for task: DownloadTask, statusOverride: String? = nil,
                                           force: Bool = false) async {
        let now = Date()
        if !force {
            let shouldUpdate = lock.withLock { () -> Bool in
                guard now.timeIntervalSince(lastLiveActivityUpdates[task.id] ?? .distantPast) >= 1.0 else {
                    return false
                }
                lastLiveActivityUpdates[task.id] = now
                return true
            }
            guard shouldUpdate else { return }
        } else {
            lock.withLock { lastLiveActivityUpdates[task.id] = now }
        }

        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let fileName = task.sourceURL.lastPathComponent.isEmpty
            ? (task.sourceURL.host ?? "Download")
            : task.sourceURL.lastPathComponent
        let attributes = DownloadActivityAttributes(downloadID: task.id, fileName: fileName)
        let telemetry = lock.withLock { speedTelemetry[task.id] }
        let elapsed = telemetry.map { now.timeIntervalSince($0.startedAt) } ?? 0
        let averageSpeed = telemetry.map {
            elapsed > 0 ? Double(max(0, task.bytesWritten - $0.startedBytes)) / elapsed : 0
        } ?? 0
        let liveSpeed = task.status == .downloading ? (telemetry?.smoothedSpeed ?? 0) : 0
        let remaining = task.expectedBytes.map { max(0, $0 - task.bytesWritten) }
        let eta: Int?
        if let remaining, remaining > 0, liveSpeed > 0 {
            eta = Int(ceil(Double(remaining) / liveSpeed))
        } else {
            eta = nil
        }
        let state = DownloadActivityAttributes.ContentState(
            progress: task.progress ?? 0,
            bytesWritten: task.bytesWritten,
            expectedBytes: task.expectedBytes,
            status: statusOverride ?? task.status.rawValue.capitalized,
            speedBytesPerSecond: liveSpeed,
            averageSpeedBytesPerSecond: averageSpeed > 0 ? averageSpeed : nil,
            estimatedSecondsRemaining: eta
        )

        if let activity = Activity<DownloadActivityAttributes>.activities.first(where: {
            $0.attributes.downloadID == task.id
        }) {
            if statusOverride == "Removed" || task.status == .completed || task.status == .failed {
                await activity.end(using: state, dismissalPolicy: .default)
                lock.withLock {
                    lastLiveActivityUpdates.removeValue(forKey: task.id)
                    speedTelemetry.removeValue(forKey: task.id)
                }
            } else {
                // Keep the Live Activity visible while paused so the user can
                // still see the saved progress from the Lock Screen.
                await activity.update(using: state)
            }
        } else if statusOverride == nil && task.status == .downloading {
            _ = try? Activity.request(attributes: attributes, contentState: state, pushType: nil)
        }
    }
    #endif

    private func postDownloadNotification(for task: DownloadTask, completed: Bool) {
        #if canImport(UserNotifications)
        let content = UNMutableNotificationContent()
        content.title = completed ? "Download complete" : "Download failed"
        content.body = task.sourceURL.lastPathComponent.isEmpty
            ? (completed ? "Your file is ready." : (task.failureMessage ?? "The download could not be completed."))
            : "\(task.sourceURL.lastPathComponent) — " + (completed ? "Your file is ready." : (task.failureMessage ?? "The download could not be completed."))
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "zelto-\(completed ? "complete" : "failed")-\(task.id.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
        #endif
    }

    private static func contentRangeTotal(_ value: String) -> Int64? {
        let pieces = value.split(separator: "/", maxSplits: 1)
        guard pieces.count == 2, pieces[1] != "*" else { return nil }
        return Int64(pieces[1])
    }

    private static func contentRangeStart(_ value: String) -> Int64? {
        let pieces = value.split(separator: " ", maxSplits: 1)
        guard pieces.count == 2, pieces[0].lowercased() == "bytes" else { return nil }
        let bounds = pieces[1].split(separator: "/", maxSplits: 1).first?
            .split(separator: "-", maxSplits: 1)
        guard let first = bounds?.first else { return nil }
        return Int64(first)
    }

    private func taskResponseTotal(_ response: URLResponse?) -> Int64? {
        guard let http = response as? HTTPURLResponse,
              let range = http.value(forHTTPHeaderField: "Content-Range") else { return nil }
        return Self.contentRangeTotal(range)
    }

    private static func makeTaskDescription(
        id: UUID, destinationPath: String, validatorKind: String? = nil
    ) -> String {
        let encodedPath = Data(destinationPath.utf8).base64EncodedString()
        return "\(id.uuidString)|\(encodedPath)|\(validatorKind ?? "-")"
    }

    private static func parseTaskDescription(
        _ value: String?
    ) -> (id: UUID, destinationPath: String, validatorKind: String?)? {
        guard let value else { return nil }
        let parts = value.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let id = UUID(uuidString: String(parts[0])),
              let pathData = Data(base64Encoded: String(parts[1])),
              let path = String(data: pathData, encoding: .utf8),
              !path.isEmpty else { return nil }
        let kind = parts.count >= 3 ? String(parts[2]) : "-"
        return (id, path, kind == "-" ? nil : kind)
    }
}

private final class BackgroundStoreUpdateQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        let previous = tail
        tail = Task {
            await previous?.value
            await operation()
        }
        lock.unlock()
    }
}
#endif
