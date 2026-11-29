import Foundation
import UIKit
import ZeltoCore

@MainActor
final class ZeltoAppDelegate: NSObject, UIApplicationDelegate {
    private(set) var downloadStore: DownloadStore?
    private(set) var backgroundDownloads: BackgroundDownloadManager?
    private(set) var startupError: String?
    private(set) var downloadsDirectoryURL: URL?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        do {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let documents = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let downloads = documents.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            downloadsDirectoryURL = downloads

            let store = try DownloadStore(
                fileURL: support.appendingPathComponent("zelto-downloads.json"),
                recoverInterruptedDownloads: false
            )
            let manager = BackgroundDownloadManager(store: store)
            downloadStore = store
            backgroundDownloads = manager

            Task {
                // First let URLSession restore its owned transfers. Stale
                // single-stream records become paused only after this reconciliation,
                // so the legacy-file migration can safely move them in the same launch.
                await manager.reconcileAfterRelaunch()
                await migrateLegacyDownloads(
                    store: store,
                    oldDirectory: support.appendingPathComponent("Downloads", isDirectory: true),
                    newDirectory: downloads
                )
            }
        } catch {
            startupError = error.localizedDescription
        }
        return true
    }

    /// Recreates and returns the user-visible download directory before any task is queued.
    func ensureDownloadsDirectory() throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = documents.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        downloadsDirectoryURL = directory
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Verify that the folder is writable instead of showing a green
        // storage indicator based on existence alone.
        let probe = directory.appendingPathComponent(".zelto-storage-check")
        try Data("Zelto".utf8).write(to: probe, options: .atomic)
        try FileManager.default.removeItem(at: probe)
        return directory
    }

    /// Move completed/paused legacy files into the user-visible Documents folder.
    /// Active background transfers retain their original path until their transfer ends.
    private func migrateLegacyDownloads(
        store: DownloadStore,
        oldDirectory: URL,
        newDirectory: URL
    ) async {
        let fileManager = FileManager.default
        let oldRoot = oldDirectory.standardizedFileURL.path + "/"
        for task in await store.allTasks() where task.status != .downloading {
            let oldURL = URL(fileURLWithPath: task.destinationPath).standardizedFileURL
            guard oldURL.path.hasPrefix(oldRoot) else { continue }

            var newURL = newDirectory.appendingPathComponent(oldURL.lastPathComponent)
            if fileManager.fileExists(atPath: oldURL.path) {
                if fileManager.fileExists(atPath: newURL.path) {
                    newURL = newDirectory.appendingPathComponent(
                        "\(task.id.uuidString.lowercased())-\(oldURL.lastPathComponent)"
                    )
                }
                do {
                    try fileManager.moveItem(at: oldURL, to: newURL)
                } catch {
                    continue
                }
            } else if !fileManager.fileExists(atPath: newURL.path) {
                continue
            }

            let migratedPath = newURL.path
            _ = try? await store.update(id: task.id) { value in
                value.destinationPath = migratedPath
            }
        }
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard let backgroundDownloads else {
            completionHandler()
            return
        }
        backgroundDownloads.handleEventsForBackgroundURLSession(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}
