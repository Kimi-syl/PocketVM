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
    static let downloadURL = URL(
        string: "https://github.com/imxieyi/Kernarium/releases/download/"
            + "andarium-1.3/"
            + "lineage24-mainline6.18-4k-20261214-los24-r39.tar.gz")!
    static let downloadBytes: Int64 = 1_096_384_375
    static let downloadSHA256 =
        "a582da30c0959f20a898adb488bb3ec63cd4c6ead4516b1ee4e8b30dbd9e483d"
    /// Peak free space asked for: the tarball plus the extracted
    /// bundle (system disk dominates), with headroom. The writable
    /// data disk is sparse and grows with use, so it is not reserved.
    static let requiredFreeBytes: Int64 = 4_200_000_000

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
        try await download(to: archive, progress: progress)
        progress(0.82, "Verifying SHA-256…")
        try verify(archive: archive)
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

    private static func download(
        to archive: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        var request = URLRequest(url: downloadURL)
        request.setValue(
            "PocketVM", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(
            for: request)
        if let http = response as? HTTPURLResponse,
            !(200..<300).contains(http.statusCode)
        {
            throw AndroidError.http(http.statusCode)
        }
        fileManagerCreateFile(at: archive)
        let handle = try FileHandle(forWritingTo: archive)
        defer { try? handle.close() }
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(1 << 20)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 20 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress(
                    0.8 * Double(received) / Double(downloadBytes),
                    "Downloading Android (\(megabytes(received)) / "
                        + "\(megabytes(downloadBytes)))…")
                try Task.checkCancellation()
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
        guard received == downloadBytes else {
            throw AndroidError.sizeMismatch(received)
        }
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
