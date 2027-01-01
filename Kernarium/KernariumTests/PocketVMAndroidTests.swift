// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

struct PocketVMAndroidTests {
    private let top = "lineage24-mainline6.18-4k-20261214-los24-r39"

    @Test
    func bundleDestinationKeepsOnlyBundleFiles() {
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/guest/system.img")
                == "guest/system.img")
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/guest/partition-layout.json")
                == "guest/partition-layout.json")
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/boot/kernel-command-line.txt")
                == "boot/kernel-command-line.txt")
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/release-manifest.json")
                == "release-manifest.json")
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/root/magisk.apk") == "root/magisk.apk")
        // Kernel/provenance/support trees stay out of the bundle.
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/kernel/vmlinux") == nil)
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/provenance/notes.json") == nil)
        #expect(
            PocketVMAndroid.bundleDestination(forTarPath: top) == nil)
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/guest/data.img") == nil)
        #expect(
            PocketVMAndroid.bundleDestination(
                forTarPath: "\(top)/../escape") == nil)
    }

    @Test
    func downloadProgressStaysInDownloadStage() {
        #expect(PocketVMAndroid.downloadProgress(received: 0) == 0)
        #expect(
            PocketVMAndroid.downloadProgress(
                received: PocketVMAndroid.downloadBytes / 2) == 0.4)
        #expect(
            PocketVMAndroid.downloadProgress(
                received: PocketVMAndroid.downloadBytes) == 0.8)
        // Overshoot (or a resumed task reporting past the pin) clamps.
        #expect(
            PocketVMAndroid.downloadProgress(
                received: PocketVMAndroid.downloadBytes * 2) == 0.8)
        #expect(PocketVMAndroid.downloadProgress(received: -1) == 0)
    }

    @Test
    func validatedDownloadSizeRequiresExactPin() throws {
        try PocketVMAndroid.validatedDownloadSize(
            PocketVMAndroid.downloadBytes)
        #expect(throws: PocketVMAndroid.AndroidError.self) {
            try PocketVMAndroid.validatedDownloadSize(
                PocketVMAndroid.downloadBytes - 1)
        }
        #expect(throws: PocketVMAndroid.AndroidError.self) {
            try PocketVMAndroid.validatedDownloadSize(0)
        }
    }

    @Test
    func resumeDataRoundTripsAndClears() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("resume.data")

        #expect(PocketVMAndroid.loadResumeData(at: url) == nil)
        PocketVMAndroid.storeResumeData(Data([1, 2, 3]), at: url)
        #expect(PocketVMAndroid.loadResumeData(at: url) == Data([1, 2, 3]))
        // Empty/nil clears, so a stale blob never resumes wrongly.
        PocketVMAndroid.storeResumeData(Data(), at: url)
        #expect(PocketVMAndroid.loadResumeData(at: url) == nil)
        PocketVMAndroid.storeResumeData(Data([4]), at: url)
        PocketVMAndroid.storeResumeData(nil, at: url)
        #expect(PocketVMAndroid.loadResumeData(at: url) == nil)
    }

    @Test
    func downloadMirrorsAreOrderedAndPinned() {
        #expect(!PocketVMAndroid.downloadURLs.isEmpty)
        #expect(
            PocketVMAndroid.downloadURL
                == PocketVMAndroid.downloadURLs[0])
        // No duplicate mirrors; every entry is HTTPS and serves
        // the same pinned tarball filename.
        #expect(
            Set(PocketVMAndroid.downloadURLs).count
                == PocketVMAndroid.downloadURLs.count)
        for url in PocketVMAndroid.downloadURLs {
            #expect(url.scheme == "https")
            #expect(
                url.lastPathComponent
                    == "lineage24-mainline6.18-4k-20261214-los24-r39.tar.gz")
        }
        // GitHub upstream stays as a fallback entry.
        #expect(
            PocketVMAndroid.downloadURLs.contains {
                $0.host == "github.com"
            })
    }

    @Test
    func corruptArchiveErrorsTriggerFreshRedownload() {
        #expect(
            PocketVMAndroid.isCorruptArchiveError(
                PocketVMAndroid.AndroidError.checksumMismatch))
        #expect(
            PocketVMAndroid.isCorruptArchiveError(
                PocketVMAndroid.AndroidError.sizeMismatch(1)))
        // Decode failure after SHA-256 verified is a decoder
        // bug, not download corruption: no re-download, and the
        // partial is kept for a decode retry.
        #expect(
            !PocketVMAndroid.isCorruptArchiveError(
                TarRootfs.TarError.corrupt(
                    "the gzip deflate stream does not decode.")))
        #expect(
            !PocketVMAndroid.isCorruptArchiveError(
                PocketVMAndroid.AndroidError.http(404)))
        // Legacy resume blobs are never resumed again.
        #expect(
            PocketVMAndroid.resumeDataName
                != PocketVMAndroid.legacyResumeDataName)
    }

    @Test
    func validateArchiveRejectsGarbageBeforeExtract() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".tar.gz")
        try Data(repeating: 0xAB, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: TarRootfs.TarError.self) {
            try PocketVMAndroid.validateArchive(archive: url)
        }
    }

    @Test
    func cleanupKeepsPartialAndStagingDeletesOnlyResumeBlobs() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        // Partial/log names are not dotfiles: visible in Documents.
        #expect(!PocketVMAndroid.partialName.hasPrefix("."))
        #expect(!PocketVMAndroid.logName.hasPrefix("."))
        for name in [PocketVMAndroid.partialName,
                     PocketVMAndroid.resumeDataName,
                     PocketVMAndroid.legacyResumeDataName] {
            try Data([1, 2, 3]).write(
                to: dir.appendingPathComponent(name))
        }
        let staging = dir.appendingPathComponent(
            PocketVMAndroid.stagingName, isDirectory: true)
        try fm.createDirectory(
            at: staging, withIntermediateDirectories: true)
        try Data([9]).write(
            to: staging.appendingPathComponent("keep-me"))
        PocketVMAndroid.cleanupArtifacts(documents: dir)
        // Only stale resume blobs are deleted. The partial (for
        // decode retry) and staging (not a partial) survive.
        #expect(fm.fileExists(
            atPath: dir.appendingPathComponent(
                PocketVMAndroid.partialName).path))
        #expect(fm.fileExists(
            atPath: staging.appendingPathComponent("keep-me").path))
        for name in [PocketVMAndroid.resumeDataName,
                     PocketVMAndroid.legacyResumeDataName] {
            #expect(!fm.fileExists(
                atPath: dir.appendingPathComponent(name).path))
        }
        let log = try String(
            contentsOf: dir.appendingPathComponent(
                PocketVMAndroid.logName), encoding: .utf8)
        #expect(log.contains("deleting stale resume blob"))
    }

    @Test
    func pinnedReleaseMatchesAcceptedBundleName() {
        #expect(PocketVMAndroid.bundleName == "Android.kern")
        #expect(
            RootfsImage.validatedFilename(PocketVMAndroid.bundleName)
                == PocketVMAndroid.bundleName)
        #expect(PocketVMAndroid.downloadBytes > 1_000_000_000)
        #expect(PocketVMAndroid.downloadSHA256.count == 64)
        #expect(
            PocketVMAndroid.requiredFreeBytes
                > PocketVMAndroid.downloadBytes)
    }

    @Test
    func androidToolsCommandsAndQueue() throws {
        #expect(PocketVMAndroidTools.isAPK(name: "app.apk"))
        #expect(PocketVMAndroidTools.isAPK(name: "APP.APK"))
        #expect(!PocketVMAndroidTools.isAPK(name: "notes.txt"))
        #expect(
            PocketVMAndroidTools.hostForwardSpec
                == "tcp:0.0.0.0:5555-5555")
        #expect(
            PocketVMAndroidTools.connectCommand()
                == "adb connect <iPad-IP>:5555")
        #expect(
            PocketVMAndroidTools.installCommand(apkName: "a b.apk")
                == "adb install -r \"a b.apk\"")
        #expect(
            PocketVMAndroidTools.pushCommand(fileName: "x.txt")
                == "adb push \"x.txt\" /sdcard/Download/")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("game.apk")
        try Data([1, 2, 3]).write(to: source)
        let copied = PocketVMAndroidTools.importFiles(
            [source], documents: dir)
        #expect(copied == ["game.apk"])
        let staged = PocketVMAndroidTools.sharedFiles(documents: dir)
        #expect(staged.map(\.name) == ["game.apk"])
        #expect(staged.first?.isAPK == true)
        #expect(staged.first?.size == 3)
        PocketVMAndroidTools.deleteSharedFile(
            name: "game.apk", documents: dir)
        #expect(
            PocketVMAndroidTools.sharedFiles(documents: dir).isEmpty)
    }
}
