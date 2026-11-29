import Foundation
import XCTest
@testable import ZeltoCore

final class DownloadTaskTests: XCTestCase {
    func testProgressAndPauseResumeState() throws {
        var task = try DownloadTask(sourceURL: URL(string: "https://example.com/file.zip")!, destinationPath: "/tmp/file.zip")
        XCTAssertNil(task.progress)
        try task.start()
        try task.recordProgress(bytesWritten: 50, expectedBytes: 100, etag: "v1")
        XCTAssertEqual(task.progress, 0.5)
        try task.pause(resumeData: Data([1, 2, 3]))
        XCTAssertEqual(task.status, .paused)
        XCTAssertEqual(task.bytesWritten, 50, "Pausing must retain the last confirmed progress.")
        try task.start()
        XCTAssertEqual(task.bytesWritten, 50, "Resuming must not reset saved progress.")
        XCTAssertEqual(task.resumeData, Data([1, 2, 3]))
        try task.recordProgress(bytesWritten: 100, expectedBytes: 100)
        try task.complete()
        XCTAssertEqual(task.status, .completed)
        XCTAssertNil(task.resumeData)
    }

    func testPausedDownloadCanWaitInQueueWithoutLosingResumeData() throws {
        var task = try DownloadTask(
            sourceURL: URL(string: "https://example.com/file.bin")!,
            destinationPath: "/tmp/file.bin"
        )
        try task.start()
        try task.recordProgress(bytesWritten: 512, expectedBytes: 4096, etag: "\"stable\"")
        let resumeData = Data([1, 2, 3, 4])
        try task.pause(resumeData: resumeData)
        try task.queue()

        XCTAssertEqual(task.status, .queued)
        XCTAssertEqual(task.bytesWritten, 512)
        XCTAssertEqual(task.resumeData, resumeData)
        try task.start()
        XCTAssertEqual(task.status, .downloading)
        XCTAssertEqual(task.bytesWritten, 512)
        XCTAssertEqual(task.resumeData, resumeData)
    }

    func testProgressCannotMoveBackwards() throws {
        var task = try DownloadTask(sourceURL: URL(string: "https://example.com/a")!, destinationPath: "/tmp/a")
        try task.start()
        try task.recordProgress(bytesWritten: 10, expectedBytes: 20)
        XCTAssertThrowsError(try task.recordProgress(bytesWritten: 9, expectedBytes: 20))
    }

    func testStorePersistsAndRestoresResumeMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("downloads.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let task = try DownloadTask(sourceURL: URL(string: "https://example.com/a")!, destinationPath: directory.appendingPathComponent("partial.bin").path)
        let store = try DownloadStore(fileURL: file)
        try await store.insert(task)
        _ = try await store.update(id: task.id) { value in
            try value.start()
            try value.recordProgress(bytesWritten: 123, expectedBytes: 456, etag: "abc")
            try value.pause(resumeData: Data([9, 8, 7]))
        }
        let restored = try DownloadStore(fileURL: file)
        let saved = await restored.task(id: task.id)
        XCTAssertEqual(saved?.status, .paused)
        XCTAssertEqual(saved?.bytesWritten, 123)
        XCTAssertEqual(saved?.etag, "abc")
        XCTAssertEqual(saved?.resumeData, Data([9, 8, 7]))
    }

    func testStoreRestoresExplicitPauseProgressWithoutResumeData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let task = try DownloadTask(
            sourceURL: URL(string: "https://example.com/large-file.bin")!,
            destinationPath: directory.appendingPathComponent("large-file.bin").path
        )
        let store = try DownloadStore(fileURL: metadata)
        try await store.insert(task)
        _ = try await store.update(id: task.id) { value in
            try value.start()
            try value.recordProgress(bytesWritten: 4_194_304, expectedBytes: 16_777_216,
                                     etag: "\"stable-validator\"")
            // A background URLSession task can be suspended without producing
            // opaque resumeData. Its durable task record must still retain the
            // confirmed progress and explicit paused state across store reload.
            try value.pause()
        }

        let relaunchedStore = try DownloadStore(fileURL: metadata, recoverInterruptedDownloads: false)
        let restored = await relaunchedStore.task(id: task.id)
        XCTAssertEqual(restored?.status, .paused)
        XCTAssertEqual(restored?.bytesWritten, 4_194_304)
        XCTAssertEqual(restored?.expectedBytes, 16_777_216)
        XCTAssertEqual(restored?.etag, "\"stable-validator\"")
        XCTAssertNil(restored?.resumeData)
    }

    func testStoreCanDeferRecoveryUntilBackgroundSessionRestoration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let task = try DownloadTask(
            sourceURL: URL(string: "https://example.com/background")!,
            destinationPath: directory.appendingPathComponent("not-yet-materialized.tmp").path,
            status: .downloading,
            bytesWritten: 8_192,
            expectedBytes: 65_536,
            etag: "\"stable\"",
            resumeData: Data([4, 5, 6])
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task]).write(to: metadata)

        let restoredStore = try DownloadStore(fileURL: metadata, recoverInterruptedDownloads: false)
        let restored = await restoredStore.task(id: task.id)
        XCTAssertEqual(restored?.status, .downloading)
        XCTAssertEqual(restored?.bytesWritten, 8_192)
        XCTAssertEqual(restored?.expectedBytes, 65_536)
        XCTAssertEqual(restored?.etag, "\"stable\"")
        XCTAssertEqual(restored?.resumeData, Data([4, 5, 6]))
    }

    func testStoreAutomaticallyRecoversInterruptedTaskUsingFileSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        let partial = directory.appendingPathComponent("archive.part")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 37).write(to: partial)
        let task = try DownloadTask(sourceURL: URL(string: "https://example.com/archive")!,
                                    destinationPath: partial.path, status: .downloading,
                                    bytesWritten: 20, expectedBytes: 100, etag: "\"stable\"",
                                    resumeData: Data([1, 2, 3]))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task]).write(to: metadata)

        let recoveredStore = try DownloadStore(fileURL: metadata)
        let recovered = await recoveredStore.task(id: task.id)
        XCTAssertEqual(recovered?.status, .paused)
        XCTAssertEqual(recovered?.bytesWritten, 37)
        XCTAssertEqual(recovered?.expectedBytes, 100)
        XCTAssertEqual(recovered?.etag, "\"stable\"")
        XCTAssertNil(recovered?.resumeData)
    }

    func testStoreDropsInvalidOversizedPartialFileOnRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        let partial = directory.appendingPathComponent("archive.part")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 120).write(to: partial)
        let task = try DownloadTask(sourceURL: URL(string: "https://example.com/archive")!,
                                    destinationPath: partial.path, status: .downloading,
                                    bytesWritten: 120, expectedBytes: 100, etag: "\"stable\"")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task]).write(to: metadata)

        let recoveredStore = try DownloadStore(fileURL: metadata)
        let recovered = await recoveredStore.task(id: task.id)
        XCTAssertEqual(recovered?.status, .paused)
        XCTAssertEqual(recovered?.bytesWritten, 0)
        XCTAssertNil(recovered?.etag)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }
    func testDownloadDestinationsAreUniqueForSameFilename() {
        let directory = FileManager.default.temporaryDirectory
        let firstID = UUID()
        let secondID = UUID()
        let first = DownloadDestination.fileURL(in: directory, suggestedName: "movie.mp4", taskID: firstID)
        let second = DownloadDestination.fileURL(in: directory, suggestedName: "movie.mp4", taskID: secondID)

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.lastPathComponent.hasSuffix("-movie.mp4"))
        XCTAssertTrue(second.lastPathComponent.hasSuffix("-movie.mp4"))
    }

    func testDownloadFilenameSanitizationBlocksPathAndControlCharacters() {
        let sanitized = DownloadDestination.sanitizedFilename("../folder\\movie.mp4\n")
        XCTAssertFalse(sanitized.contains("/"))
        XCTAssertFalse(sanitized.contains("\\"))
        XCTAssertFalse(sanitized.contains("\n"))
        XCTAssertTrue(sanitized.hasSuffix("movie.mp4"))
    }

    func testEmptyDownloadFilenameUsesSafeFallback() {
        XCTAssertEqual(DownloadDestination.sanitizedFilename("...   "), "download")
    }

    func testCompletionUsesActualSizeWhenServerLengthIsUnknown() throws {
        var task = try DownloadTask(sourceURL: URL(string: "https://example.com/stream")!,
                                    destinationPath: "/tmp/stream")
        try task.start()
        try task.complete(actualBytes: 987)
        XCTAssertEqual(task.status, .completed)
        XCTAssertEqual(task.bytesWritten, 987)
        XCTAssertEqual(task.expectedBytes, 987)
        XCTAssertEqual(task.progress, 1)
    }

    func testCompletionRejectsFinalSizeMismatch() throws {
        var task = try DownloadTask(sourceURL: URL(string: "https://example.com/file")!,
                                    destinationPath: "/tmp/file",
                                    expectedBytes: 100)
        try task.start()
        XCTAssertThrowsError(try task.complete(actualBytes: 99)) { error in
            XCTAssertEqual(error as? DownloadTaskError,
                           .finalByteCountMismatch(expected: 100, actual: 99))
        }
        XCTAssertEqual(task.status, .downloading)
    }

    func testStoreKeepsNewestSnapshotWhenPersistedIDsAreDuplicated() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let id = UUID()
        let source = URL(string: "https://example.com/duplicate")!
        let older = try DownloadTask(id: id, sourceURL: source, destinationPath: "/tmp/duplicate",
                                     bytesWritten: 10, updatedAt: Date(timeIntervalSince1970: 100))
        let newer = try DownloadTask(id: id, sourceURL: source, destinationPath: "/tmp/duplicate",
                                     bytesWritten: 20, updatedAt: Date(timeIntervalSince1970: 200))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([older, newer]).write(to: metadata)

        let store = try DownloadStore(fileURL: metadata)
        let allTasks = await store.allTasks()
        let restored = await store.task(id: id)
        XCTAssertEqual(allTasks.count, 1)
        XCTAssertEqual(restored?.bytesWritten, 20)
    }


    func testBandwidthAllocatorKeepsSingleDownloadAtAvailableSpeed() {
        let id = UUID()
        let allocation = DownloadBandwidthAllocator.allocations(
            for: [id],
            estimatedAvailableBytesPerSecond: 400_000
        )
        XCTAssertEqual(allocation[id], 400_000)
    }

    func testBandwidthAllocatorPreservesPerDownloadTargetWhenCapacityAllows() {
        let ids = [UUID(), UUID()]
        let allocation = DownloadBandwidthAllocator.allocations(
            for: ids,
            estimatedAvailableBytesPerSecond: 800_000,
            perDownloadTargetBytesPerSecond: 400_000
        )
        XCTAssertEqual(allocation[ids[0]], 400_000)
        XCTAssertEqual(allocation[ids[1]], 400_000)
    }

    func testBandwidthAllocatorSharesConstrainedCapacityFairly() {
        let ids = [UUID(), UUID()]
        let allocation = DownloadBandwidthAllocator.allocations(
            for: ids,
            estimatedAvailableBytesPerSecond: 600_000,
            perDownloadTargetBytesPerSecond: 400_000
        )
        XCTAssertEqual(allocation[ids[0]], 300_000)
        XCTAssertEqual(allocation[ids[1]], 300_000)
    }

    func testBandwidthAllocatorScalesTargetAcrossThreeDownloads() {
        let ids = [UUID(), UUID(), UUID()]
        let allocation = DownloadBandwidthAllocator.allocations(
            for: ids,
            estimatedAvailableBytesPerSecond: 1_200_000,
            perDownloadTargetBytesPerSecond: 400_000
        )
        XCTAssertEqual(allocation.count, 3)
        for id in ids {
            XCTAssertEqual(allocation[id], 400_000)
        }
    }

    func testBandwidthAllocatorHandlesNoDownloadsAndInvalidCapacity() {
        XCTAssertTrue(DownloadBandwidthAllocator.allocations(
            for: [], estimatedAvailableBytesPerSecond: 1_000_000
        ).isEmpty)
        let id = UUID()
        XCTAssertEqual(DownloadBandwidthAllocator.allocations(
            for: [id], estimatedAvailableBytesPerSecond: .infinity
        )[id], 0)
    }


    func testStoreRecoversRealDurablePartialFileAfterProcessLoss() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = directory.appendingPathComponent("downloads.json")
        let partial = directory.appendingPathComponent("archive.part")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let durableBytes = Data(repeating: 0x5A, count: 4 * 1024 * 1024)
        try durableBytes.write(to: partial)
        let task = try DownloadTask(
            sourceURL: URL(string: "https://example.com/archive")!,
            destinationPath: partial.path,
            status: .downloading,
            bytesWritten: 3 * 1024 * 1024,
            expectedBytes: 16 * 1024 * 1024,
            etag: "\"stable-v1\"",
            lastModified: "Sun, 01 Jan 2023 00:00:00 GMT"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task]).write(to: metadata)

        // Simulate a fresh process after the background transfer daemon no longer
        // owns the task. The partial file, not the stale progress snapshot, wins.
        let recoveredStore = try DownloadStore(fileURL: metadata)
        let recovered = await recoveredStore.task(id: task.id)
        XCTAssertEqual(recovered?.status, .paused)
        XCTAssertEqual(recovered?.bytesWritten, Int64(durableBytes.count))
        XCTAssertEqual(recovered?.expectedBytes, 16 * 1024 * 1024)
        XCTAssertEqual(recovered?.etag, "\"stable-v1\"")
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
    }

    func testBandwidthAllocatorGivesEachDownloadItsTargetWhenCapacityAllows() {
        let first = UUID()
        let second = UUID()
        let allocations = DownloadBandwidthAllocator.allocations(
            for: [first, second],
            estimatedAvailableBytesPerSecond: 800_000,
            perDownloadTargetBytesPerSecond: 400_000
        )

        XCTAssertEqual(allocations[first], 400_000)
        XCTAssertEqual(allocations[second], 400_000)
        XCTAssertEqual(allocations.values.reduce(0, +), 800_000)
    }

    func testBandwidthAllocatorSharesLimitedCapacityFairly() {
        let ids = [UUID(), UUID()]
        let allocations = DownloadBandwidthAllocator.allocations(
            for: ids,
            estimatedAvailableBytesPerSecond: 600_000,
            perDownloadTargetBytesPerSecond: 400_000
        )

        XCTAssertEqual(allocations.count, 2)
        for id in ids {
            XCTAssertEqual(allocations[id], 300_000)
        }
    }

    func testBandwidthAllocatorCapsThreeDownloadsAtTargetWhenCapacityAllows() {
        let ids = [UUID(), UUID(), UUID()]
        let allocations = DownloadBandwidthAllocator.allocations(
            for: ids,
            estimatedAvailableBytesPerSecond: 1_200_000,
            perDownloadTargetBytesPerSecond: 400_000
        )

        XCTAssertEqual(allocations.count, 3)
        for id in ids {
            XCTAssertEqual(allocations[id], 400_000)
        }
    }

    func testBandwidthAllocatorDeduplicatesIDsAndHandlesInvalidCapacity() {
        let id = UUID()
        let duplicate = DownloadBandwidthAllocator.allocations(
            for: [id, id],
            estimatedAvailableBytesPerSecond: 400_000,
            perDownloadTargetBytesPerSecond: 400_000
        )
        XCTAssertEqual(duplicate.count, 1)
        XCTAssertEqual(duplicate[id], 400_000)

        let invalid = DownloadBandwidthAllocator.allocations(
            for: [id],
            estimatedAvailableBytesPerSecond: .infinity,
            perDownloadTargetBytesPerSecond: 400_000
        )
        XCTAssertEqual(invalid[id], 0)
    }

}
