#if os(iOS)
import Foundation

/// System-managed, multi-connection downloader for large files.
/// Each byte range is a separate background URLSessionDownloadTask, so iOS
/// can continue the transfers while the host app is suspended or terminated.
public final class BackgroundParallelDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultIdentifier = "com.ahmiidev.zelto.background-parallel"

    private struct Manifest: Codable {
        let version: Int
        let sourceURL: String
        let destinationPath: String
        let totalBytes: Int64
        let etag: String?
        let lastModified: String?
        let ranges: [HTTPByteRange]
        var completed: Set<Int>
        var retryAttempts: [Int: Int]? = nil
        var resumeDataByIndex: [Int: Data]? = nil
        var partialBytesByIndex: [Int: Int64]? = nil
    }

    private struct TaskMetadata: Codable, Sendable {
        let taskID: UUID
        let destinationPath: String
        let directoryPath: String
        let index: Int
        let lowerBound: Int64
        let upperBound: Int64
        let totalBytes: Int64
        let validator: String
    }

    private let store: DownloadStore
    private let identifier: String
    private let lock = NSLock()
    private var session: URLSession!
    private var completionHandler: (() -> Void)?
    private var inFlightBytes: [UUID: [Int: Int64]] = [:]
    private var lastProgressPersistAt: [UUID: Date] = [:]
    private var responseResults: [Int: (status: Int, valid: Bool)] = [:]
    private var pausingIDs: Set<UUID> = []
    private var deletingIDs: Set<UUID> = []
    private var mergingIDs: Set<UUID> = []
    private let onProgress: (@Sendable (UUID) -> Void)?

    public init(store: DownloadStore,
                identifier: String = BackgroundParallelDownloadCoordinator.defaultIdentifier,
                onProgress: (@Sendable (UUID) -> Void)? = nil) {
        self.store = store
        self.identifier = identifier
        self.onProgress = onProgress
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        configuration.httpMaximumConnectionsPerHost = HTTPRangePlanner.maximumConnectionsPerHost
        self.session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// Returns nil when safe multi-range downloading is unavailable.
    @discardableResult
    public func enqueue(task: DownloadTask) async throws -> Int? {
        let existing = await allTasks()
        let existingForDownload = existing.compactMap { active -> (URLSessionDownloadTask, TaskMetadata)? in
            guard let metadata = Self.metadata(from: active.taskDescription),
                  metadata.taskID == task.id else { return nil }
            return (active, metadata)
        }
        if let first = existingForDownload.first {
            let completed = completedSegmentIndices(for: task)
            var resumedBytes: Int64 = 0
            var progressByIndex: [Int: Int64] = [:]
            for (active, metadata) in existingForDownload {
                let segmentLength = metadata.upperBound - metadata.lowerBound + 1
                let observed = min(segmentLength, max(
                    Int64(max(0, active.progress.completedUnitCount)),
                    lock.withLock { inFlightBytes[task.id]?[metadata.index] ?? 0 }
                ))
                if !completed.contains(metadata.index) {
                    progressByIndex[metadata.index] = observed
                    resumedBytes += observed
                }
            }
            lock.withLock { inFlightBytes[task.id] = progressByIndex }
            let durable = durableByteCount(for: task)
            let restoredBytes = min(task.expectedBytes ?? Int64.max,
                                    max(task.bytesWritten, durable + resumedBytes))
            _ = try? await store.update(id: task.id) { value in
                if value.status == .paused || value.status == .queued { try value.start() }
                if value.status == .downloading {
                    value.bytesWritten = max(value.bytesWritten, restoredBytes)
                }
            }
            for (active, _) in existingForDownload where active.state == .suspended {
                active.resume()
            }
            onProgress?(task.id)
            return first.0.taskIdentifier
        }

        guard let identity = try? await probe(task.sourceURL),
              identity.totalBytes >= ParallelHTTPDownloadClient.defaultMinimumFileSize,
              let validator = identity.validator,
              let ranges = HTTPRangePlanner.makePlan(
                totalBytes: identity.totalBytes,
                preferredConnections: HTTPRangePlanner.recommendedConnectionCount(totalBytes: identity.totalBytes)
              ) else {
            return nil
        }
        if let expected = task.expectedBytes, expected > 0, expected != identity.totalBytes {
            return nil
        }

        let destination = URL(fileURLWithPath: task.destinationPath)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".zelto-\(task.id.uuidString.lowercased()).background-segments",
                                    isDirectory: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var manifest = loadManifest(at: manifestURL, task: task, identity: identity, ranges: ranges)
        if manifest == nil {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            manifest = Manifest(version: 1, sourceURL: task.sourceURL.absoluteString,
                                destinationPath: task.destinationPath, totalBytes: identity.totalBytes,
                                etag: identity.etag, lastModified: identity.lastModified,
                                ranges: ranges, completed: [])
        }
        guard var current = manifest else { return nil }

        for range in ranges where current.completed.contains(range.index) {
            if fileSize(segmentURL(range.index, directory: directory)) != range.byteCount {
                current.completed.remove(range.index)
                try? FileManager.default.removeItem(at: segmentURL(range.index, directory: directory))
            }
        }
        try persist(current, to: manifestURL)

        let durableBytes = current.ranges.filter { current.completed.contains($0.index) }
            .reduce(Int64(0)) { $0 + $1.byteCount }
        let savedPartialBytes = current.partialBytesByIndex?.values.reduce(Int64(0), +) ?? 0
        _ = try? await store.update(id: task.id) { value in
            guard value.status == .downloading else { return }
            value.bytesWritten = min(identity.totalBytes, durableBytes + savedPartialBytes)
            value.expectedBytes = identity.totalBytes
            value.etag = identity.etag
            value.lastModified = identity.lastModified
            value.resumeData = nil
        }

        let pending = ranges.filter { !current.completed.contains($0.index) }
        guard !pending.isEmpty else {
            try finishMerge(manifest: current, directory: directory, destination: destination)
            await markCompleted(taskID: task.id, destination: destination, total: identity.totalBytes)
            return -1
        }

        var firstIdentifier: Int?
        for range in pending {
            let download: URLSessionDownloadTask
            if let resumeData = current.resumeDataByIndex?[range.index], !resumeData.isEmpty {
                download = session.downloadTask(withResumeData: resumeData)
            } else {
                var request = URLRequest(url: task.sourceURL)
                request.httpMethod = "GET"
                request.timeoutInterval = 120
                request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                request.setValue(validator, forHTTPHeaderField: "If-Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                download = session.downloadTask(with: request)
            }
            let metadata = TaskMetadata(taskID: task.id, destinationPath: task.destinationPath,
                                        directoryPath: directory.path, index: range.index,
                                        lowerBound: range.lowerBound, upperBound: range.upperBound,
                                        totalBytes: identity.totalBytes, validator: validator)
            guard let encodedMetadata = Self.encode(metadata) else {
                download.cancel()
                throw BackgroundParallelError.manifestUnavailable
            }
            download.taskDescription = encodedMetadata
            if firstIdentifier == nil { firstIdentifier = download.taskIdentifier }
            download.resume()
        }
        onProgress?(task.id)
        return firstIdentifier
    }

    public func hasActiveTask(id: UUID) async -> Bool {
        await allTasks().contains { Self.metadata(from: $0.taskDescription)?.taskID == id }
    }

    /// IDs of downloads currently consuming background transfer slots.
    /// Suspended URLSession tasks still count when their durable record is downloading
    /// (for example, while iOS is waiting for connectivity), but intentionally paused
    /// and queued records do not occupy a slot.
    public func runningTaskIDs() async -> Set<UUID> {
        let tasks = await allTasks()
        var ids: Set<UUID> = []
        for task in tasks {
            guard let id = Self.metadata(from: task.taskDescription)?.taskID,
                  let saved = await store.task(id: id),
                  saved.status == .downloading else { continue }
            ids.insert(id)
        }
        return ids
    }

    public func pause(id: UUID) async {
        lock.withLock { pausingIDs.insert(id) }
        let tasks = await allTasks().compactMap { active -> (URLSessionDownloadTask, TaskMetadata)? in
            guard let metadata = Self.metadata(from: active.taskDescription),
                  metadata.taskID == id else { return nil }
            return (active, metadata)
        }

        // Produce URLSession resume payloads for every unfinished range. Suspended
        // background tasks can be discarded when iOS terminates the app process;
        // resume payloads are stored in the manifest and survive that lifecycle.
        var captured: [(TaskMetadata, Data?, Int64)] = []
        for (task, metadata) in tasks {
            let observed = max(
                max(Int64(max(0, task.progress.completedUnitCount)),
                    lock.withLock { inFlightBytes[id]?[metadata.index] ?? 0 }),
                max(0, task.countOfBytesReceived)
            )
            let resumeData: Data? = await withCheckedContinuation { continuation in
                task.cancel(byProducingResumeData: { data in
                    continuation.resume(returning: data)
                })
            }
            captured.append((metadata, resumeData, observed))
        }

        if let saved = await store.task(id: id) {
            let directory = segmentDirectory(for: saved)
            let manifestURL = directory.appendingPathComponent("manifest.json")
            var activeBytes: Int64 = 0
            lock.withLock {
                if var manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)) {
                    var resumeData = manifest.resumeDataByIndex ?? [:]
                    var partialBytes = manifest.partialBytesByIndex ?? [:]
                    for (metadata, data, observed) in captured where !manifest.completed.contains(metadata.index) {
                        if let data, !data.isEmpty {
                            resumeData[metadata.index] = data
                            let length = metadata.upperBound - metadata.lowerBound + 1
                            partialBytes[metadata.index] = min(length, observed)
                        } else {
                            resumeData.removeValue(forKey: metadata.index)
                            partialBytes.removeValue(forKey: metadata.index)
                        }
                    }
                    manifest.resumeDataByIndex = resumeData
                    manifest.partialBytesByIndex = partialBytes
                    try? persist(manifest, to: manifestURL)
                    activeBytes = partialBytes.values.reduce(Int64(0), +)
                }
                inFlightBytes.removeValue(forKey: id)
            }
            let durable = durableByteCount(for: saved)
            let pausedBytes = min(saved.expectedBytes ?? Int64.max, durable + activeBytes)
            _ = try? await store.update(id: id) { value in
                if value.status == .downloading {
                    value.bytesWritten = max(value.bytesWritten, pausedBytes)
                    try value.pause()
                }
            }
        } else {
            lock.withLock { inFlightBytes.removeValue(forKey: id) }
        }
        lock.withLock { pausingIDs.remove(id) }
        onProgress?(id)
    }
    public func delete(id: UUID) async {
        let tasks = await allTasks().filter { Self.metadata(from: $0.taskDescription)?.taskID == id }
        lock.withLock { deletingIDs.insert(id) }
        for task in tasks { task.cancel() }
        if let saved = await store.task(id: id) {
            let destination = URL(fileURLWithPath: saved.destinationPath)
            let directory = segmentDirectory(for: saved)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: destination.appendingPathExtension("zelto-merging"))
        }
        // Keep this UUID tombstoned: URLSession may deliver cancellation or
        // temporary-file callbacks after cancel() returns. UUIDs are never reused,
        // so a late callback must not recreate a deleted task's segment directory.
        lock.withLock {
            inFlightBytes.removeValue(forKey: id)
        }
    }

    public func handleEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == self.identifier else { completionHandler(); return }
        lock.withLock { self.completionHandler = completionHandler }
    }

    public func reconcileAfterRelaunch() async {
        let active = await allTasks()
        let ids = Set(active.compactMap { Self.metadata(from: $0.taskDescription)?.taskID })
        let savedTasks = await store.allTasks()

        // A process may be relaunched after iOS has discarded or completed all
        // segment tasks. Never leave such a record stuck in "downloading".
        for saved in savedTasks where saved.status == .downloading && !ids.contains(saved.id) {
            // This coordinator owns only tasks with its durable segment manifest.
            // A missing manifest means the record may belong to the single-stream
            // background session; leave it for BackgroundDownloadManager to recover.
            let manifestURL = segmentDirectory(for: saved).appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }

            let destination = URL(fileURLWithPath: saved.destinationPath)
            let destinationSize = fileSize(destination)
            if let expected = saved.expectedBytes, expected > 0, destinationSize == expected {
                await markCompleted(taskID: saved.id, destination: destination, total: expected)
                continue
            }
            let durable = durableByteCount(for: saved)
            _ = try? await store.update(id: saved.id) { value in
                guard value.status == .downloading else { return }
                value.bytesWritten = durable
                try value.pause()
            }
            onProgress?(saved.id)
        }

        for id in ids {
            guard let saved = await store.task(id: id) else { continue }
            let matching = active.compactMap { item -> (URLSessionDownloadTask, TaskMetadata)? in
                guard let metadata = Self.metadata(from: item.taskDescription),
                      metadata.taskID == id else { return nil }
                return (item, metadata)
            }
            let completed = completedSegmentIndices(for: saved)
            var progressByIndex: [Int: Int64] = [:]
            for (task, metadata) in matching where !completed.contains(metadata.index) {
                let length = metadata.upperBound - metadata.lowerBound + 1
                progressByIndex[metadata.index] = min(length, Int64(max(0, task.progress.completedUnitCount)))
            }
            lock.withLock { inFlightBytes[id] = progressByIndex }
            let durable = durableByteCount(for: saved)
            let inFlight = progressByIndex.values.reduce(Int64(0), +)
            let hasDaemonRunningTask = matching.contains { $0.0.state == .running }

            let shouldResume = saved.status != .paused || hasDaemonRunningTask
            if shouldResume {
                // DownloadStore leaves in-flight records unchanged until both
                // background URLSessions have been enumerated. A live daemon
                // task therefore remains .downloading and is resumed if suspended.
                for (task, _) in matching where task.state == .suspended {
                    task.resume()
                }
            } else {
                // A deliberately suspended task stays paused across relaunch.
                for (task, _) in matching where task.state == .running {
                    task.suspend()
                }
            }
            let restoredBytes = min(saved.expectedBytes ?? Int64.max,
                                    max(saved.bytesWritten, durable + inFlight))
            _ = try? await store.update(id: id) { value in
                if value.status == .paused && shouldResume { try value.start() }
                guard value.status == .downloading || value.status == .paused else { return }
                value.bytesWritten = max(value.bytesWritten, restoredBytes)
            }
            onProgress?(id)
        }
    }

    private func allTasks() async -> [URLSessionDownloadTask] {
        await withCheckedContinuation { continuation in
            session.getTasksWithCompletionHandler { _, _, downloads in
                continuation.resume(returning: downloads)
            }
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        guard let metadata = Self.metadata(from: downloadTask.taskDescription) else { return }
        guard !lock.withLock({ deletingIDs.contains(metadata.taskID) || pausingIDs.contains(metadata.taskID) }) else { return }
        lock.withLock {
            inFlightBytes[metadata.taskID, default: [:]][metadata.index] = totalBytesWritten
        }
        let directory = URL(fileURLWithPath: metadata.directoryPath, isDirectory: true)
        guard let manifest = try? JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        ) else { return }
        let aggregate = aggregateByteCount(manifest: manifest, taskID: metadata.taskID)
        let now = Date()
        let shouldPersist = lock.withLock { () -> Bool in
            let previous = lastProgressPersistAt[metadata.taskID] ?? .distantPast
            guard now.timeIntervalSince(previous) >= 0.6 else { return false }
            lastProgressPersistAt[metadata.taskID] = now
            return true
        }
        guard shouldPersist else { return }
        let store = self.store
        updates.enqueue {
            _ = try? await store.update(id: metadata.taskID) { value in
                guard value.status == .downloading else { return }
                value.bytesWritten = max(value.bytesWritten, aggregate)
                value.expectedBytes = metadata.totalBytes
            }
            self.onProgress?(metadata.taskID)
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        guard let metadata = Self.metadata(from: downloadTask.taskDescription) else { return }
        if lock.withLock({ deletingIDs.contains(metadata.taskID) }) {
            try? FileManager.default.removeItem(at: location)
            return
        }
        let directory = URL(fileURLWithPath: metadata.directoryPath, isDirectory: true)
        guard let response = downloadTask.response as? HTTPURLResponse,
              response.statusCode == 206,
              let raw = response.value(forHTTPHeaderField: "Content-Range"),
              let parsed = HTTPRangePlanner.parseContentRange(raw),
              parsed.start == metadata.lowerBound,
              parsed.end == metadata.upperBound,
              parsed.total == metadata.totalBytes,
              response.value(forHTTPHeaderField: "ETag") == metadata.validator
                || response.value(forHTTPHeaderField: "Last-Modified") == metadata.validator,
              fileSize(location) == metadata.upperBound - metadata.lowerBound + 1 else {
            try? FileManager.default.removeItem(at: location)
            lock.withLock { responseResults[downloadTask.taskIdentifier] = (status: responseStatus(downloadTask), valid: false) }
            cancelSiblings(for: metadata.taskID, excluding: downloadTask.taskIdentifier)
            return
        }

        do {
            try moveValidatedSegment(from: location, metadata: metadata, directory: directory)
            guard let manifest = try recordCompletedSegment(metadata.index, directory: directory) else {
                throw BackgroundParallelError.manifestUnavailable
            }
            lock.withLock {
                inFlightBytes[metadata.taskID]?.removeValue(forKey: metadata.index)
                responseResults[downloadTask.taskIdentifier] = (status: 206, valid: true)
            }
            let bytes = aggregateByteCount(manifest: manifest, taskID: metadata.taskID)
            let manifestTotalBytes = manifest.totalBytes
            let manifestETag = manifest.etag
            let manifestLastModified = manifest.lastModified
            let manifestIsComplete = manifest.completed.count == manifest.ranges.count
            let store = self.store
            updates.enqueue {
                _ = try? await store.update(id: metadata.taskID) { value in
                    guard value.status == .downloading else { return }
                    value.bytesWritten = max(value.bytesWritten, bytes)
                    value.expectedBytes = manifestTotalBytes
                    value.etag = manifestETag
                    value.lastModified = manifestLastModified
                }
                self.onProgress?(metadata.taskID)
            }

            if manifestIsComplete,
               !lock.withLock({ mergingIDs.contains(metadata.taskID) || pausingIDs.contains(metadata.taskID) }) {
                lock.withLock { mergingIDs.insert(metadata.taskID) }
                let destination = URL(fileURLWithPath: metadata.destinationPath)
                do {
                    try finishMerge(manifest: manifest, directory: directory, destination: destination)
                    Task { await markCompleted(taskID: metadata.taskID, destination: destination, total: manifest.totalBytes) }
                } catch {
                    Task { await markFailed(taskID: metadata.taskID, message: "Segments could not be safely merged: \(error.localizedDescription)") }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: location)
            lock.withLock { responseResults[downloadTask.taskIdentifier] = (status: 206, valid: false) }
            cancelSiblings(for: metadata.taskID, excluding: downloadTask.taskIdentifier)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           didCompleteWithError error: Error?) {
        guard let metadata = Self.metadata(from: task.taskDescription) else { return }
        let state = lock.withLock { () -> (result: (status: Int, valid: Bool)?, stopping: Bool) in
            let result = responseResults.removeValue(forKey: task.taskIdentifier)
            return (result, deletingIDs.contains(metadata.taskID) || pausingIDs.contains(metadata.taskID))
        }
        if state.stopping { return }
        let result = state.result
        if let error, Self.isRetryableTransportError(error) {
            Task { await self.retryInterruptedSegment(metadata, excluding: task.taskIdentifier) }
            return
        }
        if error != nil || result?.valid != true {
            cancelSiblings(for: metadata.taskID, excluding: task.taskIdentifier)
            Task {
                let durable = await self.durableByteCount(for: metadata.taskID)
                _ = try? await store.update(id: metadata.taskID) { value in
                    guard value.status == .downloading else { return }
                    value.bytesWritten = durable
                    try value.pause()
                }
                onProgress?(metadata.taskID)
            }
        }
    }

    private static func isRetryableTransportError(_ error: Error) -> Bool {
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return false }
        let retryable: Set<Int> = [
            URLError.timedOut.rawValue,
            URLError.cannotFindHost.rawValue,
            URLError.cannotConnectToHost.rawValue,
            URLError.networkConnectionLost.rawValue,
            URLError.dnsLookupFailed.rawValue,
            URLError.notConnectedToInternet.rawValue,
            URLError.internationalRoamingOff.rawValue,
            URLError.dataNotAllowed.rawValue,
            URLError.backgroundSessionWasDisconnected.rawValue
        ]
        return retryable.contains(value.code)
    }

    /// Recreates only the interrupted byte range. Completed segment files stay
    /// in the durable manifest, so a brief network failure does not restart the file.
    private func retryInterruptedSegment(_ metadata: TaskMetadata, excluding taskIdentifier: Int) async {
        guard let saved = await store.task(id: metadata.taskID), saved.status == .downloading else { return }
        let existing = await allTasks()
        let duplicate = existing.contains { active in
            guard active.taskIdentifier != taskIdentifier,
                  let other = Self.metadata(from: active.taskDescription) else { return false }
            return other.taskID == metadata.taskID && other.index == metadata.index &&
                active.state != .canceling && active.state != .completed
        }
        guard !duplicate else { return }

        let directory = URL(fileURLWithPath: metadata.directoryPath, isDirectory: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let nextAttempt: Int? = lock.withLock {
            guard var manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)),
                  !manifest.completed.contains(metadata.index) else { return nil }
            let current = manifest.retryAttempts?[metadata.index] ?? 0
            guard current < ParallelHTTPRetryPolicy.maximumAttempts else { return nil }
            var attempts = manifest.retryAttempts ?? [:]
            attempts[metadata.index] = current + 1
            manifest.retryAttempts = attempts
            do {
                try persist(manifest, to: manifestURL)
                return current + 1
            } catch {
                return nil
            }
        }

        guard nextAttempt != nil else {
            cancelSiblings(for: metadata.taskID, excluding: taskIdentifier)
            let durable = await durableByteCount(for: metadata.taskID)
            _ = try? await store.update(id: metadata.taskID) { value in
                guard value.status == .downloading else { return }
                value.bytesWritten = durable
                try value.pause()
            }
            onProgress?(metadata.taskID)
            return
        }

        var request = URLRequest(url: saved.sourceURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 120
        request.setValue("bytes=\(metadata.lowerBound)-\(metadata.upperBound)", forHTTPHeaderField: "Range")
        request.setValue(metadata.validator, forHTTPHeaderField: "If-Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        guard let description = Self.encode(metadata) else { return }
        let retry = session.downloadTask(with: request)
        retry.taskDescription = description
        retry.resume()
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = lock.withLock { () -> (() -> Void)? in
            let value = completionHandler
            completionHandler = nil
            return value
        }
        if let handler { DispatchQueue.main.async(execute: handler) }
    }

    private func probe(_ url: URL) async throws -> BackgroundResourceIdentity {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              data.count == 1,
              let raw = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = HTTPRangePlanner.parseContentRange(raw),
              parsed.start == 0, parsed.end == 0 else {
            throw BackgroundParallelError.rangeUnsupported
        }
        return BackgroundResourceIdentity(totalBytes: parsed.total,
                                           etag: http.value(forHTTPHeaderField: "ETag"),
                                           lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
    }

    private func loadManifest(at url: URL, task: DownloadTask, identity: BackgroundResourceIdentity,
                              ranges: [HTTPByteRange]) -> Manifest? {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Manifest.self, from: data),
              value.version == 1, value.sourceURL == task.sourceURL.absoluteString,
              value.destinationPath == task.destinationPath, value.totalBytes == identity.totalBytes,
              value.etag == identity.etag, value.lastModified == identity.lastModified,
              value.ranges == ranges else { return nil }
        return value
    }

    private func persist(_ manifest: Manifest, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: url, options: .atomic)
    }

    /// Validate the durable manifest and task identity before accepting a
    /// temporary file. This also rejects late callbacks after a deletion, even
    /// if the app process was relaunched and its in-memory tombstone was lost.
    private func moveValidatedSegment(from location: URL, metadata: TaskMetadata,
                                      directory: URL) throws {
        try lock.withLock {
            guard !deletingIDs.contains(metadata.taskID) else {
                throw BackgroundParallelError.taskDeleted
            }
            let manifestURL = directory.appendingPathComponent("manifest.json")
            guard let manifest = try? JSONDecoder().decode(
                Manifest.self, from: Data(contentsOf: manifestURL)
            ) else {
                throw BackgroundParallelError.manifestUnavailable
            }
            let validator = manifest.etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
                ?? manifest.lastModified
            guard manifest.destinationPath == metadata.destinationPath,
                  manifest.totalBytes == metadata.totalBytes,
                  validator == metadata.validator,
                  let range = manifest.ranges.first(where: { $0.index == metadata.index }),
                  range.lowerBound == metadata.lowerBound,
                  range.upperBound == metadata.upperBound,
                  fileSize(location) == range.byteCount else {
                throw BackgroundParallelError.segmentSizeMismatch
            }
            let part = segmentURL(metadata.index, directory: directory)
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: location, to: part)
        }
    }

    /// Serializes concurrent delegate callbacks so two completed ranges cannot
    /// overwrite each other's manifest updates.
    private func recordCompletedSegment(_ index: Int, directory: URL) throws -> Manifest? {
        try lock.withLock {
            let url = directory.appendingPathComponent("manifest.json")
            guard var manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)) else {
                return nil
            }
            manifest.completed.insert(index)
            manifest.retryAttempts?.removeValue(forKey: index)
            manifest.resumeDataByIndex?.removeValue(forKey: index)
            manifest.partialBytesByIndex?.removeValue(forKey: index)
            try persist(manifest, to: url)
            return manifest
        }
    }

    private func finishMerge(manifest: Manifest, directory: URL, destination: URL) throws {
        let staging = destination.appendingPathExtension("zelto-merging")
        try? FileManager.default.removeItem(at: staging)
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw BackgroundParallelError.stagingUnavailable
        }
        let output = try FileHandle(forWritingTo: staging)
        do {
            for range in manifest.ranges.sorted(by: { $0.index < $1.index }) {
                let part = segmentURL(range.index, directory: directory)
                guard fileSize(part) == range.byteCount else {
                    throw BackgroundParallelError.segmentSizeMismatch
                }
                let input = try FileHandle(forReadingFrom: part)
                defer { try? input.close() }
                while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                    try output.write(contentsOf: data)
                }
            }
            try output.synchronize()
            try output.close()
            guard fileSize(staging) == manifest.totalBytes else {
                throw BackgroundParallelError.finalSizeMismatch
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staging, to: destination)
            try? FileManager.default.removeItem(at: directory)
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func markCompleted(taskID: UUID, destination: URL, total: Int64) async {
        _ = try? await store.update(id: taskID) { value in
            // A user can press Pause during the tiny window between the final
            // segment arriving and the merge finishing. At that point all bytes
            // are already local, so finish the verified file instead of leaving
            // a completed destination paired with a paused task.
            if value.status == .paused { try value.start() }
            guard value.status == .downloading else { return }
            value.bytesWritten = total
            value.expectedBytes = total
            try value.complete(actualBytes: total)
        }
        lock.withLock {
            inFlightBytes.removeValue(forKey: taskID)
            lastProgressPersistAt.removeValue(forKey: taskID)
            mergingIDs.remove(taskID)
        }
        onProgress?(taskID)
    }

    private func markFailed(taskID: UUID, message: String) async {
        _ = try? await store.update(id: taskID) { value in
            if value.status == .downloading { try value.markFailed(message: message) }
        }
        lock.withLock {
            lastProgressPersistAt.removeValue(forKey: taskID)
            mergingIDs.remove(taskID)
        }
        onProgress?(taskID)
    }

    private func cancelSiblings(for id: UUID, excluding taskIdentifier: Int) {
        Task {
            let siblings = await allTasks().filter {
                $0.taskIdentifier != taskIdentifier &&
                Self.metadata(from: $0.taskDescription)?.taskID == id
            }
            for task in siblings { task.cancel() }
        }
    }

    /// Combines completed segment files with the best known offset for each
    /// unfinished range. Resume-data offsets remain visible after relaunch and
    /// are not counted twice when live callbacks begin arriving again.
    private func aggregateByteCount(manifest: Manifest, taskID: UUID) -> Int64 {
        let live = lock.withLock { inFlightBytes[taskID] ?? [:] }
        let partial = manifest.partialBytesByIndex ?? [:]
        let durable = durableByteCount(manifest: manifest)
        let unfinished = manifest.ranges
            .filter { !manifest.completed.contains($0.index) }
            .reduce(Int64(0)) { total, range in
                let observed = max(partial[range.index] ?? 0, live[range.index] ?? 0)
                return total + min(range.byteCount, max(0, observed))
            }
        return min(manifest.totalBytes, durable + unfinished)
    }

    private func durableByteCount(for task: DownloadTask) -> Int64 {
        let directory = segmentDirectory(for: task)
        guard let manifest = try? JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        ) else { return 0 }
        return durableByteCount(manifest: manifest)
    }

    private func completedSegmentIndices(for task: DownloadTask) -> Set<Int> {
        let manifestURL = segmentDirectory(for: task).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            return []
        }
        return manifest.completed
    }

    private func durableByteCount(metadata: TaskMetadata) -> Int64 {
        let directory = URL(fileURLWithPath: metadata.directoryPath, isDirectory: true)
        guard let manifest = try? JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        ) else { return 0 }
        return durableByteCount(manifest: manifest)
    }

    private func durableByteCount(manifest: Manifest) -> Int64 {
        manifest.ranges.filter { manifest.completed.contains($0.index) }
            .reduce(Int64(0)) { $0 + $1.byteCount }
    }

    private func segmentDirectory(for task: DownloadTask) -> URL {
        URL(fileURLWithPath: task.destinationPath).deletingLastPathComponent()
            .appendingPathComponent(".zelto-\(task.id.uuidString.lowercased()).background-segments",
                                    isDirectory: true)
    }

    private func segmentURL(_ index: Int, directory: URL) -> URL {
        directory.appendingPathComponent("segment-\(index).part")
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    private func responseStatus(_ task: URLSessionTask) -> Int {
        (task.response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private static func encode(_ metadata: TaskMetadata) -> String? {
        guard let data = try? JSONEncoder().encode(metadata) else { return nil }
        return "zelto-parallel:" + data.base64EncodedString()
    }

    private static func metadata(from description: String?) -> TaskMetadata? {
        guard let description, description.hasPrefix("zelto-parallel:"),
              let data = Data(base64Encoded: String(description.dropFirst("zelto-parallel:".count))) else { return nil }
        return try? JSONDecoder().decode(TaskMetadata.self, from: data)
    }

    private let updates = BackgroundParallelStoreQueue()
}

private struct BackgroundResourceIdentity {
    let totalBytes: Int64
    let etag: String?
    let lastModified: String?
    var validator: String? {
        if let etag, !etag.hasPrefix("W/") { return etag }
        return lastModified
    }
}

private enum BackgroundParallelError: Error {
    case rangeUnsupported, manifestUnavailable, stagingUnavailable, taskDeleted
    case segmentSizeMismatch, finalSizeMismatch
}

private final class BackgroundParallelStoreQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        let previous = tail
        tail = Task { await previous?.value; await operation() }
        lock.unlock()
    }
}

private extension BackgroundParallelDownloadCoordinator {
    func durableByteCount(for id: UUID) async -> Int64 {
        guard let task = await store.task(id: id) else { return 0 }
        return durableByteCount(for: task)
    }
}
#endif
