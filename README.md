<div align="center">

<img src="docs/icon.png" width="128" alt="Kill Switch">

# Kill Switch

**Pauses selected apps the moment your VPN drops and resumes them exactly where they left off once the connection is back.**

[![Download](https://img.shields.io/github/v/release/ka1oda/killswitch?label=download&style=for-the-badge&color=a1f5bf&labelColor=0e1613)](https://github.com/ka1oda/killswitch/releases/latest)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-a1f5bf?style=for-the-badge&labelColor=0e1613)
![Apple Silicon and Intel](https://img.shields.io/badge/Apple%20Silicon%20%2B%20Intel-a1f5bf?style=for-the-badge&labelColor=0e1613)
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
| 🕳 **IPv6 and DNS leak detection** | IPv6 traffic bypassing the VPN triggers a pause; a DNS server in another country triggers a warning |
| 🔀 **TUN and proxy modes** | The VPN client's mode is detected automatically |
| 📊 **Statistics and log** | Number, causes and duration of pauses |
| 🔓 **No admin rights** | No administrator password, no system extensions |
| 🪶 **Lightweight** | About 1% CPU with the window closed |

## Installation

### 1. Download

Get the latest version from the **[Releases](https://github.com/ka1oda/killswitch/releases/latest)** page: `KillSwitch-x.y.z.zip`. Unzip it and move **Kill Switch** to the Applications folder.

### 2. Allow it to run

Kill Switch is free and is not notarized by Apple (notarization requires a paid developer account, $99 per year), so macOS blocks it on first launch. You only need to allow it **once**:

1. Open Kill Switch. When the warning appears, click **Done**.
2. Open **System Settings → Privacy & Security**.
3. In the Security section, find the message about Kill Switch, click **Open Anyway** and confirm.

<details>
<summary>Alternative: a Terminal command</summary>

```sh
xattr -cr /Applications/KillSwitch*.app
```

This removes the "downloaded from the internet" flag, after which the app opens without a warning.
</details>

> 🛡 Every release is scanned on [VirusTotal](https://www.virustotal.com); the report link is in the release notes. The full source code is available in this repository.

### 3. Setup

1. In **Apps** (Приложения), turn on the apps you want to protect.
2. In **Settings → Choose VPN…** (Настройки → Выбрать VPN…), select your VPN client (Happ, Hiddify, Clash Verge, v2rayN and others).
3. Connect the VPN and click **Allow &lt;IP&gt;** (Разрешить &lt;IP&gt;) or **Allow country** (Разрешить страну).
4. On the main screen, click the switch to **turn protection on**.

For always-on protection, enable **Launch Kill Switch at login** and **Turn on protection at launch** in Settings.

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

The log is stored locally only: `~/Library/Logs/KillSwitch/`.

## Building from source

Requires a Mac with [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) (`xcode-select --install`).

```sh
git clone https://github.com/ka1oda/killswitch.git
cd killswitch
sh Build.command
```

`Build.command` quits a running Kill Switch, removes previous builds, installs the new version to `~/Applications` and launches it. macOS does not block apps you build locally. Internals are described in [Source/README.md](Source/README.md).
