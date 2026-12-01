# Kill Switch for macOS: technical notes

This document describes how Kill Switch works internally. For installation and setup, see the [main README](../README.md). The app interface is in Russian; UI labels are given in English with the original in parentheses where it helps to find them.

## Overview

The main screen shows the IPv4 address that Google STUN sees for a UDP request from this Mac, plus the response time in milliseconds. Kill Switch sends an IPv4 STUN Binding Request to `stun.l.google.com:19302` at launch, whenever the network path changes, once a minute and when you click **Refresh IP** (Обновить IP). If no fresh answer arrives within the timeout, the screen shows "Could not determine" (Не удалось определить). With split routing, other apps and HTTPS traffic may use a different exit.

The sidebar holds the tabs: Protection (globe), Apps (four squares), Settings (gear), Log (line chart) and Statistics (bars). The window is resizable. **Copy log** (Скопировать журнал) copies a summary and the log (up to 300 events, local time).

To turn protection on: connect the VPN, choose the apps to protect and the VPN client in Settings, click **Allow** (Разрешить) with the displayed address or enter allowed IPv4 addresses separated by commas, then click the switch on the main screen. Refreshing the measurement does not change the rule by itself. The SOCKS5 check was removed: in TUN mode apps do not go through the SOCKS port, so it was checking the wrong route.

Diagnostics for any selected `.app` take three snapshots of its TCP/UDP sockets via `nettop`. Processes of the current user and helpers inside the bundle are identified by executable path and start time. If no connections are visible, repeat the measurement during network activity. Local interfaces and remote addresses do not confirm the client's public address behind NAT or a proxy, and these observations never grant permission to resume an app.

**Check IP and interfaces…** (Проверить IP и интерфейсы…) lists macOS interfaces, their local addresses, the external IPv4 and the current system route to the check host. It is a diagnostic tool only.

ON means local process control is running. Closing the window leaves it running. Quitting with ⌘Q or turning protection off resumes every process Kill Switch has paused.

## How protection decides

Protection watches the selected VPN's main process, macOS network route changes and the IPv4 returned by the checks. While the VPN is running and the network is available, each check sends a new request with a unique ID. Permission is granted only when every check reports an address (or country) from the allowed list.

When the VPN quits, the route disappears, an error occurs or the IP does not match, the selected processes are paused. Resuming requires a running VPN and a new successful check. In a test with two seconds of lost responses, the paused process kept its PID and continued counting from the next value. Whether a remote session survives also depends on the app and its server.

While there is no permission, the background guard periodically pauses current-user processes whose executables live inside the selected app bundles, including instances launched later. After a successful check they are resumed. Requests show the address of the diagnostic traffic; data may still leave during the moment a drop is being detected or over connections that were already open.

The selected apps are remembered. Protection is turned on manually by default; **Turn on protection at launch** (Включать защиту при запуске Kill Switch) starts it automatically when a rule is configured. Until Kill Switch is running, processes are not controlled. If the interface crashes, the guard releases its own pauses when the control pipe closes. If the guard itself exits, the interface or the next launch restores processes from a local journal. Settings also have a **Restore processes** (Восстановить процессы) button. If the window is unavailable, run this from the folder with the build:

```sh
./KillSwitch.app/Contents/Helpers/KillSwitchGuard --recover
```

The build script produces a universal (arm64 + x86_64) app for macOS 13 and later with an ad hoc signature. The system network filter is only available in a separately signed and provisioned build.

## Log

Each entry is one technical line: an event and its fields. The log is kept in the app (300 events) and is also written to `~/Library/Logs/KillSwitch/KillSwitch.log` (up to two files of 2 MB). The file opens in Console and is available even if the app window does not open. **Copy log** prepends a `=== summary ===` block with the current settings and state.

What is logged: launch and exit (`app_started`, `app_exiting`, `previous_session_ended_unexpectedly` when the previous run ended without a clean exit), settings (`settings`, `setting_changed`, `target_selected`, `allowlist_added`), sleep and network (`system_will_sleep`, `system_did_wake`, `network_path` with interfaces), measurements (`stun_measurement`), decisions (`reason=… decision=allow|hold|no_answer`), check method changes (`probe_mode=stun|https_fallback`), the guard (`guard_started`, `guard_state`, `guard_event paused/resumed/pause_failed/resume_failed` with PIDs and process names, `guard_exited`), pause duration (`pause_ended duration_ms=… paused_by=… ended_by=…`), recovery, the menu bar icon and environment warnings.

### Daily rotation

When a new day starts (at midnight or on the first event of the day), the in-app log and `KillSwitch.log` start over. The previous day's file is kept as `KillSwitch-previous-day.log`; older ones are deleted. Pause history used for statistics is not cleared.

## Checks, countries and proxy mode

The **Allowed IPv4 and countries** (Разрешённые IPv4 и страны) field accepts IPv4 addresses and two-letter country codes separated by commas: `203.0.113.10, NL, DE`. **Allow &lt;IP&gt;** and **Allow country** add the current address or its country. The country of the STUN address is looked up via api.country.is (fallback: ipinfo.io) once per new IP and cached. If a country is needed for a decision but is still unknown, permission is not extended (`reason=country_unknown`).

The main screen shows the IP and country seen by STUN (UDP) and by an HTTPS request to `https://1.1.1.1/cdn-cgi/trace` (the same path apps use). The HTTPS line appears when its address differs from STUN. While protection is off, it refreshes once a minute, on network changes and on **Refresh IP**. While protection is on, the line and the service icons take their data directly from the protection checks and are redrawn only when something changes; no separate requests are made for the screen.

The mode is detected automatically on every check:
- **No system proxy** (VPN in TUN mode, or no VPN): the main check is STUN; if STUN does not answer, an HTTPS trace is sent over the same route.
- **macOS system proxy enabled** (v2rayN, Hiddify, Clash, Happ in proxy mode): UDP bypasses the proxy, so STUN is skipped and the only check is an HTTPS trace through the system proxy. The log shows `route_mode=proxy …` or `route_mode=direct`.

The STUN request is retransmitted every 0.3 s within the timeout. The check timeout is 2.5 s, results older than 3 s are rejected, and the guard's permission lasts 6 s unless renewed. A missing answer does not renew permission but does not pause immediately either. An immediate pause happens on an IP or country mismatch, when the VPN stops or when the network disappears.

## Processes launched by an app

While there is no permission, the guard freezes not only the processes inside the selected `.app` bundles but also all of their descendants in the process tree: extension hosts and the programs they start (for example from `~/.vscode/extensions`), the built-in terminal and the commands run in it. In the log these are marked `(child)`. Never frozen: the VPN (its path is passed to the guard with `--vpn`, and its whole subtree is excluded), the guard itself and the Kill Switch window, together with all their ancestors.

## Leak checks

Next to the **What IP services see** card on the main screen, the **Leak checks** card shows whether the selected VPN is running, plus IPv6 and DNS status.

- **IPv6:** a request to an IPv6-only address (`[2606:4700:4700::1111]/cdn-cgi/trace`, fallback `ipv6.icanhazip.com`). No route means "IPv6 closed". If there is an answer, the country of the IPv6 exit is compared with the country in the rule or, if the rule contains only IPs, with the country of the IPv4 exit. A mismatch means "IPv6 bypasses VPN" and, while protection is on, the apps are paused (`reason=ipv6_leak`; checked every 30 s, every 5 s during a leak).
- **DNS:** `whoami.akamai.net` returns the address of the DNS resolver that actually serves the Mac. A fake-IP or private address means "DNS via VPN"; the same country as the exit means "DNS in the same country"; another country is a warning without a pause. In system proxy mode the status is "DNS via proxy".

## Confirmations, login item, adding apps

Turning protection off (button, switch, menu bar icon, Dock), quitting (⌘Q, menu bar icon, Dock) while protection is on, and removing an app from the list while protection is on all require confirmation in an app-styled dialog. Quitting during macOS shutdown or restart is not blocked.

**Launch Kill Switch at login** (Запускать Kill Switch при входе в macOS) registers the app as a login item (`SMAppService`); if macOS asks for approval, System Settings → Login Items opens.

Apps can be added while protection is on: protection restarts with the new list (`protection_restart`).

## Multiple apps

The **Apps** page lists every app in `/Applications` (including subfolders) and `~/Applications` with icons and toggles, a search field at the top, AI apps in a separate block, and **Other app…** (Другое приложение…) for apps in other folders. On the main screen, protected apps are shown as icons (name on hover, a click opens the page). All of them share one rule and one VPN and are paused together. The service check runs for each AI app in the list; if at least one service sees an address outside the rule, all apps are paused.

## Checks from the service itself

For Claude, ChatGPT, Codex, Cursor, Perplexity and Windsurf, Kill Switch asks the service which IP it sees (`https://<service>/cdn-cgi/trace`, for example `claude.ai`, `chatgpt.com`, `cursor.com`). This catches the case where the VPN client's routing rules send the service outside the tunnel while the general checks (Google STUN, Cloudflare 1.1.1.1) go through the tunnel and look fine. The service is matched by the name and bundle ID of the selected app. The check runs every 15 s (every 3 s while the service sees a foreign address). If the service sees an address or country outside the rule, the apps are paused immediately (`reason=service_ip_mismatch`). No answer from the service is not a reason to pause. Gemini and GitHub Copilot have no such endpoint: Google and GitHub do not report the client IP, so only the general checks apply. If the VPN client routes by process name rather than by host, Kill Switch's request may take a different path from the app's own requests.

## Statistics

The bar chart button in the sidebar. Shows pauses for today and the last 7 days (count, total time, longest, average), pause causes and the last 30 pauses. History is stored locally (up to 2,000 pauses).

## Network filter experiment

The host saves the selected identifiers in an `NEFilterManager` configuration and requests activation of a separate system extension. The selection covers the app and any nested `.app`, `.xpc` and `.appex` bundles with the same Team ID. The system filter requires a Team ID; local mode matches the executable path against the selected bundle.

The `NEFilterDataProvider` receives new flows. From the app and process audit tokens it reads the signing identifier and Team ID; a match with the selection results in a drop verdict. Explicit IPv4/IPv6 rules are provided for loopback, including the local SOCKS address. The rule applies to all new recognised connections of the selected app regardless of IP. This is a blocking trial mode; automatic permission by exit IP is not implemented yet.

All other and unrecognised flows are allowed. Attribution errors, standalone processes outside the bundle, already open connections, system-wide intermediaries and macOS behaviour when the extension fails still need testing. For the system experiment the window shows the configuration state; the status of active protection needs separate confirmation. The remove button deletes this filter's configuration and requests deactivation of the extension. Closing the window does not by itself remove an approved system configuration.

## Building and verification

Run from the source folder with Xcode Command Line Tools, Python 3 and the macOS SDK installed. The destination path must not exist yet. Build in a local folder outside a synced Desktop, where a file provider may add FinderInfo that breaks the app signature.

```sh
build_dir=$(mktemp -d)
sh scripts/build-filter.sh "$build_dir/KillSwitch.app"
sh scripts/verify-policy.sh
sh scripts/verify-filter.sh /Applications/Claude.app
python3 Verification/verify_guard.py "$build_dir/KillSwitch.app/Contents/Helpers/KillSwitchGuard"
python3 Verification/verify_outage.py "$build_dir/KillSwitch.app/Contents/Helpers/KillSwitchGuard"
"$build_dir/KillSwitch.app/Contents/MacOS/KillSwitch" --diagnose
```

The policy check runs all 12 scenarios; with full Xcode, SwiftPM runs the same scenarios via `swift test`. The filter check reads the signatures of the installed Claude app and its Electron helpers, verifies selection by either of the two tokens on simulated data, the absence of a match for a different developer team, registration of the provider class and handling of diagnostic responses. The test does not install the extension.

## Preparing a signed trial

Build with the `BUNDLE_ID` of a registered app and the `TEAM_ID` of your developer team. The extension identifier is formed by appending `.filter`. Configure System Extension Install for the host and Network Extensions for both host and extension. Developer ID distribution requires the `content-filter-provider-systemextension` entitlement. Set up an app group and the matching `NEMachServiceName` in the extension, and use provisioning profiles for exactly these App IDs. Before installing to `/Applications`, check the embedded extension, the outer app signature, entitlements and profile matching. No credentials are included.

On a test Mac, first confirm that both the selected app and a control app can connect with the filter off. Turn the filter on, grant the permissions macOS requests, then open new connections from both apps to a monitored endpoint and record on the receiving side whether only the control connection gets through. Repeat for IPv6 and the local proxy, and check already open connections and recovery after removing the filter. Automatic permission by IP and session preservation on a drop remain separate stages.

Apple documentation: [choosing a network extension deployment method](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment), [Network Extension entitlements](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension).
