// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// PocketVM's curated guest and coding-agent catalog.
///
/// Guests are ordinary public `linux/arm64` container images pulled by
/// `DockerPull`. After a pull, `PocketVMArchive` appends one small rootfs
/// layer carrying the agent setup helper and the user's agent selection.
/// The guest's simplified init starts that helper through
/// `kernarium-service` on first boot; markers in the overlay make later
/// boots skip finished installs and retry failed ones. Nothing here
/// touches an existing overlay: re-downloading a guest is a separate,
/// explicitly confirmed action in the store UI.
nonisolated enum PocketVM {
    enum Libc: String, Equatable, Sendable {
        case musl
        case glibc
    }

    struct Guest: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let image: String
        let purpose: String
        /// Compressed registry size of the arm64 image, measured when
        /// the catalog entry was verified. The registry remains the
        /// authority at pull time and `DockerPull` checks real sizes.
        let downloadBytes: Int64
        /// Rough unpacked rootfs size, for the storage estimate.
        let installedBytes: Int64
        let memoryMiB: Int
        let overlayGiB: Int
        let libc: Libc
        let community: Bool
        let recommended: Bool
        /// Guest filename `DockerPull` stores this image under;
        /// a test pins it to `DockerPull`'s own naming.
        let filename: String

        var downloadLabel: String {
            ByteCountFormatter.string(
                fromByteCount: downloadBytes, countStyle: .file)
        }

        var installedLabel: String {
            ByteCountFormatter.string(
                fromByteCount: installedBytes, countStyle: .file)
        }
    }

    struct Agent: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let purpose: String
        let command: String
        let signIn: String
        /// Rough additional download once base packages are present.
        let downloadBytes: Int64
        let requiresGlibc: Bool

        var downloadLabel: String {
            ByteCountFormatter.string(
                fromByteCount: downloadBytes, countStyle: .file)
        }
    }

    enum Compatibility: Equatable, Sendable {
        case supported
        case warning(String)
        case blocked(String)

        var isBlocked: Bool {
            if case .blocked = self { return true }
            return false
        }

        var message: String? {
            switch self {
            case .supported: nil
            case .warning(let text), .blocked(let text): text
            }
        }
    }

    static let guests: [Guest] = [
        Guest(
            id: "alpine", name: "Alpine Linux", image: "alpine:latest",
            purpose: "Tiny rescue and shell guest. Fastest boot; musl libc.",
            downloadBytes: 4_200_000, installedBytes: 12_000_000,
            memoryMiB: 1024, overlayGiB: 4, libc: .musl,
            community: false, recommended: false,
            filename: "library-alpine-latest.docker.tar"
        ),
        Guest(
            id: "debian", name: "Debian 13 (slim)",
            image: "debian:trixie-slim",
            purpose: "Recommended coding guest: small, stable, glibc, apt.",
            downloadBytes: 30_300_000, installedBytes: 90_000_000,
            memoryMiB: 3072, overlayGiB: 12, libc: .glibc,
            community: false, recommended: true,
            filename: "library-debian-trixie-slim.docker.tar"
        ),
        Guest(
            id: "ubuntu", name: "Ubuntu 24.04", image: "ubuntu:24.04",
            purpose: "Familiar apt guest with broad package availability.",
            downloadBytes: 29_000_000, installedBytes: 110_000_000,
            memoryMiB: 3072, overlayGiB: 12, libc: .glibc,
            community: false, recommended: false,
            filename: "library-ubuntu-24.04.docker.tar"
        ),
        Guest(
            id: "fedora", name: "Fedora", image: "fedora:latest",
            purpose: "Newer packages and toolchain, dnf-based.",
            downloadBytes: 68_300_000, installedBytes: 220_000_000,
            memoryMiB: 3072, overlayGiB: 12, libc: .glibc,
            community: false, recommended: false,
            filename: "library-fedora-latest.docker.tar"
        ),
        Guest(
            id: "arch", name: "Arch Linux ARM", image: "pkgforge/archlinux:aarch64",
            purpose: "Rolling-release guest from a community image.",
            downloadBytes: 201_000_000, installedBytes: 650_000_000,
            memoryMiB: 3072, overlayGiB: 12, libc: .glibc,
            community: true, recommended: false,
            filename: "pkgforge-archlinux-aarch64.docker.tar"
        ),
        Guest(
            id: "kali", name: "Kali Linux",
            image: "kalilinux/kali-rolling:latest",
            purpose: "Security and CTF guest; apt installs are heavy.",
            downloadBytes: 53_400_000, installedBytes: 180_000_000,
            memoryMiB: 3072, overlayGiB: 16, libc: .glibc,
            community: false, recommended: false,
            filename: "kalilinux-kali-rolling-latest.docker.tar"
        ),
    ]

    static let agents: [Agent] = [
        Agent(
            id: "codex", name: "Codex",
            purpose: "OpenAI coding agent CLI (pinned official installer).",
            command: "codex", signIn: "codex login",
            downloadBytes: 120_000_000, requiresGlibc: false
        ),
        Agent(
            id: "antigravity", name: "Antigravity",
            purpose: "Google Antigravity CLI (`agy`), glibc only.",
            command: "agy", signIn: "agy",
            downloadBytes: 90_000_000, requiresGlibc: true
        ),
        Agent(
            id: "opencode", name: "OpenCode 2",
            purpose: "OpenCode terminal agent, glibc and musl builds.",
            command: "opencode", signIn: "opencode auth login",
            downloadBytes: 80_000_000, requiresGlibc: false
        ),
        Agent(
            id: "t3", name: "T3 Code",
            purpose: "Agent control plane: server on guest port 3773, "
                + "forwarded to iPad loopback while the guest runs.",
            command: "t3", signIn: "t3 pair",
            downloadBytes: 182_000_000, requiresGlibc: true
        ),
        Agent(
            id: "dsh", name: "DeepSeek Harness",
            purpose: "DeepSeek Harness CLI with a pinned Node 24 runtime.",
            command: "dsh", signIn: "dsh --help",
            downloadBytes: 90_000_000, requiresGlibc: true
        ),
    ]

    static func guest(id: String) -> Guest? {
        guests.first { $0.id == id }
    }

    /// The guest the quick-start dropdown shows: the remembered
    /// choice when it still names a catalog guest, otherwise the
    /// recommended guest. The store shows only this guest's summary
    /// and actions; the rest stay behind the dropdown.
    static func quickStartGuest(id: String?) -> Guest {
        if let id, let guest = guest(id: id) {
            return guest
        }
        return guests.first { $0.recommended } ?? guests[0]
    }

    static func agent(id: String) -> Agent? {
        agents.first { $0.id == id }
    }

    static func compatibility(guest: Guest, agent: Agent) -> Compatibility {
        if agent.requiresGlibc, guest.libc == .musl {
            return .blocked(
                "\(agent.name) needs glibc; \(guest.name) is musl. "
                    + "Pick Debian, Ubuntu or Fedora for this agent."
            )
        }
        if guest.community {
            return .warning(
                "Community image, not an official Arch release; "
                    + "agent installers are best-effort here."
            )
        }
        if guest.id == "kali" {
            return .warning(
                "Kali's rolling apt can be slow and heavy in the guest; "
                    + "Debian is the steadier coding guest."
            )
        }
        return .supported
    }

    /// Agents from `selected` that may install on `guest`, in catalog
    /// order. Blocked selections are dropped rather than written into
    /// the guest, so a stale selection cannot wedge first boot.
    static func installableAgents(
        guest: Guest, selected: Set<String>
    ) -> [Agent] {
        agents.filter {
            selected.contains($0.id)
                && !compatibility(guest: guest, agent: $0).isBlocked
        }
    }

    /// Free space the store asks for before a pull: the compressed
    /// image twice (download plus assembled archive, as `DockerPull`
    /// itself requires), the unpacked rootfs, the selected agents,
    /// and headroom. The overlay disk is sparse, so its full size is
    /// not reserved here; the guest fills it as it works.
    static func requiredFreeBytes(guest: Guest, agents: [Agent]) -> Int64 {
        guest.downloadBytes * 2 + guest.installedBytes
            + agents.reduce(Int64(0)) { $0 + $1.downloadBytes }
            + 256_000_000
    }

    static func availableBytes(documents: URL) -> Int64? {
        let values = try? documents.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        guard let available = values?.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return Int64(available)
    }
}

/// The user's per-guest agent selection, persisted like the other
/// per-guest settings. Keyed by catalog guest id, not filename, so a
/// renamed guest keeps its selection in the store.
nonisolated enum PocketVMSelection {
    static let defaultsKey = "pocketvm.selectedAgents.v1"

    static func all(
        defaults: UserDefaults = .standard
    ) -> [String: [String]] {
        guard let data = defaults.data(forKey: defaultsKey),
            let decoded = try? JSONDecoder().decode(
                [String: [String]].self, from: data
            )
        else { return [:] }
        return decoded
    }

    static func selected(
        guestID: String, defaults: UserDefaults = .standard
    ) -> Set<String> {
        Set(all(defaults: defaults)[guestID] ?? [])
    }

    static func save(
        _ selected: Set<String>,
        guestID: String,
        defaults: UserDefaults = .standard
    ) {
        var entries = all(defaults: defaults)
        entries[guestID] = PocketVM.agents.map(\.id).filter {
            selected.contains($0)
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}

// MARK: - Guest setup script

nonisolated extension PocketVM {
    /// The in-guest helper, installed as
    /// `/usr/local/libexec/pocketvm-agent-setup` and linked as
    /// `uml-agent`. It is deliberately POSIX sh: Alpine's BusyBox sh
    /// and every glibc guest's sh run the same file.
    static let agentSetupScript = #"""
        #!/bin/sh
        # pocketvm-agent-setup: install/update/remove/status for the
        # coding agents PocketVM selected for this guest. Runs at boot
        # through kernarium-service (mode "boot") and by hand as
        # `uml-agent install|update|remove|status [agent...]`.
        # Markers in /var/lib/pocketvm make finished installs skip and
        # failed ones retry on the next boot. Sign-in state lives in
        # /root and the overlay, so it survives reboots and updates.
        PATH=/usr/local/sbin:/usr/local/bin:/root/.local/bin:/root/.opencode/bin:/opt/pocketvm/node/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export PATH HOME=/root
        state_dir=/var/lib/pocketvm
        log_file=/var/log/pocketvm-agents.log
        list_file=/etc/pocketvm/agents.list
        mkdir -p "$state_dir" /root/.local/bin /usr/local/bin 2>/dev/null

        log() {
            printf '%s\n' "pocketvm: $*"
            printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$log_file" 2>/dev/null
        }

        os_id=unknown
        if [ -r /etc/os-release ]; then
            os_id=$(sed -n 's/^ID=//p' /etc/os-release | head -n 1 | tr -d '"')
        fi
        libc=glibc
        if [ -e /lib/ld-musl-aarch64.so.1 ] || [ "$os_id" = alpine ]; then
            libc=musl
        fi

        pkg_manager=none
        for candidate in apk apt-get dnf pacman; do
            if command -v "$candidate" >/dev/null 2>&1; then
                pkg_manager=$candidate
                break
            fi
        done

        install_base() {
            [ -f "$state_dir/base.installed" ] && [ "$1" != force ] && return 0
            log "installing base packages with $pkg_manager"
            case "$pkg_manager" in
            apk)
                apk add --no-cache ca-certificates curl wget git ripgrep jq \
                    unzip tar gzip xz bash libstdc++ procps iproute2 || return 1
                ;;
            apt-get)
                export DEBIAN_FRONTEND=noninteractive
                apt-get update || return 1
                apt-get install -y --no-install-recommends ca-certificates \
                    curl wget git ripgrep jq unzip xz-utils tar gzip bash procps \
                    iproute2 libstdc++6 || return 1
                ;;
            dnf)
                dnf install -y ca-certificates curl wget git ripgrep jq \
                    unzip xz tar gzip bash procps-ng iproute libstdc++ || return 1
                ;;
            pacman)
                pacman -Sy --noconfirm --needed ca-certificates curl wget \
                    git ripgrep jq unzip xz tar gzip bash procps-ng iproute2 \
                    gcc-libs || return 1
                ;;
            *)
                log "no supported package manager found"
                return 1
                ;;
            esac
            : >"$state_dir/base.installed"
        }

        download() {
            # download <url> <file>
            if command -v curl >/dev/null 2>&1; then
                curl -fL --retry 3 --connect-timeout 15 -o "$2" "$1"
            else
                wget -O "$2" "$1"
            fi
        }

        verify_sha256() {
            # verify_sha256 <file> <expected>
            actual=$(sha256sum "$1" 2>/dev/null | cut -d' ' -f1)
            [ -n "$actual" ] && [ "$actual" = "$2" ]
        }

        link_bin() {
            # link_bin <source> <name>
            [ -e "$1" ] || return 1
            ln -sf "$1" "/usr/local/bin/$2"
        }

        install_node() {
            node_version=v24.22.3
            node_sha=6e51a2ada00f0011cc266f65d98922b403d7ad88f809ca2aa615a5fe1ce6e86c
            if [ -x /opt/pocketvm/node/bin/node ] &&
                [ "$(/opt/pocketvm/node/bin/node --version 2>/dev/null)" = "$node_version" ]; then
                return 0
            fi
            [ "$libc" = glibc ] || { log "Node $node_version needs glibc"; return 1; }
            tmp=$(mktemp -d) || return 1
            log "downloading Node $node_version (pinned, sha256-checked)"
            if download "https://nodejs.org/dist/$node_version/node-$node_version-linux-arm64.tar.xz" "$tmp/node.tar.xz" &&
                verify_sha256 "$tmp/node.tar.xz" "$node_sha"; then
                mkdir -p /opt/pocketvm
                rm -rf /opt/pocketvm/node.new
                mkdir -p /opt/pocketvm/node.new
                if tar -xJf "$tmp/node.tar.xz" -C /opt/pocketvm/node.new --strip-components=1; then
                    rm -rf /opt/pocketvm/node
                    mv /opt/pocketvm/node.new /opt/pocketvm/node
                    rm -rf "$tmp"
                    return 0
                fi
            fi
            log "Node download or checksum failed"
            rm -rf "$tmp"
            return 1
        }

        codex_record_error() {
            # codex_record_error <output-file> <fallback-message>
            last=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1)
            [ -n "$last" ] || last=$2
            printf '%s\n' "$last" >"$state_dir/codex.last-error" 2>/dev/null
            log "codex error: $last"
            sed 's/^/codex-installer: /' "$1" >>"$log_file" 2>/dev/null
            sed 's/^/codex-installer: /' "$1"
        }

        codex_verify() {
            [ -x /root/.local/bin/codex ] || return 1
            version=$(/root/.local/bin/codex --version 2>&1) || return 1
            log "codex --version: $version"
            case "$version" in
            *0.180.0*) ;;
            *) log "codex version mismatch, expected 0.180.0"; return 1 ;;
            esac
            link_bin /root/.local/bin/codex codex
        }

        codex_official_installer() {
            tmp=$(mktemp) || return 1
            out=$(mktemp) || { rm -f "$tmp"; return 1; }
            if ! download https://chatgpt.com/codex/install.sh "$tmp" >"$out" 2>&1; then
                codex_record_error "$out" "downloading https://chatgpt.com/codex/install.sh failed"
                rm -f "$tmp" "$out"
                return 1
            fi
            if CODEX_RELEASE=0.180.0 CODEX_NON_INTERACTIVE=true \
                HOME=/root sh "$tmp" >"$out" 2>&1; then
                sed 's/^/codex-installer: /' "$out" >>"$log_file" 2>/dev/null
                rm -f "$tmp" "$out"
                codex_verify
                return $?
            fi
            codex_record_error "$out" "official Codex installer failed"
            rm -f "$tmp" "$out"
            return 1
        }

        codex_direct_package() {
            # Fallback when chatgpt.com or the installer metadata path
            # fails in the guest: the same pinned release package the
            # installer would fetch, checksum-verified.
            case "$(uname -m)" in
            aarch64 | arm64) target=aarch64-unknown-linux-musl ;;
            x86_64 | amd64) target=x86_64-unknown-linux-musl ;;
            *) log "codex: unsupported architecture $(uname -m)"; return 1 ;;
            esac
            asset="codex-package-$target.tar.gz"
            base="https://releases.openai.com/codex/releases/0.180.0"
            tmp=$(mktemp -d) || return 1
            out=$(mktemp) || { rm -rf "$tmp"; return 1; }
            log "installing Codex 0.180.0 (direct package $asset)"
            if ! download "$base/$asset" "$tmp/$asset" >"$out" 2>&1 ||
                ! download "$base/codex-package_SHA256SUMS" "$tmp/SHA256SUMS" >>"$out" 2>&1; then
                codex_record_error "$out" "downloading Codex package from releases.openai.com failed"
                rm -rf "$tmp"; rm -f "$out"; return 1
            fi
            expected=$(awk -v asset="$asset" '$2 == asset { print tolower($1); exit }' "$tmp/SHA256SUMS")
            if [ -z "$expected" ] || ! verify_sha256 "$tmp/$asset" "$expected"; then
                log "codex package checksum mismatch for $asset"
                printf '%s\n' "codex package checksum mismatch for $asset" >"$state_dir/codex.last-error" 2>/dev/null
                rm -rf "$tmp"; rm -f "$out"; return 1
            fi
            mkdir -p /opt/pocketvm/codex.new /root/.local/bin
            rm -rf /opt/pocketvm/codex.new
            mkdir -p /opt/pocketvm/codex.new
            if ! tar -xzf "$tmp/$asset" -C /opt/pocketvm/codex.new >"$out" 2>&1; then
                codex_record_error "$out" "extracting Codex package failed"
                rm -rf "$tmp" /opt/pocketvm/codex.new; rm -f "$out"; return 1
            fi
            bin=""
            for candidate in /opt/pocketvm/codex.new/bin/codex /opt/pocketvm/codex.new/codex; do
                [ -f "$candidate" ] && bin=$candidate && break
            done
            if [ -z "$bin" ]; then
                log "codex package did not contain bin/codex"
                printf '%s\n' "codex package did not contain bin/codex" >"$state_dir/codex.last-error" 2>/dev/null
                rm -rf "$tmp" /opt/pocketvm/codex.new; rm -f "$out"; return 1
            fi
            chmod 0755 "$bin"
            rm -rf /opt/pocketvm/codex
            mv /opt/pocketvm/codex.new /opt/pocketvm/codex
            case "$bin" in
            */bin/codex) ln -sf /opt/pocketvm/codex/bin/codex /root/.local/bin/codex ;;
            *) ln -sf /opt/pocketvm/codex/codex /root/.local/bin/codex ;;
            esac
            rm -rf "$tmp"; rm -f "$out"
            codex_verify
        }

        install_codex() {
            log "installing Codex 0.180.0 (official installer)"
            if codex_official_installer; then
                rm -f "$state_dir/codex.last-error"
                return 0
            fi
            log "codex official installer failed; retrying once"
            sleep 2
            if codex_official_installer; then
                rm -f "$state_dir/codex.last-error"
                return 0
            fi
            if codex_direct_package; then
                rm -f "$state_dir/codex.last-error"
                return 0
            fi
            return 1
        }

        install_antigravity() {
            [ "$libc" = glibc ] || { log "Antigravity needs glibc"; return 1; }
            log "installing Antigravity (official installer)"
            tmp=$(mktemp) || return 1
            # The bootstrapper refuses to reinstall over an existing
            # binary; an update removes it first, keeping sign-in state.
            [ "$1" = force ] && rm -f /root/.local/bin/agy
            if download https://antigravity.google/cli/install.sh "$tmp" &&
                bash "$tmp" --dir /root/.local/bin; then
                rm -f "$tmp"
                link_bin /root/.local/bin/agy agy
                return $?
            fi
            rm -f "$tmp"
            return 1
        }

        install_opencode() {
            log "installing OpenCode 2.6.7 (official installer)"
            tmp=$(mktemp) || return 1
            if download https://opencode.ai/v2/install "$tmp" &&
                bash "$tmp" --version 2.6.7 --no-modify-path; then
                rm -f "$tmp"
                link_bin /root/.opencode/bin/opencode opencode
                return $?
            fi
            rm -f "$tmp"
            return 1
        }

        install_t3() {
            [ "$libc" = glibc ] || { log "T3 Code needs glibc"; return 1; }
            log "installing T3 Code 0.1.18 (official installer, checksum-verified)"
            tmp=$(mktemp) || return 1
            if download https://t3.codes/install.sh "$tmp" &&
                T3CODE_VERSION=0.1.18 sh "$tmp"; then
                rm -f "$tmp"
                link_bin /root/.local/bin/t3 t3 || true
                [ -x /root/.local/bin/t3 ]
                return $?
            fi
            rm -f "$tmp"
            return 1
        }

        install_dsh() {
            install_node || return 1
            log "installing DeepSeek Harness 0.3.0-rc.2 (npm, pinned)"
            PATH=/opt/pocketvm/node/bin:$PATH
            export PATH
            npm install -g --prefix /opt/pocketvm/dsh \
                @deepseek-ai/dsh@0.3.0-rc.2 || return 1
            cat >/usr/local/bin/dsh <<'WRAPPER'
        #!/bin/sh
        exec /opt/pocketvm/node/bin/node \
            /opt/pocketvm/dsh/lib/node_modules/@deepseek-ai/dsh/lib/bin.js "$@"
        WRAPPER
            chmod 0755 /usr/local/bin/dsh
        }

        agent_command() {
            case "$1" in
            codex) echo codex ;;
            antigravity) echo agy ;;
            opencode) echo opencode ;;
            t3) echo t3 ;;
            dsh) echo dsh ;;
            *) echo "$1" ;;
            esac
        }

        install_agent() {
            # install_agent <id> [force]
            id=$1
            force=${2:-}
            marker="$state_dir/$id.installed"
            if [ -f "$marker" ] && [ "$force" != force ]; then
                log "$id already installed"
                return 0
            fi
            install_base "$force" || { log "base packages failed; $id not installed"; return 1; }
            case "$id" in
            codex) install_codex ;;
            antigravity) install_antigravity "$force" ;;
            opencode) install_opencode ;;
            t3) install_t3 ;;
            dsh) install_dsh ;;
            *) log "unknown agent $id"; return 1 ;;
            esac
            result=$?
            if [ "$result" -eq 0 ]; then
                rm -f "$state_dir/$id.last-error"
                date '+%Y-%m-%d %H:%M:%S' >"$marker" 2>/dev/null || : >"$marker"
                log "$id installed; run '$(agent_command "$id")' in the console"
            else
                rm -f "$marker"
                log "$id install failed; it will retry on next boot (log: $log_file)"
            fi
            return "$result"
        }

        remove_agent() {
            id=$1
            rm -f "$state_dir/$id.installed" "$state_dir/$id.last-error"
            case "$id" in
            codex) rm -f /usr/local/bin/codex ;;
            antigravity) rm -f /usr/local/bin/agy /root/.local/bin/agy ;;
            opencode) rm -f /usr/local/bin/opencode ;;
            t3)
                rm -f /usr/local/bin/t3
                if command -v service >/dev/null 2>&1; then
                    service pocketvm-t3 stop >/dev/null 2>&1 || true
                    service pocketvm-t3 disable >/dev/null 2>&1 || true
                fi
                ;;
            dsh) rm -f /usr/local/bin/dsh ;;
            esac
            log "$id removed (sign-in and config kept in /root)"
        }

        status_agents() {
            echo "guest: $os_id ($libc, $pkg_manager)"
            for id in codex antigravity opencode t3 dsh; do
                cmd=$(agent_command "$id")
                if [ -f "$state_dir/$id.installed" ]; then
                    state=installed
                elif grep -qx "$id" "$list_file" 2>/dev/null; then
                    state="selected, pending"
                else
                    state="not selected"
                fi
                path=$(command -v "$cmd" 2>/dev/null || echo "-")
                printf '%-14s %-18s %s\n' "$id" "$state" "$path"
                if [ "$state" != installed ] && [ -f "$state_dir/$id.last-error" ]; then
                    printf '%-14s last error: %s\n' "" "$(cat "$state_dir/$id.last-error")"
                fi
            done
            echo "log: $log_file"
        }

        selected_agents() {
            if [ -f "$list_file" ]; then
                grep -v '^[[:space:]]*#' "$list_file" 2>/dev/null |
                    grep -v '^[[:space:]]*$'
            fi
        }

        run_installs() {
            # run_installs <force-or-empty> <id...>
            force=$1
            shift
            failures=0
            for id in "$@"; do
                install_agent "$id" "$force" || failures=$((failures + 1))
            done
            [ "$failures" -eq 0 ]
        }

        mode=${1:-status}
        case "$mode" in
        boot)
            # One installer at a time; a second boot service or a hand
            # run while installing is a no-op, not a fight.
            if ! mkdir /run/pocketvm-agents.lock 2>/dev/null; then
                log "agent setup already running"
                exit 0
            fi
            trap 'rmdir /run/pocketvm-agents.lock 2>/dev/null' EXIT INT TERM
            # shellcheck disable=SC2046
            run_installs "" $(selected_agents)
            ;;
        install)
            shift
            if [ "$#" -eq 0 ]; then
                # shellcheck disable=SC2046
                set -- $(selected_agents)
            fi
            run_installs "" "$@"
            ;;
        update)
            shift
            if [ "$#" -eq 0 ]; then
                # shellcheck disable=SC2046
                set -- $(selected_agents)
            fi
            run_installs force "$@"
            ;;
        remove)
            shift
            for id in "$@"; do remove_agent "$id"; done
            ;;
        status)
            status_agents
            ;;
        t3-serve)
            # Wait for first-boot installation, then serve. The host
            # forwards iPad loopback 3773 to this guest port.
            waited=0
            while [ ! -x /root/.local/bin/t3 ] && [ "$waited" -lt 1800 ]; do
                sleep 5
                waited=$((waited + 5))
            done
            if [ ! -x /root/.local/bin/t3 ]; then
                log "t3 is not installed yet; see $log_file"
                exit 1
            fi
            log "starting t3 serve on guest port 3773"
            exec /root/.local/bin/t3 serve --host 0.0.0.0 --port 3773 --no-browser
            ;;
        *)
            echo "usage: uml-agent install|update|remove|status [agent...]" >&2
            echo "agents: codex antigravity opencode t3 dsh" >&2
            exit 1
            ;;
        esac
        """#

    /// One shell command that installs the helper into a guest that
    /// was downloaded before PocketVM existed, then installs the
    /// selected agents. The store copies this and adds it as a custom
    /// snippet; the user runs it once in the guest console.
    static func existingGuestSetupCommand(
        guest: Guest, agents: [Agent]
    ) -> String {
        let script = Data(agentSetupScript.utf8).base64EncodedString()
        let ids = agents.map(\.id).joined(separator: " ")
        let list = agents.map(\.id).joined(separator: "\\n")
        return "mkdir -p /usr/local/libexec /etc/pocketvm && "
            + "printf %s '\(script)' | base64 -d "
            + "> /usr/local/libexec/pocketvm-agent-setup && "
            + "chmod 0755 /usr/local/libexec/pocketvm-agent-setup && "
            + "ln -sf ../libexec/pocketvm-agent-setup /usr/local/bin/uml-agent && "
            + "printf '\(list)\\n' > /etc/pocketvm/agents.list && "
            + "uml-agent install \(ids)"
    }
}

// MARK: - Archive layer injection

/// Appends (or replaces) the PocketVM rootfs layer inside a pulled
/// `.docker.tar` guest. The outer archive is streamed entry by entry:
/// registry layers are copied byte-for-byte, `manifest.json` and
/// `kernarium/layers.list` gain the PocketVM layer, and the new layer
/// is appended last so its files win. The rewrite lands beside the
/// original and swaps in only when complete, so a failure leaves the
/// pulled guest untouched.
nonisolated enum PocketVMArchive {
    enum ArchiveError: LocalizedError {
        case corrupt(String)
        case insufficientSpace(needed: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .corrupt(let detail):
                "The guest archive is unusable: \(detail)"
            case .insufficientSpace(let needed, let available):
                "Not enough free space to prepare agents: needs about "
                    + ByteCountFormatter.string(
                        fromByteCount: needed, countStyle: .file)
                    + " free, only "
                    + ByteCountFormatter.string(
                        fromByteCount: available, countStyle: .file)
                    + " available."
            }
        }
    }

    static let layerPath = "pocketvm/layer.tar"

    /// The rootfs layer: setup helper, selection, boot service, and
    /// (when T3 is selected) its server service.
    static func rootfsLayer(guest: PocketVM.Guest, agents: [PocketVM.Agent]) -> Data {
        var tar = TarBuilder()
        for directory in [
            "etc", "etc/pocketvm", "etc/profile.d", "etc/kernarium",
            "etc/kernarium/services", "etc/kernarium/services/enabled.d",
            "usr", "usr/local", "usr/local/bin", "usr/local/libexec",
        ] {
            tar.appendDirectory(directory)
        }
        tar.appendFile(
            "usr/local/libexec/pocketvm-agent-setup",
            data: Data(PocketVM.agentSetupScript.utf8), mode: 0o755
        )
        tar.appendSymlink(
            "usr/local/bin/uml-agent",
            target: "../libexec/pocketvm-agent-setup"
        )
        tar.appendFile(
            "etc/pocketvm/agents.list",
            data: Data(
                (agents.map(\.id).joined(separator: "\n")
                    + (agents.isEmpty ? "" : "\n")).utf8
            ),
            mode: 0o644
        )
        tar.appendFile(
            "etc/pocketvm/guest.env",
            data: Data(
                "POCKETVM_GUEST=\(guest.id)\nPOCKETVM_LIBC=\(guest.libc.rawValue)\n"
                    .utf8
            ),
            mode: 0o644
        )
        tar.appendFile(
            "etc/profile.d/pocketvm-agents.sh",
            data: Data(
                """
                # PocketVM coding agents: user installs and sign-in live
                # under /root; `uml-agent status` shows what is ready.
                case "$PATH" in
                */root/.local/bin*) ;;
                *) PATH=/root/.local/bin:/root/.opencode/bin:/opt/pocketvm/node/bin:$PATH; export PATH ;;
                esac

                """.utf8
            ),
            mode: 0o644
        )
        tar.appendFile(
            "etc/kernarium/services/pocketvm-agents.conf",
            data: Data(
                """
                command=/usr/local/libexec/pocketvm-agent-setup boot
                respawn=no
                description=PocketVM coding-agent setup

                """.utf8
            ),
            mode: 0o644
        )
        tar.appendFile(
            "etc/kernarium/services/enabled.d/pocketvm-agents",
            data: Data(), mode: 0o644
        )
        if agents.contains(where: { $0.id == "t3" }) {
            tar.appendFile(
                "etc/kernarium/services/pocketvm-t3.conf",
                data: Data(
                    """
                    command=/usr/local/libexec/pocketvm-agent-setup t3-serve
                    respawn=yes
                    description=T3 Code server on guest port 3773

                    """.utf8
                ),
                mode: 0o644
            )
            tar.appendFile(
                "etc/kernarium/services/enabled.d/pocketvm-t3",
                data: Data(), mode: 0o644
            )
        }
        return tar.finish()
    }

    static func inject(
        guest: PocketVM.Guest,
        agents: [PocketVM.Agent],
        filename: String,
        documents: URL
    ) throws {
        let layer = rootfsLayer(guest: guest, agents: agents)
        let source = documents.appendingPathComponent(filename)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: source.path
        )
        let sourceSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let needed = sourceSize + Int64(layer.count) + 64_000_000
        if let available = PocketVM.availableBytes(documents: documents),
            available < needed
        {
            throw ArchiveError.insufficientSpace(
                needed: needed, available: available
            )
        }

        let entries = try readEntries(source)
        guard let manifestEntry = entries.first(where: {
            $0.name == "manifest.json"
        }) else {
            throw ArchiveError.corrupt("no manifest.json in \(filename)")
        }
        let manifestData = try readData(source, entry: manifestEntry)
        let newManifest = try updatedManifest(manifestData)

        var layersList = ""
        if let listEntry = entries.first(where: {
            $0.name == "kernarium/layers.list"
        }) {
            layersList = String(
                decoding: try readData(source, entry: listEntry),
                as: UTF8.self
            )
        } else {
            // Derive the list from the manifest, as the guest init
            // would, so the injected layer is actually unpacked.
            layersList = try manifestLayerPaths(manifestData)
                .map { "\($0) none\n" }.joined()
        }
        layersList = updatedLayersList(layersList)

        let partial = documents.appendingPathComponent(
            ".\(filename).pocketvm-\(UUID().uuidString)"
        )
        var finished = false
        defer {
            if !finished {
                try? FileManager.default.removeItem(at: partial)
            }
        }
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let reader = try FileHandle(forReadingFrom: source)
        let writer = try FileHandle(forWritingTo: partial)
        defer {
            try? reader.close()
            try? writer.close()
        }

        var wroteManifest = false
        var wroteLayersList = false
        for entry in entries {
            switch entry.name {
            case "manifest.json":
                try writer.write(contentsOf: TarBuilder.entry(
                    name: entry.name, data: newManifest, mode: entry.mode
                ))
                wroteManifest = true
            case "kernarium/layers.list":
                try writer.write(contentsOf: TarBuilder.entry(
                    name: entry.name, data: Data(layersList.utf8),
                    mode: entry.mode
                ))
                wroteLayersList = true
            case layerPath, "pocketvm", "pocketvm/":
                continue
            default:
                try reader.seek(toOffset: entry.headerOffset)
                var remaining = entry.totalBytes
                while remaining > 0 {
                    let chunk = try reader.read(
                        upToCount: Int(min(remaining, 1 << 20))
                    ) ?? Data()
                    if chunk.isEmpty {
                        throw ArchiveError.corrupt(
                            "truncated entry \(entry.name)")
                    }
                    try writer.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
            }
        }
        if !wroteManifest {
            throw ArchiveError.corrupt("manifest.json vanished while rewriting")
        }
        if !wroteLayersList {
            try writer.write(contentsOf: TarBuilder.entry(
                name: "kernarium/", data: Data(), mode: 0o755, type: 0x35
            ))
            try writer.write(contentsOf: TarBuilder.entry(
                name: "kernarium/layers.list",
                data: Data(layersList.utf8), mode: 0o644
            ))
        }
        try writer.write(contentsOf: TarBuilder.entry(
            name: "pocketvm/", data: Data(), mode: 0o755, type: 0x35
        ))
        try writer.write(contentsOf: TarBuilder.entry(
            name: layerPath, data: layer, mode: 0o644
        ))
        try writer.write(contentsOf: Data(count: 1024))
        try writer.synchronize()

        if FileManager.default.fileExists(atPath: source.path) {
            _ = try FileManager.default.replaceItemAt(
                source, withItemAt: partial
            )
        } else {
            try FileManager.default.moveItem(at: partial, to: source)
        }
        finished = true
    }

    static func updatedLayersList(_ list: String) -> String {
        var lines = list.split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix(layerPath + " ") && $0 != layerPath }
        lines.append("\(layerPath) none")
        return lines.joined(separator: "\n") + "\n"
    }

    static func manifestLayerPaths(_ manifestData: Data) throws -> [String] {
        guard
            let object = try? JSONSerialization.jsonObject(with: manifestData),
            let manifest = object as? [[String: Any]],
            let first = manifest.first,
            let layers = first["Layers"] as? [String]
        else {
            throw ArchiveError.corrupt("manifest.json has no Layers list")
        }
        return layers
    }

    static func updatedManifest(_ manifestData: Data) throws -> Data {
        guard
            let object = try? JSONSerialization.jsonObject(with: manifestData),
            var manifest = object as? [[String: Any]],
            !manifest.isEmpty
        else {
            throw ArchiveError.corrupt("manifest.json is not a docker manifest")
        }
        var layers = (manifest[0]["Layers"] as? [String] ?? [])
            .filter { $0 != layerPath }
        layers.append(layerPath)
        manifest[0]["Layers"] = layers
        return try JSONSerialization.data(
            withJSONObject: manifest, options: [.sortedKeys]
        )
    }

    // MARK: - Tar reading

    struct Entry {
        let name: String
        let mode: Int
        let size: UInt64
        let headerOffset: UInt64
        var totalBytes: UInt64 {
            512 + ((size + 511) / 512) * 512
        }
    }

    static func readEntries(_ url: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        var entries: [Entry] = []
        var offset: UInt64 = 0
        while offset + 512 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 512),
                header.count == 512
            else { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = tarString(header, offset: 0, length: 100)
            let prefix = tarString(header, offset: 345, length: 155)
            let fullName = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let mode = tarOctal(header, offset: 100, length: 8)
                .map(Int.init) ?? 0o644
            let size = tarSize(header)
            guard offset + 512 + size <= fileSize else {
                throw ArchiveError.corrupt("entry \(fullName) runs past EOF")
            }
            entries.append(Entry(
                name: fullName, mode: mode, size: size,
                headerOffset: offset
            ))
            offset += 512 + ((size + 511) / 512) * 512
        }
        guard !entries.isEmpty else {
            throw ArchiveError.corrupt("no tar entries found")
        }
        return entries
    }

    private static func readData(_ url: URL, entry: Entry) throws -> Data {
        guard entry.size <= 32 << 20 else {
            throw ArchiveError.corrupt("\(entry.name) is implausibly large")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: entry.headerOffset + 512)
        return try handle.read(upToCount: Int(entry.size)) ?? Data()
    }

    private static func tarString(
        _ header: Data, offset: Int, length: Int
    ) -> String {
        let slice = header[offset..<(offset + length)]
        let bytes = slice.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func tarOctal(
        _ header: Data, offset: Int, length: Int
    ) -> UInt64? {
        let text = tarString(header, offset: offset, length: length)
            .trimmingCharacters(in: .whitespaces)
        return UInt64(text, radix: 8)
    }

    private static func tarSize(_ header: Data) -> UInt64 {
        // Base-256 when the high bit of the first size byte is set.
        if header[124] & 0x80 != 0 {
            var value: UInt64 = 0
            for index in 125..<136 {
                value = (value << 8) | UInt64(header[index])
            }
            return value
        }
        return tarOctal(header, offset: 124, length: 12) ?? 0
    }
}

/// Minimal ustar writer for the PocketVM layer and rewritten entries.
nonisolated struct TarBuilder {
    private var data = Data()

    mutating func appendDirectory(_ name: String) {
        data.append(Self.entry(
            name: name.hasSuffix("/") ? name : name + "/",
            data: Data(), mode: 0o755, type: 0x35
        ))
    }

    mutating func appendFile(_ name: String, data fileData: Data, mode: Int) {
        data.append(Self.entry(name: name, data: fileData, mode: mode))
    }

    mutating func appendSymlink(_ name: String, target: String) {
        data.append(Self.entry(
            name: name, data: Data(), mode: 0o777, type: 0x32,
            linkName: target
        ))
    }

    func finish() -> Data {
        data + Data(count: 1024)
    }

    static func entry(
        name: String,
        data fileData: Data,
        mode: Int,
        type: UInt8 = 0x30,
        linkName: String = ""
    ) -> Data {
        var header = Data(count: 512)
        put(name, into: &header, offset: 0, length: 100)
        putOctal(mode, into: &header, offset: 100, length: 8)
        putOctal(0, into: &header, offset: 108, length: 8)
        putOctal(0, into: &header, offset: 116, length: 8)
        putOctal(fileData.count, into: &header, offset: 124, length: 12)
        putOctal(0, into: &header, offset: 136, length: 12)
        header[156] = type
        put(linkName, into: &header, offset: 157, length: 100)
        put("ustar", into: &header, offset: 257, length: 6)
        put("00", into: &header, offset: 263, length: 2)
        for index in 148..<156 { header[index] = 0x20 }
        let checksum = header.reduce(0) { $0 + Int($1) }
        var text = String(checksum, radix: 8)
        while text.count < 6 { text = "0" + text }
        put(text, into: &header, offset: 148, length: 6)
        header[154] = 0
        header[155] = 0x20

        var result = header
        result.append(fileData)
        let padding = (512 - fileData.count % 512) % 512
        result.append(Data(count: padding))
        return result
    }

    private static func put(
        _ string: String, into header: inout Data, offset: Int, length: Int
    ) {
        let bytes = Array(string.utf8.prefix(length))
        for (index, byte) in bytes.enumerated() {
            header[offset + index] = byte
        }
    }

    private static func putOctal(
        _ value: Int, into header: inout Data, offset: Int, length: Int
    ) {
        var text = String(value, radix: 8)
        while text.count < length - 1 { text = "0" + text }
        put(text, into: &header, offset: offset, length: length - 1)
    }
}
