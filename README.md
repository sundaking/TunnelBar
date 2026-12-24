<p align="center">
  <img src="assets/icon.png" alt="TunnelBar icon" width="128" height="128">
</p>

<h1 align="center">TunnelBar</h1>

<p align="center">A lightweight native macOS menu bar manager for persistent <code>ssh -NT</code> port-forwarding tunnels configured in <code>~/.ssh/config</code>.</p>

<p align="center">
  <img src="assets/screenshot.png" alt="TunnelBar menu" width="320">
</p>

- **Native Swift / AppKit** (`LSUIElement`, no Dock icon, ~25 MB RAM)
- **Works with any `~/.ssh/config` host:** auto-discovers your `Host` entries and `LocalForward` ports—no manual LaunchAgent setup required
- **Fast drop detection & auto-reconnect:** manages a dedicated `launchd` user agent (`ServerAliveInterval=5`, `ServerAliveCountMax=3`, `ThrottleInterval=10`)
- **Zero Terminal tabs required:** connect, disconnect, reconnect, add/rename/remove ports, and open forwarded services right from the menu bar

## Features

- **SSH Host switcher:** automatically reads `Host` blocks from `~/.ssh/config` and lets you switch targets anytime
- **Forwarded Ports submenu:**
  - Live local listening status (`●` / `○`) with one-click **Open in Browser** (`http://127.0.0.1:<port>`)
  - **Add Port…** inserts `LocalForward <port> 127.0.0.1:<port>` into `~/.ssh/config` (preserving `0600` permissions + automatic one-time `.bak` backup) and reconnects
  - **Rename Port…** assigns friendly menu labels (e.g., `Grafana (3000)`)
  - **Remove Port…** removes the `LocalForward` line from `~/.ssh/config` and reconnects the tunnel
  - **Local port-conflict detection:** flags `Port X in use (PID Y)` if another process holds a port
- **Smart log viewer:** filters benign `channel open failed` noise (remote service stopped) while surfacing real SSH failures
- **Optional disconnect notifications** (`UNUserNotificationCenter`), **Launch at Login** toggle, and single-instance `flock`

## Prerequisites

Add any SSH host with `LocalForward` entries and key-based (`BatchMode=yes`) authentication to `~/.ssh/config`:

```sshconfig
Host my-vps
  HostName 203.0.113.10
  User deploy
  LocalForward 3000 127.0.0.1:3000
  LocalForward 8080 127.0.0.1:8080
```

Verify passwordless SSH works once in Terminal (`ssh -o BatchMode=yes my-vps true`) so the host key is saved in `~/.ssh/known_hosts`.

## Install

### Option 1: Download from Releases
1. Download `TunnelBar-universal.zip` from the [Releases](https://github.com/sundaking/TunnelBar/releases) page (universal `arm64` + `x86_64`, macOS 12+).
2. Unzip and drag `TunnelBar.app` to `/Applications/`.
3. Because release builds are ad-hoc signed (not notarized with a paid Apple Developer ID), clear Gatekeeper quarantine once:
   ```sh
   xattr -cr /Applications/TunnelBar.app
   ```

### Option 2: Build from source
Requires Xcode Command Line Tools (`xcode-select --install`):

```sh
git clone https://github.com/sundaking/TunnelBar.git
cd TunnelBar
./build.sh
open -a TunnelBar
```

## Related menu bar apps

- **[ClamBar](https://github.com/sundaking/ClamBar)** — lightweight on-demand macOS menu bar wrapper for ClamAV + local SHA-256 VirusTotal hash lookup
- **[GDriveBar](https://github.com/sundaking/GDriveBar)** — lightweight native macOS menu bar wrapper for mounting Google Drive via `rclone` + FUSE-T
- **[PortBar](https://github.com/sundaking/PortBar)** — zero-dependency native macOS menu bar monitor and process killer for local listening TCP dev ports

## License

[MIT](LICENSE)
