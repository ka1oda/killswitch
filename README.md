<div align="center">

<img src="docs/icon.png" width="128" alt="Kill Switch">

# Kill Switch

**Pauses selected apps the moment your VPN drops and resumes them exactly where they left off once the connection is back.**

[![Download](https://img.shields.io/github/v/release/ka1oda/killswitch?label=download&style=for-the-badge&color=a1f5bf&labelColor=0e1613)](https://github.com/ka1oda/killswitch/releases/latest)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-a1f5bf?style=for-the-badge&labelColor=0e1613)
![Windows 10/11](https://img.shields.io/badge/Windows-10%20%7C%2011-a1f5bf?style=for-the-badge&labelColor=0e1613)
[![MIT](https://img.shields.io/badge/license-MIT-a1f5bf?style=for-the-badge&labelColor=0e1613)](LICENSE)

Free · Open source · No admin password · No accounts, no telemetry

<!-- Main screen screenshot: put it in docs/screenshot.png and uncomment
<img src="docs/screenshot.png" width="820" alt="Kill Switch main screen">
-->

</div>

---

## About

A classic kill switch **cuts off all network access** when the VPN drops. Open connections break, apps fail mid-operation, and unfinished AI responses are lost.

Kill Switch takes a different approach: **the selected apps are paused**. While the VPN is down, their processes do not run at all and cannot send anything outside the tunnel. When the connection is restored, they continue from exactly where they stopped, with no restart and no lost state.

Only **the apps you choose** are affected. Everything else, including your browser and messengers, keeps working as usual.

> The app interface is currently in Russian. Button names below are given in English with the original label in parentheses.

## Features

|   |   |
|---|---|
| ⏸ **Pause instead of disconnect** | The app freezes and later resumes from the same point |
| 🎯 **Per-app protection** | Selected apps and every process they launch: VS Code extensions, Claude Code, Codex, the editor's built-in terminal |
| 🌍 **IP and country rules** | For example `203.0.113.10, NL, DE`: a single address or an entire country |
| 🤖 **Checks from the AI service itself** | Claude, ChatGPT, Codex, Cursor, Perplexity and Windsurf report which IP address they see you from |
| 🕳 **IPv6 and DNS leak detection** | IPv6 traffic bypassing the VPN triggers a pause; a DNS server in another country triggers a warning (macOS) |
| 🔀 **TUN and proxy modes** | The VPN client's mode is detected automatically |
| 📊 **Statistics and log** | Number, causes and duration of pauses |
| 🔓 **No admin rights** | No administrator password, no drivers or system extensions |
| 🪶 **Lightweight** | About 1% CPU with the window closed |

## Installation

Download the latest version from the **[Releases](https://github.com/ka1oda/killswitch/releases/latest)** page.

> 🛡 Every release is scanned on [VirusTotal](https://www.virustotal.com); the report links are in the release notes. The full source code is available in this repository.

### macOS

**Quick install (recommended).** Open Terminal and paste:

```sh
curl -fsSL https://raw.githubusercontent.com/ka1oda/killswitch/main/install.sh | sh
```

The script downloads the latest release, replaces an older copy and opens Kill Switch. Run the same command to update. A file downloaded this way is not marked as "downloaded from the internet", so macOS does not ask you to allow the app. The script is short; you can [read it](install.sh) before running.

**Manual install:**

1. Download `KillSwitch-x.y.z-macos.zip`, unzip it and move **Kill Switch** to the Applications folder.
2. Kill Switch is free and is not notarized by Apple (notarization requires a paid developer account, $99 per year), so macOS blocks it on first launch. You only need to allow it **once**:
   - Open Kill Switch. When the warning appears, click **Done**.
   - Open **System Settings → Privacy & Security**.
   - In the Security section, find the message about Kill Switch, click **Open Anyway** and confirm.

<details>
<summary>Alternative: a Terminal command</summary>

```sh
xattr -cr /Applications/KillSwitch*.app
```

This removes the "downloaded from the internet" flag, after which the app opens without a warning.
</details>

### Windows

1. Download `KillSwitch-x.y.z-windows-x64.exe` (most PCs) or `-arm64.exe` (Windows on ARM, e.g. Snapdragon laptops).
2. Run it. Nothing needs to be installed; keep the file anywhere you like, for example in `Documents`.
3. The build is not signed with a paid certificate, so Windows SmartScreen may show **"Windows protected your PC"** on first launch. Click **More info → Run anyway**.

Kill Switch lives in the notification area (system tray). Closing the window keeps it running; quit from the tray icon menu.

### 3. Setup

1. In **Apps** (Приложения), turn on the apps you want to protect.
2. In **Settings → Choose VPN…** (Настройки → Выбрать VPN…), select your VPN client (Happ, Hiddify, Clash Verge, v2rayN and others). If you connect through a SOCKS5/HTTP proxy or a VPN on your router instead of a VPN app, tick **Without a VPN app** (Без VPN-приложения): then only the IP checks decide.
3. Connect the VPN and click **Allow &lt;IP&gt;** (Разрешить &lt;IP&gt;) or **Allow country** (Разрешить страну).
4. On the main screen, click the switch to **turn protection on**.

For always-on protection, enable **Launch Kill Switch at login** and **Turn on protection at launch** in Settings.

On Windows, choose the VPN client's `.exe` (for example in `C:\Program Files`), and add apps from the Start menu list or with **Other app…** (Другое приложение…).

## Statuses

| Status | Meaning |
|---|---|
| 🟢 **Protection on** (Защита включена) | The VPN is connected, the IP matches your rules, apps are running |
| 🟠 **Checking connection** (Проверяем соединение) | A check is in progress; apps are paused for now |
| 🟠 **Apps paused** (Приложения на паузе) | The VPN dropped, the IP changed or a leak was found; waiting for the connection to recover |
| 🔴 **Protection off** (Защита выключена) | Kill Switch is not controlling any apps |

## Privacy

Kill Switch does not collect or send any user data. To check the connection, it contacts only these hosts:

| Host | Purpose |
|---|---|
| `stun.l.google.com` | External IP address (UDP) |
| `1.1.1.1`, `[2606:4700:4700::1111]` (Cloudflare) | External IP address and country over HTTPS, IPv6 check |
| `ipv6.icanhazip.com` | Fallback IPv6 check |
| `whoami.akamai.net` | Which DNS server is actually in use |
| `api.country.is`, `ipinfo.io` | Country of an IP address, once per new address |
| `claude.ai`, `chatgpt.com`, `cursor.com` and others | Which IP address the protected service sees |

The log is stored locally only: `~/Library/Logs/KillSwitch/` on macOS, `%LOCALAPPDATA%\KillSwitch\Logs` on Windows.

## Building from source

### macOS

Requires a Mac with [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) (`xcode-select --install`).

```sh
git clone https://github.com/ka1oda/killswitch.git
cd killswitch
sh Build.command
```

`Build.command` quits a running Kill Switch, removes previous builds, installs the new version to `~/Applications` and launches it. macOS does not block apps you build locally. Internals are described in [Source/README.md](Source/README.md).

### Windows

Requires the [.NET 10 SDK](https://dotnet.microsoft.com/download).

```sh
git clone https://github.com/ka1oda/killswitch.git
cd killswitch
dotnet publish windows/KillSwitch/KillSwitch.csproj -c Release -r win-x64 -o out
```

The result is a single `out\KillSwitch.exe`. Internals are described in [windows/README.md](windows/README.md).
