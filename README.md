# PocketVM

Run a real Linux kernel natively on iOS — one-tap Linux guests with coding agents preinstalled, powered by [User-mode Linux](https://en.wikipedia.org/wiki/User-mode_Linux).

PocketVM is a fork of [Kernarium](https://github.com/imxieyi/Kernarium) by imxieyi, focused on a practical goal: a pocket Linux box on iPad/iPhone for running coding agents (Codex, Antigravity, OpenCode, T3 Code, DeepSeek Harness) without a laptop.

## What this fork adds

- **Guest store** — one-click download and boot of ready-made Linux guests:
  Alpine, Debian (recommended), Ubuntu 24.04, Fedora, Arch Linux ARM, Kali.
  Pick a guest from the dropdown, tap boot. No manual rootfs setup.
- **Android guest (Andarium merged in)** — Android 17 (LineageOS 24) is a
  first-class guest in the same app and store: one tap downloads the accepted
  system image (~1.1 GB, SHA-256 verified), assembles `Android.kern`, and
  boots it with display/input/audio. No separate Andarium install. Android
  and Linux use different runtime flavours, so switching between them
  relaunches the app and auto-boots the guest you picked.
- **Agent installers** — per-guest one-click install of coding agents:
  Codex, Antigravity, OpenCode, T3 Code, DeepSeek Harness.
  Compatibility is checked for you (e.g. musl/Alpine guests block glibc-only agents).
- **Auto loopback port forwarding** — common dev ports (3000, 3080, 3773, 5173,
  8000, 8080, 8888, 11434) are forwarded to `127.0.0.1` on every boot, so
  guest web UIs (T3, dsh, …) open directly in the iOS browser. Loopback only,
  never exposed to LAN.
- **Unsigned IPA builds via GitHub Actions** — every push can produce a
  sideloadable IPA (LiveContainer / SideStore / AltStore friendly), no Mac needed.

## How it works

The User-mode Linux kernel is compiled to native arm64 code and linked to an
iOS runtime framework. The kernel runs natively without emulation; userspace
programs run through an [iSH](https://github.com/ish-app/ish)-style threaded
interpreter with SMP support. Guest GPU acceleration is provided by
[KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html)
(Vulkan → Metal).

This sits between a full system emulator (like UTM) and a userspace emulator
(like iSH): a real Linux kernel, only userspace code emulated. Docker
containers, Linux desktops, Wine/Proton and full Android run at decent speed
on modern iOS devices.

## Features

- **Kernel** — mainline 6.18 LTS for Linux and Android guests; namespaces, SELinux, most kernel features
- **CPU** — `arm64`, `arm32`, `x86_64` guest instructions; interpreter and JIT modes
- **GPU** — Vulkan 1.4 via KosmicKrisp; OpenGL 4.6 & GLES 3.2 via Zink; hardware H.264/HEVC encode/decode via VideoToolbox
- **Storage** — virtual disks (UBD, discard), ext2/3/4, erofs, xfs, loop devices, FUSE; guest overlay persists across boots
- **Network** — full Linux networking stack, guest access via libslirp, automatic loopback forwards for dev servers

## Install

1. Grab the latest unsigned IPA from the
   [GitHub Actions builds](https://github.com/Kimi-syl/PocketVM/actions)
   (`Build Kernarium IPA (unsigned)` workflow artifacts).
2. Sideload it with LiveContainer, SideStore or AltStore.
   iOS 26 or later is required. JIT via StikDebug is optional but recommended.
3. Open PocketVM, choose a guest (Debian recommended), download, boot.
4. Optionally enable coding agents for that guest in the store before first
   boot, or use **Prepare agents** on an existing guest.

> Note: fully shut down a guest before switching to another one. Guest data
> lives in a persistent overlay, so your files and installed agents survive
> reboots and re-downloads of the base image.

## Upstream

PocketVM is based on **Kernarium** by [imxieyi](https://github.com/imxieyi/Kernarium),
including the Andarium Android app sources under [`Andarium/`](/Andarium/).
All core runtime credit goes upstream; this fork adds the guest store, agent
installers, port forwarding and CI IPA packaging. See [`AGENTS.md`](/AGENTS.md)
and [`docs/`](/docs/) for building or embedding the runtime.

## License

GPL-2.0-or-later, except where a file's SPDX header says otherwise; see
[`LICENSES/`](/LICENSES/).
