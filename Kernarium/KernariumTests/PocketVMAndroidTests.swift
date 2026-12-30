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
}
