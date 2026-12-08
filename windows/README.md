# Kill Switch for Windows: technical notes

C# / WPF (.NET 10), shipped as one self-contained `.exe` for x64 and arm64. Runs as the current user, without administrator rights. For installation, see the [main README](../README.md).

## Layout

| Path | What it is |
|---|---|
| `KillSwitch.Core/` | Platform-independent logic: allow list, STUN, Cloudflare trace, country lookup, AI service checks, the decision loop (`ConnectionWatch`) |
| `KillSwitch.Tests/` | Unit tests for the core (xUnit) |
| `KillSwitch/Platform/` | Windows parts: process listing and pausing (`Native`, `Guard`), settings, log, system proxy, autostart, Start menu apps, self-test |
| `KillSwitch/Protection.cs` | Connects the checks to the guard: a positive check grants a 6-second permit; without a fresh permit the apps are paused |
| `KillSwitch/MainWindow.xaml` | Window: Protection, Apps, Settings, Log |

## Pausing apps

A selected app is the folder of its `.exe` (for example `%LOCALAPPDATA%\Programs\cursor\`), so helper processes inside the same folder are covered. When the `.exe` sits in a broad folder (Program Files root, Downloads, System32…), only that exact executable is matched.

While there is no permit, every matching process of the current logon session **and all of its descendants** (extension hosts, terminals, CLIs) are paused with `NtSuspendProcess`; they are resumed with `NtResumeProcess`. Each process is identified by PID and creation time, so a reused PID is never touched. Never paused: the selected VPN and its subtree, Kill Switch, its parents and its watchdog, and core Windows processes (Explorer, DWM and others).

## Crash safety

Every pause is written to `%LOCALAPPDATA%\KillSwitch\paused.json`. When protection starts, Kill Switch launches a copy of itself with `--watchdog <pid>` that waits for the main process to exit; if it crashed or was killed, the watchdog resumes everything from the journal. The next launch also resumes anything left in the journal, and **Settings → Restore processes** does it manually.

## Checks

The same as on macOS: STUN to `stun.l.google.com:19302` in direct/TUN mode with an HTTPS trace to `https://1.1.1.1/cdn-cgi/trace` as fallback; in proxy mode only the HTTPS trace through the proxy. The proxy is read from `HKCU\…\Internet Settings` (`ProxyServer` in any WinINet form: `host:port`, `https=…`, `socks=…`, or a PAC URL); if the VPN client works as a local SOCKS5 proxy without setting the system proxy, enter it in **Settings → Proxy for checks** (Прокси для проверки), e.g. `socks5://127.0.0.1:10808`. Probe timeout 2.5 s, results older than 3 s are ignored, a missing answer does not renew the permit but does not pause by itself. AI services (Claude, ChatGPT, Codex, Cursor, Perplexity, Windsurf) are matched by the app's folder and file name and checked every 15 s (every 3 s while mismatched).

IPv6 leak check: every 30 s (every 5 s while leaking); an IPv6 exit outside the allowed country (or, for IP-only rules, in another country than the IPv4 exit) pauses the apps (`ipv6_leak`). DNS check: `whoami.akamai.net` shows the resolver actually used; a private or fake-ip address means the VPN client handles DNS; a resolver in another country is a warning only.

## Files

| Path | Contents |
|---|---|
| `%LOCALAPPDATA%\KillSwitch\settings.json` | Apps, VPN, allow list, options, country cache, pause history |
| `%LOCALAPPDATA%\KillSwitch\Logs\KillSwitch.log` | Log (a new file each day; the previous day is kept) |
| `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\KillSwitch` | Login item, when enabled |

## Building and testing

```sh
dotnet test windows/KillSwitch.Tests
dotnet publish windows/KillSwitch/KillSwitch.csproj -c Release -r win-x64 -o out
out/KillSwitch.exe --selftest   # pauses and resumes a throwaway process tree, report in %LOCALAPPDATA%\KillSwitch\selftest.txt
```

CI runs the unit tests, the self-test and a startup smoke test on every pull request, and uploads the `.exe` as a build artifact.
