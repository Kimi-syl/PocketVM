// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Android guest tools: a shared folder in Documents, an APK queue,
/// and adb over the LAN.
///
/// The guest has no virtiofs/9p share, so files move over adb: the
/// guest's adbd already listens on TCP 5555, but the runtime tells
/// it not to unless a host forward exists. Turning the toggle on
/// makes the next launch set `KERNARIUM_HOST_FORWARD` before any
/// view (see KernariumApp), which both creates the forward and
/// keeps adbd's TCP listener. The user still enables Developer
/// options + USB debugging in Android Settings and accepts the
/// authorization prompt once; after that `adb connect`, `adb
/// install` and `adb push` from a computer on the same Wi-Fi do
/// the work. Everything staged here lives in
/// `Documents/AndroidShared`, visible in Files/LiveContainer.
nonisolated enum PocketVMAndroidTools {
    static let sharedFolderName = "AndroidShared"
    static let adbPort: UInt16 = 5555
    /// UserDefaults key for the adb forward toggle. Read in
    /// KernariumApp.init, before the runtime can create its
    /// network, so a change applies from the next launch.
    static let adbEnabledKey = "pocketvm.android.adbForward.v1"

    /// SLiRP host-forward specification for adbd, bound on all
    /// interfaces so a computer on the same Wi-Fi can connect.
    /// Pure, for tests.
    static var hostForwardSpec: String {
        "tcp:0.0.0.0:\(adbPort)-\(adbPort)"
    }

    static func sharedFolder(documents: URL) -> URL {
        documents.appendingPathComponent(
            sharedFolderName, isDirectory: true)
    }

    /// Creates Documents/AndroidShared if missing and returns it.
    @discardableResult
    static func ensureSharedFolder(documents: URL) -> URL {
        let folder = sharedFolder(documents: documents)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        return folder
    }

    struct SharedFile: Identifiable, Equatable {
        let name: String
        let size: Int64
        let modified: Date?

        var id: String { name }
        var isAPK: Bool { PocketVMAndroidTools.isAPK(name: name) }
    }

    /// Whether a filename is an Android package. Pure, for tests.
    static func isAPK(name: String) -> Bool {
        name.lowercased().hasSuffix(".apk")
    }

    /// Files currently staged in the shared folder, APKs first.
    static func sharedFiles(documents: URL) -> [SharedFile] {
        let folder = ensureSharedFolder(documents: documents)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [
                .fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
            ])) ?? []
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
            ])
            guard values?.isDirectory != true else { return nil }
            return SharedFile(
                name: url.lastPathComponent,
                size: Int64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate)
        }.sorted {
            if $0.isAPK != $1.isAPK { return $0.isAPK }
            return $0.name.localizedStandardCompare($1.name)
                == .orderedAscending
        }
    }

    /// Copies picked files into the shared folder, replacing any
    /// same-named file. Returns the names copied; failures are
    /// logged and skipped so one bad pick never blocks the rest.
    @discardableResult
    static func importFiles(
        _ urls: [URL], documents: URL
    ) -> [String] {
        let folder = ensureSharedFolder(documents: documents)
        var copied: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let destination = folder.appendingPathComponent(
                url.lastPathComponent)
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(
                    at: url, to: destination)
                copied.append(url.lastPathComponent)
                PocketVMAndroid.log(
                    documents: documents,
                    "android shared import \(url.lastPathComponent) "
                        + "size=\(PocketVMAndroid.fileSize(destination))")
            } catch {
                PocketVMAndroid.log(
                    documents: documents,
                    "android shared import failed "
                        + "\(url.lastPathComponent): "
                        + error.localizedDescription)
            }
        }
        return copied
    }

    static func deleteSharedFile(name: String, documents: URL) {
        let url = sharedFolder(documents: documents)
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        PocketVMAndroid.log(
            documents: documents, "android shared delete \(name)")
    }

    // MARK: - adb commands (run on a computer on the same Wi-Fi)

    /// `adb connect` for this iPad. The address is the iPad's LAN
    /// address, which only the user/router knows, so it stays a
    /// placeholder in the copied text. Pure, for tests.
    static func connectCommand(ipadAddress: String = "<iPad-IP>") -> String {
        "adb connect \(ipadAddress):\(adbPort)"
    }

    /// Install one queued APK. Pure, for tests.
    static func installCommand(apkName: String) -> String {
        "adb install -r \"\(apkName)\""
    }

    /// Push one staged file into the guest's Download folder,
    /// where Android's Files app sees it. Pure, for tests.
    static func pushCommand(fileName: String) -> String {
        "adb push \"\(fileName)\" /sdcard/Download/"
    }
}
