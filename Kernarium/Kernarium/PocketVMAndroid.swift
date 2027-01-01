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
    /// Visible partial download in Documents: bytes are appended
    /// here in chunks as they arrive, so its growing size is the
    /// real download progress. Deleted on start and on failure.
    static let partialName = "android-download.partial.tar.gz"
    static let logName = "pocketvm.log"
    static let stagingName = ".pocketvm-android-staging"

    /// Deletes only the stale resume blobs from the old
    /// byte-loop downloader. The partial archive, the staging
    /// directory and any installed bundle/userdata are NEVER
    /// deleted here: a SHA-verified partial is reused for a
    /// decode retry without re-downloading, and staging may
    /// hold a previous extraction. (Deleting staging on a
    /// decode failure was the bug Kimi caught in the log:
    /// "deleting stale .pocketvm-android-staging size=64"
    /// while the real failure was in the decoder.)
    static func cleanupArtifacts(documents: URL) {
        let fm = FileManager.default
        for name in [resumeDataName, legacyResumeDataName] {
            let url = documents.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                log(documents: documents,
                    "deleting stale resume blob \(name) "
                        + "size=\(fileSize(url))")
                try? fm.removeItem(at: url)
            }
        }
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? Int64) ?? 0
    }

    /// Append one line to Documents/pocketvm.log (created
    /// immediately, visible in Files/LiveContainer).
    static func log(documents: URL, _ message: String) {
        let url = documents.appendingPathComponent(logName)
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] "
            + message + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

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

    /// Downloads (or reuses a verified partial), verifies and
    /// installs the Android bundle into Documents. An existing
    /// bundle's writable data disk is carried over, so
    /// re-downloading never wipes Android userdata.
    /// `progress` reports 0...1 and a stage label.
    ///
    /// Failure policy, by stage:
    /// - download/checksum/size failure: the partial bytes are
    ///   wrong, so only the partial file is deleted and the
    ///   download is retried fresh once per mirror.
    /// - decode/extract failure after SHA-256 verified: the
    ///   bytes are proven correct, so re-downloading cannot
    ///   help. The partial and staging are kept untouched and
    ///   the next attempt reuses the partial and retries the
    ///   decode only.
    static func install(
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let fileManager = FileManager.default
        log(documents: documents,
            "install start documents=\(documents.path)")
        cleanupArtifacts(documents: documents)
        let staging = documents.appendingPathComponent(
            stagingName, isDirectory: true)
        try fileManager.createDirectory(
            at: staging, withIntermediateDirectories: true)
        let archive = documents.appendingPathComponent(partialName)

        // Reuse a previous partial when it is already the exact
        // pinned archive: decode retry without re-downloading.
        var verified = false
        if fileSize(archive) == downloadBytes {
            progress(0.82, "Verifying existing download…")
            do {
                try verify(archive: archive)
                verified = true
                log(documents: documents,
                    "reusing verified partial \(partialName) "
                        + "size=\(fileSize(archive)); "
                        + "skipping download")
            } catch {
                log(documents: documents,
                    "existing partial failed verification "
                        + "(\(error.localizedDescription)); "
                        + "deleting partial only")
                try? fileManager.removeItem(at: archive)
            }
        } else if fileManager.fileExists(atPath: archive.path) {
            log(documents: documents,
                "existing partial size=\(fileSize(archive)) "
                    + "!= \(downloadBytes); deleting partial only")
            try? fileManager.removeItem(at: archive)
        }

        var lastError: Error?
        if !verified {
            mirrorLoop: for url in downloadURLs {
                for freshRetry in [false, true] {
                    do {
                        try await download(
                            from: url, to: archive,
                            documents: documents, progress: progress)
                        progress(0.82, "Verifying SHA-256…")
                        try verify(archive: archive)
                        verified = true
                        break mirrorLoop
                    } catch is CancellationError {
                        // Keep the partial: if it is incomplete the
                        // next attempt deletes it by size check;
                        // staging/userdata are never touched.
                        log(documents: documents,
                            "download cancelled; keeping partial "
                                + "size=\(fileSize(archive))")
                        throw CancellationError()
                    } catch {
                        lastError = error
                        log(documents: documents,
                            "download attempt failed: "
                                + "\(error.localizedDescription) "
                                + "partial size=\(fileSize(archive)); "
                                + "deleting partial only")
                        try? fileManager.removeItem(at: archive)
                        if freshRetry || !isCorruptArchiveError(error) {
                            break
                        }
                        progress(0, "Download damaged; downloading fresh…")
                    }
                }
            }
        }
        guard verified else {
            throw lastError ?? AndroidError.http(0)
        }
        log(documents: documents,
            "verified \(partialName) size=\(fileSize(archive))")
        progress(0.85, "Extracting Android bundle…")
        let bundle = staging.appendingPathComponent(
            bundleName, isDirectory: true)
        // Extract into a fresh bundle directory inside staging;
        // anything else in staging is left alone.
        try? fileManager.removeItem(at: bundle)
        do {
            try extract(archive: archive, into: bundle) { fraction in
                progress(
                    0.85 + 0.14 * fraction, "Extracting Android bundle…")
            }
        } catch {
            // Decode stage failure with SHA-verified bytes: keep
            // the partial and staging exactly as they are so the
            // next attempt retries decode without re-downloading
            // and the archive stays available for debugging.
            log(documents: documents,
                "decode/extract failed: \(error.localizedDescription); "
                    + "keeping partial size=\(fileSize(archive)) "
                    + "and staging for decode retry")
            throw error
        }
        guard GuestBundle.load(at: bundle) != nil else {
            log(documents: documents,
                "extracted bundle incomplete; keeping partial "
                    + "size=\(fileSize(archive)) and staging")
            throw AndroidError.incompleteBundle
        }
        // Success: free the tarball before the final move peaks.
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

    /// Whether an error means the downloaded bytes themselves
    /// are wrong (checksum/size), so deleting the partial and
    /// re-downloading fresh is the right retry. A gzip/tar
    /// decode error after SHA-256 verified is a decoder bug,
    /// not download corruption: it must not trigger a
    /// re-download or deletion. Pure.
    static func isCorruptArchiveError(_ error: Error) -> Bool {
        if let android = error as? AndroidError {
            switch android {
            case .checksumMismatch, .sizeMismatch: return true
            case .http, .incompleteBundle: return false
            }
        }
        return false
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

    /// Chunked streaming download: URLSession delivers Data
    /// chunks (never byte-by-byte), each chunk is appended to
    /// the visible partial file in Documents, and progress is
    /// bytes actually written to that file. No resume: every
    /// attempt starts from an empty partial.
    private static func download(
        from url: URL,
        to archive: URL,
        documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: archive)
        FileManager.default.createFile(atPath: archive.path, contents: nil)
        log(documents: documents,
            "download start url=\(url.absoluteString) "
                + "partial=\(archive.path) size=0")
        var request = URLRequest(url: url)
        request.setValue("PocketVM", forHTTPHeaderField: "User-Agent")
        let delegate = AndroidChunkDelegate(
            archive: archive, documents: documents, progress: progress)
        let session = URLSession(
            configuration: .default, delegate: delegate,
            delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let status = try await delegate.run(session: session, request: request)
        let written = fileSize(archive)
        log(documents: documents,
            "download finished http=\(status) partial size=\(written) "
                + "expected=\(downloadBytes)")
        guard (200..<300).contains(status) else {
            throw AndroidError.http(status)
        }
        try validatedDownloadSize(written)
        progress(
            downloadProgress(received: written),
            "Downloading Android (\(megabytes(written)) / "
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

/// Appends received chunks to the visible partial file.
/// Progress = bytes written to disk, logged every ~50 MB.
private final class AndroidChunkDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable
{
    private let archive: URL
    private let documents: URL
    private let progress: @Sendable (Double, String) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Error>?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var status = 0
    private var lastLogged: Int64 = 0
    private var lastProgress = Date.distantPast
    private var writeError: Error?

    init(
        archive: URL, documents: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) {
        self.archive = archive
        self.documents = documents
        self.progress = progress
    }

    func run(session: URLSession, request: URLRequest) async throws -> Int {
        handle = try FileHandle(forWritingTo: archive)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                lock.lock()
                self.continuation = continuation
                self.task = task
                lock.unlock()
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: { [weak self] in
            self?.task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        PocketVMAndroid.log(
            documents: documents,
            "response http=\(status) expectedContentLength="
                + "\(response.expectedContentLength)")
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        // One append per delivered chunk — chunked streaming,
        // never a per-byte loop.
        do {
            try handle?.write(contentsOf: data)
        } catch {
            writeError = error
            dataTask.cancel()
            return
        }
        written += Int64(data.count)
        let now = Date()
        if now.timeIntervalSince(lastProgress) >= 0.1
            || written >= PocketVMAndroid.downloadBytes
        {
            lastProgress = now
            progress(
                PocketVMAndroid.downloadProgress(received: written),
                "Downloading Android (\(written) / "
                    + "\(PocketVMAndroid.downloadBytes) bytes)…")
        }
        if written - lastLogged >= 50_000_000 {
            lastLogged = written
            PocketVMAndroid.log(
                documents: documents,
                "partial written=\(written) "
                    + "onDisk=\(PocketVMAndroid.fileSize(archive))")
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        PocketVMAndroid.log(
            documents: documents,
            "complete written=\(written) "
                + "onDisk=\(PocketVMAndroid.fileSize(archive)) "
                + "error=\(error?.localizedDescription ?? "none")")
        guard let continuation else { return }
        if let writeError {
            continuation.resume(throwing: writeError)
        } else if let error {
            if (error as? URLError)?.code == .cancelled,
                Task.isCancelled
            {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: error)
            }
        } else {
            continuation.resume(returning: status)
        }
    }
}
