// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Loopback-only forwarding for common dev/agent ports. The guest
/// server binds its own port; the runtime forwards the same iPad
/// loopback port to it, so UIs are reachable from this device only,
/// never the LAN (`external = 0` on every forward).
enum PocketVMForward {
    /// T3 Code, DeepSeek Harness, Vite, Ollama and the usual dev
    /// servers. Forwarding a port nothing listens on yet is harmless:
    /// connections refuse until a guest service binds it.
    static let commonPorts: [UInt16] = [
        3000, 3080, 3773, 5173, 8000, 8080, 8888, 11434,
    ]
    static let t3Port: UInt16 = 3773
    static let t3URL = URL(string: "http://127.0.0.1:3773")!

    struct Status: Equatable {
        var active: [UInt16] = []
        var failed: [String] = []

        var summary: String {
            var parts = [
                "loopback forwards: "
                    + active.map { "127.0.0.1:\($0)" }.joined(separator: ", ")
            ]
            if !failed.isEmpty {
                parts.append("failed: " + failed.joined(separator: "; "))
            }
            return parts.joined(separator: " · ")
        }
    }

    /// Adds any missing common forwards and enables forwarding.
    /// One port failing (already in use, conflicting manual forward)
    /// never blocks the others or booting; it is reported in the
    /// returned status. Existing forwards are left untouched.
    @discardableResult
    static func ensureCommon() -> Status {
        var status = Status()
        var states = [kernarium_runtime_port_forward_state](
            repeating: kernarium_runtime_port_forward_state(),
            count: 64
        )
        let count = kernarium_runtime_loader_port_forward_states(
            &states, states.count
        )
        let existing = count > 0
            ? Array(states.prefix(min(Int(count), states.count))) : []
        for port in commonPorts {
            if existing.contains(where: {
                $0.forward.host_port == port && $0.forward.guest_port == port
                    && $0.forward.enabled != 0 && $0.forward.external == 0
            }) {
                status.active.append(port)
                continue
            }
            if existing.contains(where: { $0.forward.host_port == port }) {
                status.failed.append(
                    "\(port) already forwarded differently; left as-is")
                continue
            }
            var forward = kernarium_runtime_port_forward()
            forward.id = UInt64(port)
            forward.host_port = port
            forward.guest_port = port
            forward.protocols = UInt8(KERNARIUM_RUNTIME_PORT_FORWARD_TCP)
            forward.enabled = 1
            forward.external = 0
            let result = kernarium_runtime_loader_set_port_forwards(
                nil, &forward, nil
            )
            if result == 0 {
                status.active.append(port)
            } else {
                status.failed.append("\(port) setup returned \(result)")
            }
        }
        let enabled = kernarium_runtime_loader_enable_port_forwarding(1)
        if enabled != 0 {
            status.failed.append("enabling forwarding returned \(enabled)")
        }
        return status
    }

    /// Active loopback forwards, for display.
    static func activePorts() -> [UInt16] {
        var states = [kernarium_runtime_port_forward_state](
            repeating: kernarium_runtime_port_forward_state(),
            count: 64
        )
        let count = kernarium_runtime_loader_port_forward_states(
            &states, states.count
        )
        guard count > 0 else { return [] }
        return states.prefix(min(Int(count), states.count))
            .filter { $0.forward.enabled != 0 && $0.forward.external == 0 }
            .map(\.forward.host_port)
            .sorted()
    }
}

/// Backwards-compatible name for the T3 forward.
enum PocketVMT3Forward {
    static let port = PocketVMForward.t3Port
    static let url = PocketVMForward.t3URL

    /// Ensures the common forwards (3773 included); returns an error
    /// description only when 3773 itself is not in place.
    static func ensure() -> String? {
        let status = PocketVMForward.ensureCommon()
        if status.active.contains(port) { return nil }
        return status.failed.first { $0.hasPrefix("\(port) ") }
            ?? status.failed.first
            ?? "127.0.0.1:\(port) forward is not active"
    }
}

/// The PocketVM store: a quick-start dropdown picks one Linux guest
/// and only that guest's summary and actions show; coding agents sit
/// behind a collapsed disclosure. Downloading pulls the public
/// arm64 image through `DockerPull`, appends the PocketVM setup
/// layer, and applies the catalog RAM/disk preset to a fresh guest.
/// Agents install inside the guest on first boot and keep sign-in
/// state in its overlay.
struct PocketVMStoreView: View {
    let documents: URL
    let runningFilename: String?
    let boot: (String) -> Void
    let onChanged: () -> Void

    @AppStorage("pocketvm.quickStartGuest.v1")
    private var quickStartGuestID = "debian"
    @State private var agentsExpanded = false
    @State private var selections: [String: Set<String>] = [:]
    @State private var busyGuestID: String?
    @State private var progress: Double = 0
    @State private var stage = ""
    @State private var messages: [String: String] = [:]
    @State private var errors: [String: String] = [:]
    @State private var refreshID = 0
    @State private var confirmGuest: PocketVM.Guest?
    @State private var confirmAction: ConfirmAction?
    @State private var downloadTask: Task<Void, Never>?
    @State private var androidBusy = false
    @State private var androidProgress: Double = 0
    @State private var androidStage = ""
    @State private var androidMessage: String?
    @State private var androidError: String?
    @State private var confirmAndroidDelete = false
    @State private var androidToolsExpanded = false
    @AppStorage(PocketVMAndroidTools.adbEnabledKey)
    private var androidADBEnabled = false
    @State private var showingAndroidImporter = false
    @State private var androidSharedFiles: [PocketVMAndroidTools.SharedFile] = []

    enum ConfirmAction {
        case redownload
        case delete
    }

    private var quickStartGuest: PocketVM.Guest {
        PocketVM.quickStartGuest(id: quickStartGuestID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            guestPicker
            guestCard(quickStartGuest)
            Divider()
            androidCard
        }
        .id(refreshID)
        .onAppear { loadSelections() }
        .onChange(of: quickStartGuestID) { _, _ in
            // A fresh guest starts simple again: agents collapsed.
            agentsExpanded = false
        }
        .confirmationDialog(
            confirmTitle,
            isPresented: Binding(
                get: { confirmGuest != nil },
                set: { if !$0 { confirmGuest = nil; confirmAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let guest = confirmGuest, let action = confirmAction {
                Button(
                    action == .delete ? "Delete guest" : "Re-download",
                    role: .destructive
                ) {
                    confirmGuest = nil
                    confirmAction = nil
                    switch action {
                    case .delete: delete(guest)
                    case .redownload: download(guest)
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                confirmGuest = nil
                confirmAction = nil
            }
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmTitle: String {
        guard let guest = confirmGuest else { return "" }
        return confirmAction == .delete
            ? "Delete \(guest.name)?" : "Re-download \(guest.name)?"
    }

    private var confirmMessage: String {
        switch confirmAction {
        case .delete:
            "This removes the guest image file. Its overlay disk is "
                + "kept (delete it separately under Overlay disks), "
                + "so agent sign-in state is not silently destroyed."
        case .redownload:
            "The image is pulled again and replaced. If the new "
                + "archive differs, the guest overlay — including "
                + "installed agents and sign-in state — is reset on "
                + "next boot. Snapshot first if that state matters."
        case nil:
            ""
        }
    }

    // MARK: - Quick-start guest picker

    /// Dropdown for the quick-start guest. The catalog stays behind
    /// this menu; only the chosen guest's card shows below it.
    private var guestPicker: some View {
        Menu {
            Picker("Guest", selection: $quickStartGuestID) {
                ForEach(PocketVM.guests) { guest in
                    Text(menuLabel(guest)).tag(guest.id)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text("Guest")
                    .foregroundStyle(.secondary)
                Text(quickStartGuest.name)
                    .fontWeight(.semibold)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(busyGuestID != nil)
        .accessibilityIdentifier("pocketvmGuestPicker")
        .accessibilityLabel("Quick-start guest")
        .accessibilityValue(quickStartGuest.name)
    }

    private func menuLabel(_ guest: PocketVM.Guest) -> String {
        var label = guest.name
        if guest.recommended {
            label += " · Recommended"
        }
        if guest.community {
            label += " · Community"
        }
        if runningFilename == guest.filename {
            label += " · Running"
        } else if isInstalled(guest) {
            label += " · Installed"
        }
        return label
    }

    // MARK: - Guest card

    @ViewBuilder
    private func guestCard(_ guest: PocketVM.Guest) -> some View {
        let installed = isInstalled(guest)
        let selected = PocketVM.installableAgents(
            guest: guest, selected: selection(guest)
        )
        let needed = PocketVM.requiredFreeBytes(
            guest: guest, agents: selected
        )
        let available = PocketVM.availableBytes(documents: documents)
        let shortOnSpace = available.map { $0 < needed } ?? false
        let busy = busyGuestID == guest.id
        let running = runningFilename == guest.filename

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(guest.name)
                    .font(.headline)
                if guest.recommended {
                    badge("Recommended", color: .green)
                }
                if guest.community {
                    badge("Community image", color: .orange)
                }
                Spacer()
                if running {
                    badge("Running", color: .blue)
                } else if installed {
                    badge("Installed", color: .green)
                }
            }
            Text(guest.purpose)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(
                "\(guest.image) · download \(guest.downloadLabel) · "
                    + "rootfs \(guest.installedLabel) · "
                    + "\(guest.memoryMiB / 1024) GB RAM · "
                    + "\(guest.overlayGiB) GB overlay (sparse)"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            DisclosureGroup(isExpanded: $agentsExpanded) {
                agentToggles(guest)
                    .padding(.top, 4)
            } label: {
                HStack(spacing: 6) {
                    Text("Coding agents")
                        .font(.subheadline.weight(.semibold))
                    Text(
                        selected.isEmpty
                            ? "None"
                            : selected.map(\.name)
                                .joined(separator: ", ")
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            .accessibilityIdentifier("pocketvmAgentsDisclosure")

            if busy {
                ProgressView(value: progress)
                    .accessibilityIdentifier("pocketvmProgress-\(guest.id)")
                Text(stage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let message = messages[guest.id] {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
            if let error = errors[guest.id] {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if !installed, let available {
                Text(
                    "Needs about \(bytes(needed)) free; "
                        + "\(bytes(available)) available."
                )
                .font(.caption)
                .foregroundStyle(shortOnSpace ? .red : .secondary)
            }

            HStack(spacing: 8) {
                if busy {
                    Button("Cancel", role: .cancel) {
                        downloadTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pocketvmCancel-\(guest.id)")
                } else if !installed {
                    Button("Download & prepare") { download(guest) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busyGuestID != nil || shortOnSpace)
                        .accessibilityIdentifier(
                            "pocketvmDownload-\(guest.id)")
                } else {
                    if !running {
                        Button(runningFilename == nil ? "Boot" : "Switch") {
                            bootGuest(guest)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("pocketvmBoot-\(guest.id)")
                    }
                    if selected.contains(where: { $0.id == "t3" }) {
                        Button("Open T3") { openT3(guest) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(
                                "pocketvmOpenT3-\(guest.id)")
                    }
                    Menu("More") {
                        Button("Prepare agents (snippet)") {
                            prepareExisting(guest)
                        }
                        Button("Re-download…", role: .destructive) {
                            confirmGuest = guest
                            confirmAction = .redownload
                        }
                        .disabled(running)
                        Button("Delete guest…", role: .destructive) {
                            confirmGuest = guest
                            confirmAction = .delete
                        }
                        .disabled(running)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pocketvmMore-\(guest.id)")
                }
            }
            if installed, selected.contains(where: { $0.id == "t3" }) {
                Text(
                    "T3 web UI: \(PocketVMT3Forward.url.absoluteString) "
                        + "while this guest runs. First time, run "
                        + "`t3 pair` in the console for the pairing code."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if running {
                Text(
                    "Loopback forwards (this device only): "
                        + PocketVMForward.commonPorts
                            .map { "127.0.0.1:\($0)" }
                            .joined(separator: ", ")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func agentToggles(_ guest: PocketVM.Guest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(PocketVM.agents) { agent in
                let compatibility = PocketVM.compatibility(
                    guest: guest, agent: agent
                )
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(
                        isOn: Binding(
                            get: { selection(guest).contains(agent.id) },
                            set: { setSelected($0, guest: guest, agent: agent) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(
                                "\(agent.name) · +\(agent.downloadLabel)"
                            )
                            .font(.subheadline)
                            Text(agent.purpose)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(compatibility.isBlocked || busyGuestID != nil)
                    .accessibilityIdentifier(
                        "pocketvmAgent-\(guest.id)-\(agent.id)")
                    if let note = compatibility.message {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(
                                compatibility.isBlocked ? .red : .orange
                            )
                    }
                }
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    // MARK: - Selection state

    private func loadSelections() {
        guard selections.isEmpty else { return }
        let saved = PocketVMSelection.all()
        for guest in PocketVM.guests {
            if let ids = saved[guest.id] {
                selections[guest.id] = Set(ids)
            } else {
                selections[guest.id] = ["codex", "opencode"]
            }
        }
    }

    private func selection(_ guest: PocketVM.Guest) -> Set<String> {
        selections[guest.id] ?? ["codex", "opencode"]
    }

    private func setSelected(
        _ on: Bool, guest: PocketVM.Guest, agent: PocketVM.Agent
    ) {
        var current = selection(guest)
        if on {
            current.insert(agent.id)
        } else {
            current.remove(agent.id)
        }
        selections[guest.id] = current
        PocketVMSelection.save(current, guestID: guest.id)
    }

    private func isInstalled(_ guest: PocketVM.Guest) -> Bool {
        FileManager.default.fileExists(
            atPath: documents.appendingPathComponent(guest.filename).path
        )
    }

    // MARK: - Actions

    private func download(_ guest: PocketVM.Guest) {
        guard busyGuestID == nil else { return }
        let agents = PocketVM.installableAgents(
            guest: guest, selected: selection(guest)
        )
        let needed = PocketVM.requiredFreeBytes(guest: guest, agents: agents)
        if let available = PocketVM.availableBytes(documents: documents),
            available < needed
        {
            errors[guest.id] =
                "Not enough free space: needs about \(bytes(needed)), "
                + "only \(bytes(available)) available. Free space "
                + "or untick agents (T3 and DSH are the big ones)."
            return
        }
        errors[guest.id] = nil
        messages[guest.id] = nil
        busyGuestID = guest.id
        progress = 0
        stage = "Starting…"
        let documents = documents
        downloadTask = Task { @MainActor in
            defer {
                busyGuestID = nil
                downloadTask = nil
                refreshID += 1
                onChanged()
            }
            do {
                let reference = try DockerPull.parseReference(guest.image)
                let filename = try await DockerPull.pull(
                    reference: reference, documents: documents
                ) { fraction, text in
                    Task { @MainActor in
                        progress = fraction * 0.9
                        stage = text
                    }
                }
                try Task.checkCancellation()
                stage = "Preparing coding agents…"
                progress = 0.93
                try await Task.detached(priority: .userInitiated) {
                    try PocketVMArchive.inject(
                        guest: guest, agents: agents,
                        filename: filename, documents: documents
                    )
                }.value
                applyPresetIfFresh(guest, filename: filename)
                progress = 1
                stage = "Done"
                messages[guest.id] = agents.isEmpty
                    ? "Downloaded. Boot it, or tick agents and use "
                        + "Prepare agents."
                    : "Downloaded. Boot it; "
                        + agents.map(\.name).joined(separator: ", ")
                        + " install on first boot. Then sign in: "
                        + agents.map(\.signIn).joined(separator: " · ")
            } catch is CancellationError {
                errors[guest.id] =
                    "Cancelled. Any previous guest file is untouched."
            } catch {
                errors[guest.id] = error.localizedDescription
            }
        }
    }

    /// Catalog RAM/disk preset for a guest with no settings yet; an
    /// existing guest keeps whatever the user chose.
    private func applyPresetIfFresh(
        _ guest: PocketVM.Guest, filename: String
    ) {
        guard GuestSettings.all()[filename] == nil else { return }
        GuestSettings(
            guestMemoryMiB: guest.memoryMiB,
            overlaySizeGiB: guest.overlayGiB
        ).save(filename: filename)
    }

    private func bootGuest(_ guest: PocketVM.Guest) {
        let agents = PocketVM.installableAgents(
            guest: guest, selected: selection(guest)
        )
        let forwards = PocketVMForward.ensureCommon()
        if !forwards.failed.isEmpty {
            messages[guest.id] =
                "Booting; some loopback forwards failed: "
                + forwards.failed.joined(separator: "; ")
        }
        boot(guest.filename)
    }

    private func openT3(_ guest: PocketVM.Guest) {
        if runningFilename != guest.filename {
            messages[guest.id] =
                "Boot this guest first; T3 serves while it runs at "
                + PocketVMT3Forward.url.absoluteString
            return
        }
        if let problem = PocketVMT3Forward.ensure() {
            errors[guest.id] =
                "T3 forwarding failed (\(problem)). In the console: "
                + "uml-agent status"
            return
        }
        UIApplication.shared.open(PocketVMT3Forward.url)
    }

    /// For a guest downloaded before PocketVM (or with a different
    /// selection): a one-time console command that installs the
    /// helper and the selected agents without touching the archive
    /// or overlay. Copied to the clipboard and saved as a snippet.
    private func prepareExisting(_ guest: PocketVM.Guest) {
        let agents = PocketVM.installableAgents(
            guest: guest, selected: selection(guest)
        )
        guard !agents.isEmpty else {
            agentsExpanded = true
            errors[guest.id] = "Tick at least one agent first."
            return
        }
        let command = PocketVM.existingGuestSetupCommand(
            guest: guest, agents: agents
        )
        UIPasteboard.general.string = command
        let store = CommandSnippetStore()
        let title = "PocketVM agents (\(guest.name))"
        let existing = store.custom.first { $0.title == title }
        store.upsert(CustomCommandSnippet(
            id: existing?.id ?? UUID(), title: title, command: command
        ))
        errors[guest.id] = nil
        messages[guest.id] =
            "Setup command copied and saved as the snippet "
            + "“\(title)”. Boot the guest and run it once in the "
            + "console; sign-in state stays in the overlay."
    }

    private func delete(_ guest: PocketVM.Guest) {
        do {
            try FileManager.default.removeItem(
                at: documents.appendingPathComponent(guest.filename)
            )
            GuestSettings.remove(filename: guest.filename)
            messages[guest.id] =
                "Guest image deleted; overlay disk kept."
            errors[guest.id] = nil
        } catch {
            errors[guest.id] = error.localizedDescription
        }
        refreshID += 1
        onChanged()
    }

    // MARK: - Android guest (Andarium merge)

    /// Android lives in the same app and store as the Linux guests:
    /// the accepted LineageOS release is downloaded on demand and
    /// assembled into `Android.kern`. Booting it uses the Android
    /// runtime flavour; switching between Android and Linux needs
    /// an app relaunch (one flavour latches per process), and the
    /// launcher saves the other guest as the next auto-boot.
    @ViewBuilder
    private var androidCard: some View {
        let installed = PocketVMAndroid.isInstalled(documents: documents)
        let running = runningFilename == PocketVMAndroid.bundleName
        let available = PocketVM.availableBytes(documents: documents)
        let shortOnSpace = available.map {
            $0 < PocketVMAndroid.requiredFreeBytes
        } ?? false

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(PocketVMAndroid.displayName)
                    .font(.headline)
                badge("Android", color: .teal)
                Spacer()
                if running {
                    badge("Running", color: .blue)
                } else if installed {
                    badge("Installed", color: .green)
                }
            }
            Text(
                "Full Android guest in this app (the Andarium system "
                    + "image, fetched on demand). First boot creates "
                    + "its data disk and takes a few minutes."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            Text(
                "download \(bytes(PocketVMAndroid.downloadBytes)) · "
                    + "needs about "
                    + "\(bytes(PocketVMAndroid.requiredFreeBytes)) free"
                    + (available.map { " · \(bytes($0)) available" } ?? "")
            )
            .font(.caption)
            .foregroundStyle(shortOnSpace && !installed ? .red : .secondary)
            if shortOnSpace, !installed {
                Text(
                    "Not enough free space for Android. Free up space "
                        + "first — the download alone is over 1 GB."
                )
                .font(.caption)
                .foregroundStyle(.red)
            }
            if androidBusy {
                ProgressView(value: androidProgress)
                    .accessibilityIdentifier("pocketvmAndroidProgress")
                Text(androidStage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let androidMessage {
                Text(androidMessage)
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
            if let androidError {
                Text(androidError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                if androidBusy {
                    Button("Cancel", role: .cancel) {
                        downloadTask?.cancel()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pocketvmAndroidCancel")
                } else if !installed {
                    Button("Download Android") { downloadAndroid() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busyGuestID != nil || shortOnSpace)
                        .accessibilityIdentifier("pocketvmAndroidDownload")
                } else {
                    if !running {
                        Button(runningFilename == nil ? "Boot Android" : "Switch to Android") {
                            boot(PocketVMAndroid.bundleName)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("pocketvmAndroidBoot")
                    }
                    Menu("More") {
                        Button("Re-download…") { downloadAndroid() }
                            .disabled(running)
                        Button("Delete Android…", role: .destructive) {
                            confirmAndroidDelete = true
                        }
                        .disabled(running)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pocketvmAndroidMore")
                }
            }
            Text(
                "Android and Linux use different runtimes: switching "
                    + "between them relaunches PocketVM, and the guest "
                    + "you picked boots automatically after relaunch."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if installed {
                DisclosureGroup(isExpanded: $androidToolsExpanded) {
                    androidTools
                        .padding(.top, 4)
                } label: {
                    Text("Android tools — APKs, files, adb")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityIdentifier("pocketvmAndroidToolsDisclosure")
            }
        }
        .fileImporter(
            isPresented: $showingAndroidImporter,
            allowedContentTypes: [.data, .item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                let copied = PocketVMAndroidTools.importFiles(
                    urls, documents: documents)
                androidMessage = copied.isEmpty
                    ? nil
                    : "Staged in AndroidShared: "
                        + copied.joined(separator: ", ")
                reloadAndroidShared()
            case .failure(let error):
                androidError = error.localizedDescription
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(
            "Delete Android?",
            isPresented: $confirmAndroidDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Android and its data", role: .destructive) {
                deleteAndroid()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This removes the Android system image and its data "
                    + "disk (apps and userdata). Linux guests are "
                    + "untouched."
            )
        }
    }

    /// APK queue, shared folder and adb. Files stage in
    /// Documents/AndroidShared (visible in Files); adb moves them
    /// into the guest, since it has no shared-folder mount.
    @ViewBuilder
    private var androidTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("adb over Wi-Fi (port 5555)", isOn: $androidADBEnabled)
                .accessibilityIdentifier("pocketvmAndroidADBToggle")
                .onChange(of: androidADBEnabled) { _, value in
                    PocketVMAndroid.log(
                        documents: documents,
                        "android adb forward toggle \(value ? "on" : "off")"
                            + " (applies next launch)")
                    androidMessage = value
                        ? "adb forward on from next launch. Relaunch "
                            + "PocketVM, boot Android, then enable "
                            + "Developer options + USB debugging in "
                            + "Android Settings."
                        : "adb forward off from next launch."
                }
            Text(
                "From a computer on the same Wi-Fi: "
                    + PocketVMAndroidTools.connectCommand()
                    + " (use this iPad's IP from Settings → Wi-Fi), "
                    + "accept the prompt in Android, then adb install "
                    + "/ adb push as below. Anyone on the LAN can "
                    + "reach the port; Android still asks before "
                    + "authorizing a new computer."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Button("Copy adb connect command") {
                UIPasteboard.general.string =
                    PocketVMAndroidTools.connectCommand()
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("pocketvmAndroidCopyConnect")

            Divider()
            HStack {
                Text("Shared folder: Documents/AndroidShared")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Import APK / files…") {
                    showingAndroidImporter = true
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("pocketvmAndroidImport")
            }
            if androidSharedFiles.isEmpty {
                Text(
                    "Nothing staged. Import an .apk or any file, or "
                        + "drop files into AndroidShared in Files."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            ForEach(androidSharedFiles) { file in
                HStack(spacing: 8) {
                    Image(
                        systemName: file.isAPK
                            ? "app.badge" : "doc")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        Text(
                            bytes(file.size)
                                + (file.isAPK
                                    ? " · queued APK" : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu("Copy command") {
                        if file.isAPK {
                            Button("adb install") {
                                UIPasteboard.general.string =
                                    PocketVMAndroidTools
                                    .installCommand(apkName: file.name)
                            }
                        }
                        Button("adb push to /sdcard/Download") {
                            UIPasteboard.general.string =
                                PocketVMAndroidTools
                                .pushCommand(fileName: file.name)
                        }
                        Button("Delete from shared folder", role: .destructive) {
                            PocketVMAndroidTools.deleteSharedFile(
                                name: file.name, documents: documents)
                            reloadAndroidShared()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            Text(
                "Run the copied command on the computer, in the "
                    + "folder holding the file (or pull it from "
                    + "AndroidShared first). Pushed files appear in "
                    + "Android's Files app under Download."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onAppear { reloadAndroidShared() }
    }

    private func reloadAndroidShared() {
        androidSharedFiles = PocketVMAndroidTools.sharedFiles(
            documents: documents)
    }

    private func downloadAndroid() {
        guard !androidBusy, busyGuestID == nil else { return }
        if let available = PocketVM.availableBytes(documents: documents),
            available < PocketVMAndroid.requiredFreeBytes,
            !PocketVMAndroid.isInstalled(documents: documents)
        {
            androidError =
                "Not enough free space: Android needs about "
                + "\(bytes(PocketVMAndroid.requiredFreeBytes)), only "
                + "\(bytes(available)) available."
            return
        }
        androidError = nil
        androidMessage = nil
        androidBusy = true
        androidProgress = 0
        androidStage = "Starting…"
        let documents = documents
        downloadTask = Task { @MainActor in
            defer {
                androidBusy = false
                downloadTask = nil
                refreshID += 1
                onChanged()
            }
            do {
                try await PocketVMAndroid.install(documents: documents) {
                    fraction, text in
                    Task { @MainActor in
                        androidProgress = fraction
                        androidStage = text
                    }
                }
                androidMessage =
                    "Android installed. Boot it — first boot creates "
                    + "the data disk and takes a few minutes."
            } catch is CancellationError {
                androidError =
                    "Cancelled. Any previous Android bundle is untouched."
            } catch {
                androidError = error.localizedDescription
            }
        }
    }

    private func deleteAndroid() {
        do {
            try FileManager.default.removeItem(
                at: documents.appendingPathComponent(
                    PocketVMAndroid.bundleName)
            )
            GuestSettings.remove(filename: PocketVMAndroid.bundleName)
            androidMessage = "Android deleted; Linux guests untouched."
            androidError = nil
        } catch {
            androidError = error.localizedDescription
        }
        refreshID += 1
        onChanged()
    }
}
