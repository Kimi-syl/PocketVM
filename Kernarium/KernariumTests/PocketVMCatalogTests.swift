// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import Kernarium

struct PocketVMCatalogTests {
    @Test
    func catalogHasUniqueGuestsAndAgents() {
        #expect(PocketVM.guests.count == 6)
        #expect(PocketVM.agents.count == 5)
        #expect(Set(PocketVM.guests.map(\.id)).count == 6)
        #expect(Set(PocketVM.agents.map(\.id)).count == 5)
        #expect(
            Set(PocketVM.agents.map(\.id))
                == ["codex", "antigravity", "opencode", "t3", "dsh"]
        )
    }

    @Test
    func quickStartGuestFallsBackToRecommended() {
        #expect(PocketVM.quickStartGuest(id: "kali").id == "kali")
        #expect(PocketVM.quickStartGuest(id: "alpine").id == "alpine")
        // No remembered choice, or a stale one, lands on Debian.
        #expect(PocketVM.quickStartGuest(id: nil).id == "debian")
        #expect(PocketVM.quickStartGuest(id: "gone").id == "debian")
        #expect(PocketVM.quickStartGuest(id: nil).recommended)
    }

    @Test
    func guestFilenamesMatchDockerPullNaming() throws {
        let expected = [
            "alpine": "library-alpine-latest.docker.tar",
            "debian": "library-debian-trixie-slim.docker.tar",
            "ubuntu": "library-ubuntu-24.04.docker.tar",
            "fedora": "library-fedora-latest.docker.tar",
            "arch": "pkgforge-archlinux-aarch64.docker.tar",
            "kali": "kalilinux-kali-rolling-latest.docker.tar",
        ]
        for guest in PocketVM.guests {
            #expect(guest.filename == expected[guest.id])
            let reference = try DockerPull.parseReference(guest.image)
            #expect(guest.filename == "\(reference.guestBaseName).docker.tar")
            #expect(guest.memoryMiB >= 1024)
            #expect(guest.overlayGiB >= 4)
            #expect(guest.downloadBytes > 0)
        }
        #expect(PocketVM.guest(id: "arch")?.community == true)
        #expect(PocketVM.guest(id: "debian")?.recommended == true)
    }

    @Test
    func alpineBlocksGlibcOnlyAgents() throws {
        let alpine = try #require(PocketVM.guest(id: "alpine"))
        let debian = try #require(PocketVM.guest(id: "debian"))
        for id in ["antigravity", "t3", "dsh"] {
            let agent = try #require(PocketVM.agent(id: id))
            #expect(
                PocketVM.compatibility(guest: alpine, agent: agent).isBlocked
            )
            #expect(
                !PocketVM.compatibility(guest: debian, agent: agent).isBlocked
            )
        }
        for id in ["codex", "opencode"] {
            let agent = try #require(PocketVM.agent(id: id))
            #expect(
                !PocketVM.compatibility(guest: alpine, agent: agent).isBlocked
            )
        }
        let installable = PocketVM.installableAgents(
            guest: alpine,
            selected: ["codex", "antigravity", "opencode", "t3", "dsh"]
        )
        #expect(installable.map(\.id) == ["codex", "opencode"])
    }

    @Test
    func selectionPersistsPerGuest() {
        let suite = "pocketvm-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        PocketVMSelection.save(
            ["t3", "codex"], guestID: "debian", defaults: defaults
        )
        #expect(
            PocketVMSelection.selected(guestID: "debian", defaults: defaults)
                == ["codex", "t3"]
        )
        #expect(
            PocketVMSelection.selected(guestID: "alpine", defaults: defaults)
                .isEmpty
        )
    }

    @Test
    func setupScriptPinsVersionsAndRetries() {
        let script = PocketVM.agentSetupScript
        #expect(script.hasPrefix("#!/bin/sh"))
        for needle in [
            "CODEX_RELEASE=0.180.0",
            "https://chatgpt.com/codex/install.sh",
            "releases.openai.com/codex/releases/0.180.0",
            "codex-package_SHA256SUMS",
            "codex.last-error",
            "codex --version:",
            "https://antigravity.google/cli/install.sh",
            "--version 2.6.7",
            "T3CODE_VERSION=0.1.18",
            "t3 serve --host 0.0.0.0 --port 3773 --no-browser",
            "@deepseek-ai/dsh@0.3.0-rc.2",
            "node-v24.22.3-linux-arm64",
            "6e51a2ada00f0011cc266f65d98922b403d7ad88f809ca2aa615a5fe1ce6e86c",
            ".installed",
            "retry on next boot",
            "uml-agent install|update|remove|status",
            "/var/log/pocketvm-agents.log",
        ] {
            #expect(script.contains(needle), "script is missing \(needle)")
        }
    }

    @Test
    func existingGuestCommandCarriesHelperAndSelection() throws {
        let debian = try #require(PocketVM.guest(id: "debian"))
        let agents = PocketVM.installableAgents(
            guest: debian, selected: ["codex", "t3"]
        )
        let command = PocketVM.existingGuestSetupCommand(
            guest: debian, agents: agents
        )
        #expect(command.contains("base64 -d"))
        #expect(command.contains("/usr/local/libexec/pocketvm-agent-setup"))
        #expect(command.hasSuffix("uml-agent install codex t3"))
    }

    @Test
    func storageEstimateCoversDownloadAndAgents() throws {
        let debian = try #require(PocketVM.guest(id: "debian"))
        let bare = PocketVM.requiredFreeBytes(guest: debian, agents: [])
        let loaded = PocketVM.requiredFreeBytes(
            guest: debian, agents: PocketVM.agents
        )
        #expect(bare > debian.downloadBytes * 2)
        #expect(loaded > bare + 400_000_000)
    }

    // MARK: - Archive injection

    private func makeGuestArchive(in directory: URL) throws -> String {
        let manifest = try JSONSerialization.data(withJSONObject: [[
            "Config": "config.json",
            "RepoTags": ["debian:trixie-slim"],
            "Layers": ["0/layer.tar", "1/layer.tar"],
        ]])
        var tar = TarBuilder()
        tar.appendFile("manifest.json", data: manifest, mode: 0o644)
        tar.appendFile("config.json", data: Data("{}".utf8), mode: 0o644)
        tar.appendDirectory("kernarium")
        tar.appendFile(
            "kernarium/layers.list",
            data: Data("0/layer.tar gz\n1/layer.tar none\n".utf8),
            mode: 0o644
        )
        tar.appendDirectory("0")
        tar.appendFile(
            "0/layer.tar", data: Data("first".utf8), mode: 0o644
        )
        tar.appendDirectory("1")
        tar.appendFile(
            "1/layer.tar", data: Data("second".utf8), mode: 0o644
        )
        let filename = "library-debian-trixie-slim.docker.tar"
        try tar.finish().write(
            to: directory.appendingPathComponent(filename)
        )
        return filename
    }

    @Test
    func injectionAppendsLayerAndUpdatesManifests() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pocketvm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let filename = try makeGuestArchive(in: directory)
        let debian = try #require(PocketVM.guest(id: "debian"))
        let agents = PocketVM.installableAgents(
            guest: debian, selected: ["codex", "t3"]
        )

        try PocketVMArchive.inject(
            guest: debian, agents: agents,
            filename: filename, documents: directory
        )
        // A second injection replaces the layer instead of stacking it.
        try PocketVMArchive.inject(
            guest: debian, agents: agents,
            filename: filename, documents: directory
        )

        let url = directory.appendingPathComponent(filename)
        let entries = try PocketVMArchive.readEntries(url)
        let names = entries.map(\.name)
        #expect(names.filter { $0 == PocketVMArchive.layerPath }.count == 1)
        #expect(names.contains("0/layer.tar"))
        #expect(names.contains("1/layer.tar"))
        #expect(names.last == PocketVMArchive.layerPath)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func contents(_ name: String) throws -> Data {
            let entry = try #require(entries.first { $0.name == name })
            try handle.seek(toOffset: entry.headerOffset + 512)
            return try #require(
                try handle.read(upToCount: Int(entry.size))
            )
        }
        let layers = try PocketVMArchive.manifestLayerPaths(
            contents("manifest.json")
        )
        #expect(layers == ["0/layer.tar", "1/layer.tar", "pocketvm/layer.tar"])
        let list = String(
            decoding: try contents("kernarium/layers.list"), as: UTF8.self
        )
        #expect(list.contains("0/layer.tar gz"))
        #expect(list.hasSuffix("pocketvm/layer.tar none\n"))

        // The injected rootfs layer carries helper, selection and the
        // T3 service, and nothing for unselected agents.
        let layerURL = directory.appendingPathComponent("layer.tar")
        try contents(PocketVMArchive.layerPath).write(to: layerURL)
        let layerEntries = try PocketVMArchive.readEntries(layerURL)
        let layerNames = layerEntries.map(\.name)
        #expect(layerNames.contains("usr/local/libexec/pocketvm-agent-setup"))
        #expect(layerNames.contains("usr/local/bin/uml-agent"))
        #expect(layerNames.contains("etc/pocketvm/agents.list"))
        #expect(
            layerNames.contains("etc/kernarium/services/pocketvm-agents.conf")
        )
        #expect(
            layerNames.contains(
                "etc/kernarium/services/enabled.d/pocketvm-agents")
        )
        #expect(
            layerNames.contains("etc/kernarium/services/pocketvm-t3.conf")
        )
        let setup = try #require(layerEntries.first {
            $0.name == "usr/local/libexec/pocketvm-agent-setup"
        })
        #expect(setup.mode == 0o755)
    }

    @Test
    func injectionRejectsMalformedArchive() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pocketvm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let filename = "broken.docker.tar"
        try Data("not a tar".utf8).write(
            to: directory.appendingPathComponent(filename)
        )
        let debian = try #require(PocketVM.guest(id: "debian"))
        #expect(throws: (any Error).self) {
            try PocketVMArchive.inject(
                guest: debian, agents: [],
                filename: filename, documents: directory
            )
        }
        // The original file is untouched after a failed injection.
        let data = try Data(
            contentsOf: directory.appendingPathComponent(filename)
        )
        #expect(data == Data("not a tar".utf8))
    }

    @Test
    func layersListUpdateIsIdempotent() {
        let once = PocketVMArchive.updatedLayersList("0/layer.tar gz\n")
        let twice = PocketVMArchive.updatedLayersList(once)
        #expect(once == twice)
        #expect(once == "0/layer.tar gz\npocketvm/layer.tar none\n")
    }
}
