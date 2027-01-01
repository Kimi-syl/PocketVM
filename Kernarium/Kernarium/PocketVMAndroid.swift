// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

/// Android as a first-class PocketVM guest: the accepted LineageOS 24
/// (Android 17) release, downloaded from the upstream Kernarium
/// release that matches this build's embedded Android runtime
/// (`android/lineage-24/metadata/accepted-release.env`, r39) and
/// assembled into the `.kern` bundle the launcher already boots.
/// Andarium stages the same release inside its own app; PocketVM
/// fetches it on demand instead, so the IPA stays small and Linux
/// guests are unaffected.
nonisolated enum PocketVMAndroid {
    static let bundleName = "Android.kern"
    static let displayName = "Android 17 (LineageOS 24)"
    static let releaseID = "20261214-los24-r39"
    /// Ordered download mirrors, fastest first. Every attempt is
    /// exact-size and SHA-256 verified, so host trust does not
    /// matter. Add a Hugging Face mirror URL at the front once
    /// that mirror actually exists (needs Kimi's HF write token);
    /// until then upstream GitHub is the only live entry and the
    /// fallback loop below is the structure it plugs into.
    static let downloadURLs: [URL] = [
        URL(
            string: "https://github.com/imxieyi/Kernarium/releases/download/"
                + "andarium-1.3/"
                + "lineage24-mainline6.18-4k-20261214-los24-r39.tar.gz")!
    ]
    static var downloadURL: URL { downloadURLs[0] }
    static let downloadBytes: Int64 = 1_096_384_375
    static let downloadSHA256 =
        "a582da30c0959f20a898adb488bb3ec63cd4c6ead4516b1ee4e8b30dbd9e483d"
    /// Peak free space asked for: the tarball plus the extracted
    /// bundle (system disk dominates), with headroom. The writable
    /// data disk is sparse and grows with use, so it is not reserved.
    static let requiredFreeBytes: Int64 = 4_200_000_000
    /// Resume data filename, versioned: blobs written by the old
    /// byte-loop downloader could splice a corrupt partial into a
    /// fresh download, so they are deleted, never resumed.
    static let resumeDataName = ".pocketvm-android-resume-v2.data"
    static let legacyResumeDataName = ".pocketvm-android-resume.data"

    /// Files kept from the release tarball, relative to its top
    /// directory. The kernel, provenance and support trees are not
    /// copied: the runtime framework carries the kernel.
    static let keptPaths: Set<String> = [
        "release-manifest.json",
        GuestBundle.Android.commandLine,
        GuestBundle.Android.systemDisk,
        GuestBundle.Android.layout,
    ]

    /// Whether a tar entry (path as stored, top directory included)
    /// belongs in the bundle, and its bundle-relative destination.
    /// `root/` (Magisk files) is kept whole; everything else must be
    /// an exact allowlist match. Pure, for tests.
    static func bundleDestination(forTarPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2,
            !parts.contains(".."), !parts.contains(".")
        else { return nil }
        let relative = parts.dropFirst().joined(separator: "/")
        if keptPaths.contains(relative) || relative.hasPrefix("root/") {
            return relative
        }
        return nil
    }

    static func isInstalled(documents: URL) -> Bool {
        GuestBundle.load(
            at: documents.appendingPathComponent(bundleName)) != nil
    }

    enum AndroidError: LocalizedError {
        case http(Int)
        case sizeMismatch(Int64)
        case checksumMismatch
        case incompleteBundle

        var errorDescription: String? {
            switch self {
            case .http(let code):
                "Android download failed (HTTP \(code))."
            case .sizeMismatch(let got):
                "Android download size mismatch: got \(got) bytes, "
                    + "expected \(downloadBytes)."
            case .checksumMismatch:
                "Android download SHA-256 does not match the pinned "
                    + "release digest; refusing to install it."
            case .incompleteBundle:
                "The Android release did not contain a complete "
                    + "guest bundle."
            }
        }
    }

    /// Downloads, verifies and installs the Android bundle into
    /// Documents. An existing bundle's writable data disk is carried
    /// over, so re-downloading never wipes Android userdata.
    /// `progress` reports 0...1 and a stage label.
    static func install(
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let staging = documents.appendingPathComponent(
            ".pocketvm-android-staging", isDirectory: true)
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: staging)
        try fileManager.createDirectory(
            at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        let archive = staging.appendingPathComponent("release.tar.gz")
        // Resume data lives outside staging (which is wiped per
        // attempt) so an interrupted 1.1 GB download can continue
        // where it left off instead of starting over. Legacy
        // resume blobs from the old downloader are deleted first:
        // resuming one can splice corrupt bytes into the archive.
        let resumeData = documents.appendingPathComponent(resumeDataName)
        try? fileManager.removeItem(
            at: documents.appendingPathComponent(legacyResumeDataName))
        // Try each mirror in order; a failed download or a
        // checksum mismatch falls through to the next mirror.
        // Cancellation is not a mirror failure and propagates.
        // A checksum or gzip/tar validation failure (the signature
        // of a corrupt resumed partial) deletes archive + resume
        // data and retries the same mirror once, fresh.
        var lastError: Error?
        var verified = false
        mirrorLoop: for url in downloadURLs {
            for freshRetry in [false, true] {
                do {
                    try await download(
                        from: url, to: archive,
                        resumeDataURL: resumeData, progress: progress)
                    progress(0.82, "Verifying SHA-256…")
                    try verify(archive: archive)
                    progress(0.84, "Validating archive…")
                    try validateArchive(archive: archive)
                    verified = true
                    break mirrorLoop
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    try? fileManager.removeItem(at: archive)
                    storeResumeData(nil, at: resumeData)
                    if freshRetry || !isCorruptArchiveError(error) {
                        break
                    }
                    progress(0, "Archive damaged; downloading fresh…")
                }
            }
        }
        guard verified else {
            throw lastError ?? AndroidError.http(0)
        }
        progress(0.85, "Extracting Android bundle…")
        let bundle = staging.appendingPathComponent(
            bundleName, isDirectory: true)
        try extract(archive: archive, into: bundle) { fraction in
            progress(0.85 + 0.14 * fraction, "Extracting Android bundle…")
        }
        guard GuestBundle.load(at: bundle) != nil else {
            throw AndroidError.incompleteBundle
        }
        // Free the tarball before the final move peaks.
        try? fileManager.removeItem(at: archive)

        let destination = documents.appendingPathComponent(bundleName)
        let existingData = destination.appendingPathComponent(
            GuestBundle.Android.dataDisk)
        if fileManager.fileExists(atPath: existingData.path) {
            let carried = bundle.appendingPathComponent(
                GuestBundle.Android.dataDisk)
            try? fileManager.removeItem(at: carried)
            try fileManager.moveItem(at: existingData, to: carried)
        }
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: bundle, to: destination)
        progress(1, "Done")
    }

    /// Whether an error means the downloaded bytes are corrupt
    /// (checksum or gzip/tar decode), so a fresh re-download —
    /// with resume data deleted — is the right retry. Pure.
    static func isCorruptArchiveError(_ error: Error) -> Bool {
        if let android = error as? AndroidError {
            switch android {
            case .checksumMismatch, .sizeMismatch: return true
            case .http, .incompleteBundle: return false
            }
        }
        return error is TarRootfs.TarError
    }

    /// Streams the whole gzip tarball without writing anything,
    /// so a damaged deflate stream or tar structure fails here —
    /// before extraction — and triggers the fresh re-download.
    static func validateArchive(archive: URL) throws {
        let stream = try DecompressingTarSource(url: archive, format: .gzip)
        let reader = TarArchiveReader(source: stream)
        while try reader.nextEntry() != nil {
            try reader.skipEntryData()
        }
        try reader.drainSource()
    }

    /// Fraction of the whole install the download stage occupies.
    /// Pure, for tests.
    static func downloadProgress(received: Int64) -> Double {
        guard downloadBytes > 0 else { return 0 }
        return 0.8 * min(1, max(0, Double(received) / Double(downloadBytes)))
    }

    /// Exact-size gate for the finished archive. Pure, for tests.
    static func validatedDownloadSize(_ received: Int64) throws {
        guard received == downloadBytes else {
            throw AndroidError.sizeMismatch(received)
        }
    }

    static func loadResumeData(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty
        else { return nil }
        return data
    }

    static func storeResumeData(_ data: Data?, at url: URL) {
        if let data, !data.isEmpty {
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Downloads the release tarball with a download task, so the
    /// system streams it to disk at network speed. (The previous
    /// `URLSession.bytes` loop iterated one byte at a time through
    /// Swift concurrency: over a billion iterations for this file,
    /// which capped throughput far below the network.) Interrupted
    /// downloads persist resume data for the next attempt; the
    /// exact-size and SHA-256 gates still run on the result.
    private static func download(
        from url: URL,
        to archive: URL,
        resumeDataURL: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue(
            "PocketVM", forHTTPHeaderField: "User-Agent")
        let delegate = AndroidDownloadDelegate()
        let session = URLSession(
            configuration: .default, delegate: delegate,
            delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let response: HTTPURLResponse
        do {
            response = try await delegate.download(
                session: session,
                request: request,
                resumeData: loadResumeData(at: resumeDataURL),
                to: archive
            ) { received in
                progress(
                    downloadProgress(received: received),
                    "Downloading Android (\(megabytes(received)) / "
                        + "\(megabytes(downloadBytes)))…")
            }
        } catch {
            // Keep whatever resume data the system produced; a
            // failure without any clears a stale blob so the next
            // attempt starts clean.
            storeResumeData(delegate.resumeData, at: resumeDataURL)
            throw error
        }
        guard (200..<300).contains(response.statusCode) else {
            storeResumeData(nil, at: resumeDataURL)
            throw AndroidError.http(response.statusCode)
        }
        let received = (try? FileManager.default.attributesOfItem(
            atPath: archive.path)[.size] as? Int64) ?? 0
        do {
            try validatedDownloadSize(received)
        } catch {
            storeResumeData(nil, at: resumeDataURL)
            throw error
        }
        storeResumeData(nil, at: resumeDataURL)
        progress(
            downloadProgress(received: received),
            "Downloading Android (\(megabytes(received)) / "
                + "\(megabytes(downloadBytes)))…")
    }

    private static func fileManagerCreateFile(at url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }

    private static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func verify(archive: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20),
            !chunk.isEmpty
        {
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
        guard hex == downloadSHA256 else {
            throw AndroidError.checksumMismatch
        }
    }

    /// Streams the gzip tarball, writing only allowlisted entries
    /// into the bundle directory. Paths are rebuilt from the
    /// allowlist destination, never taken from the archive as-is.
    private static func extract(
        archive: URL,
        into bundle: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        let fileManager = FileManager.default
        let stream = try DecompressingTarSource(url: archive, format: .gzip)
        let reader = TarArchiveReader(source: stream)
        while let entry = try reader.nextEntry() {
            progress(stream.inputFraction)
            guard entry.isRegular,
                let relative = bundleDestination(forTarPath: entry.path)
            else {
                try reader.skipEntryData()
                continue
            }
            let destination = bundle.appendingPathComponent(relative)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            fileManagerCreateFile(at: destination)
            let handle = try FileHandle(forWritingTo: destination)
            var left = entry.size
            while left > 0 {
                let chunk = try reader.readEntryData(max: 1 << 20)
                if chunk.isEmpty { break }
                try handle.write(contentsOf: chunk)
                left -= UInt64(chunk.count)
            }
            try handle.close()
        }
        try reader.drainSource()
    }
}

/// One download at a time, bridged to async/await, mirroring
/// DockerPull's delegate. The finished file is moved out of the
/// system's temp location inside the delegate callback, the only
/// moment it is guaranteed to exist. On failure or cancellation the
/// system's resume data (when it produces any) is kept for the
/// caller to persist.
private final class AndroidDownloadDelegate: NSObject,
    URLSessionDownloadDelegate, @unchecked Sendable
{
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var destination: URL?
    private var response: HTTPURLResponse?
    private var task: URLSessionDownloadTask?
    private var progressHandler: (@Sendable (Int64) -> Void)?
    private var lastProgress = Date.distantPast
    private var producedResumeData: Data?

    var resumeData: Data? {
        lock.lock()
        defer { lock.unlock() }
        return producedResumeData
    }

    func download(
        session: URLSession,
        request: URLRequest,
        resumeData: Data?,
        to destination: URL,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task: URLSessionDownloadTask
                if let resumeData {
                    task = session.downloadTask(withResumeData: resumeData)
                } else {
                    task = session.downloadTask(with: request)
                }
                lock.lock()
                self.continuation = continuation
                self.destination = destination
                self.response = nil
                self.task = task
                self.progressHandler = progress
                self.lastProgress = .distantPast
                self.producedResumeData = nil
                lock.unlock()
                task.resume()
                if Task.isCancelled { cancelProducingResumeData() }
            }
        } onCancel: {
            cancelProducingResumeData()
        }
    }

    private func cancelProducingResumeData() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            lock.lock()
            if let data { producedResumeData = data }
            lock.unlock()
        })
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        let handler = progressHandler
        let now = Date()
        let due = now.timeIntervalSince(lastProgress) >= 0.1
            || totalBytesWritten >= PocketVMAndroid.downloadBytes
        if due { lastProgress = now }
        lock.unlock()
        if due { handler?(totalBytesWritten) }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let destination = self.destination
        response = downloadTask.response as? HTTPURLResponse
        lock.unlock()
        guard let destination else { return }
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            // Leave no file; didCompleteWithError resumes and the
            // caller's size gate reports the shortfall. The response
            // is kept so an HTTP error still maps correctly.
            try? FileManager.default.removeItem(at: destination)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let continuation = self.continuation
        let response = self.response ?? task.response as? HTTPURLResponse
        if let error {
            let info = (error as NSError).userInfo
            if let data = info[NSURLSessionDownloadTaskResumeData]
                as? Data
            {
                producedResumeData = data
            }
        }
        self.continuation = nil
        self.destination = nil
        self.response = nil
        self.task = nil
        self.progressHandler = nil
        lock.unlock()
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else if let response {
            continuation.resume(returning: response)
        } else {
            continuation.resume(
                throwing: PocketVMAndroid.AndroidError.http(0))
        }
    }
}
