import Foundation
import RoomTwinCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public final class ExternalStorageManager: ObservableObject {
    private static let bookmarkKey = "RoomTwin.ExternalDirectoryBookmark"

    @Published public private(set) var authorizedDirectoryName: String = "Not Authorized"
    @Published public private(set) var lastBenchmarkResult: String = "Not run"
    @Published public private(set) var lastSyncResult: String = "No sync yet"
    @Published public private(set) var isBusy: Bool = false
    @Published public var isPickerPresented: Bool = false

    /// In-memory security-scoped URL retained from the active session as fallback if bookmark
    /// creation/resolution is restricted on a given USB FileProvider volume.
    private var liveAuthorizedURL: URL?

    public init() {
        restoreBookmarkSummary()
    }

    public func saveAuthorizedDirectory(_ url: URL) {
        liveAuthorizedURL = url

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let friendlyName = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? url.lastPathComponent
        authorizedDirectoryName = friendlyName

        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
            lastSyncResult = "Authorized: \(friendlyName)"
        } catch {
            // Keep liveAuthorizedURL usable for the current session even if persistent bookmark fails.
            lastSyncResult = "Authorized for this session (\(friendlyName)); bookmark note: \(error.localizedDescription)"
        }
    }

    public func runWriteReadBenchmark(megabytes: Int = 32) {
        guard !isBusy else { return }
        guard let dirURL = activeAuthorizedURL() else {
            lastBenchmarkResult = "Tap Select SSD to authorize an external folder first"
            return
        }
        isBusy = true
        lastBenchmarkResult = "Running \(megabytes)MB write/read benchmark..."

        Task.detached(priority: .userInitiated) {
            let result = Self.performBenchmark(dirURL: dirURL, megabytes: megabytes)
            await MainActor.run { [weak self] in
                self?.lastBenchmarkResult = result
                self?.isBusy = false
            }
        }
    }

    public func syncBundleToExternal(_ localBundleURL: URL?) {
        guard !isBusy else { return }
        guard let localBundleURL else {
            lastSyncResult = "No local bundle recorded yet"
            return
        }
        guard let dirURL = activeAuthorizedURL() else {
            lastSyncResult = "Tap Select SSD to authorize an external folder first (local model stays safe)"
            return
        }
        isBusy = true
        lastSyncResult = "Syncing & verifying SHA-256 to \(dirURL.lastPathComponent)..."

        Task.detached(priority: .userInitiated) {
            let summary = Self.performSync(localBundleURL: localBundleURL, dirURL: dirURL)
            await MainActor.run { [weak self] in
                self?.lastSyncResult = summary
                self?.isBusy = false
            }
        }
    }

    private nonisolated static func performBenchmark(dirURL: URL, megabytes: Int) -> String {
        let accessed = dirURL.startAccessingSecurityScopedResource()
        defer { if accessed { dirURL.stopAccessingSecurityScopedResource() } }

        // Avoid hidden dot-file and `.atomic` rename on external exFAT/FAT32 USB volumes.
        let benchURL = dirURL.appendingPathComponent("roomtwin_io_bench.tmp")
        let byteCount = megabytes * 1024 * 1024
        var buffer = Data(count: byteCount)
        buffer.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                for i in stride(from: 0, to: byteCount, by: 4096) {
                    base[i] = UInt8((i / 4096) & 0xFF)
                }
            }
        }

        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var resultText = "Failed"

        coordinator.coordinate(writingItemAt: benchURL, options: .forReplacing, error: &coordError) { url in
            do {
                let t0 = CFAbsoluteTimeGetCurrent()
                try buffer.write(to: url, options: [])
                let t1 = CFAbsoluteTimeGetCurrent()
                let readBack = try Data(contentsOf: url)
                let t2 = CFAbsoluteTimeGetCurrent()
                let ok = (readBack.count == byteCount)
                try? FileManager.default.removeItem(at: url)

                let writeMBs = Double(megabytes) / max(1e-4, t1 - t0)
                let readMBs = Double(megabytes) / max(1e-4, t2 - t1)
                resultText = String(
                    format: "%dMB: write %.1f MB/s, read %.1f MB/s (%@)", megabytes, writeMBs, readMBs, ok ? "OK" : "MISMATCH")
            } catch {
                resultText = "I/O error (disconnected or read-only?): \(error.localizedDescription)"
            }
        }
        if let coordError {
            resultText = "Coordinator error: \(coordError.localizedDescription)"
        }
        return resultText
    }

    private nonisolated static func performSync(localBundleURL: URL, dirURL: URL) -> String {
        let accessed = dirURL.startAccessingSecurityScopedResource()
        defer { if accessed { dirURL.stopAccessingSecurityScopedResource() } }

        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var summary = ""

        coordinator.coordinate(writingItemAt: dirURL, options: [], error: &coordError) { targetDir in
            do {
                let report = try ExternalArchiveSync.syncBundle(from: localBundleURL, toExternalParentURL: targetDir)
                let bundleName = report.destinationURL.lastPathComponent
                let copied = report.chunksCopied
                let skipped = report.chunksSkippedAlreadyVerified
                summary = "Verified OK (\(bundleName)): copied \(copied), skipped \(skipped) chunks"
            } catch {
                summary = "Sync interrupted (local intact): \(error.localizedDescription)"
            }
        }
        if let coordError {
            summary = "External unavailable (local intact): \(coordError.localizedDescription)"
        }
        return summary
    }

    private func activeAuthorizedURL() -> URL? {
        if let live = liveAuthorizedURL {
            return live
        }
        return resolveBookmarkedURL()
    }

    private func restoreBookmarkSummary() {
        if let url = resolveBookmarkedURL() {
            liveAuthorizedURL = url
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            authorizedDirectoryName = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? url.lastPathComponent
        }
    }

    private func resolveBookmarkedURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            return nil
        }
        return url
    }
}

public struct ActivityShareSheet: UIViewControllerRepresentable {
    public let items: [Any]

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

public struct ExternalFolderPicker: UIViewControllerRepresentable {
    public var onSelect: (URL) -> Void

    public func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSelect: (URL) -> Void
        init(onSelect: @escaping (URL) -> Void) { self.onSelect = onSelect }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onSelect(first)
            }
        }
    }
}
