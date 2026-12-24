import AppKit
import Foundation
import Darwin
import UserNotifications

// MARK: - Single instance

private var lockFD: Int32 = -1

private func acquireSingleInstanceLock() -> Bool {
    let support = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/TunnelBar")
    try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
    let lockPath = (support as NSString).appendingPathComponent(".tunnelbar.lock")
    lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
    if lockFD < 0 { return false }
    return flock(lockFD, LOCK_EX | LOCK_NB) == 0
}

// MARK: - Persistence

private struct PortPreferences: Codable, Equatable {
    var manualPorts: [Int] = []
    var hiddenPorts: [Int] = []
    /// Optional display names keyed by port number.
    var portLabels: [Int: String] = [:]
}

private struct AppSettings: Codable, Equatable {
    /// Selected Host alias from ~/.ssh/config.
    var sshHost: String = ""
    /// When false, SSH tunnel stays unloaded across reboots until Connect.
    var tunnelEnabled: Bool = false
    /// One macOS notification when a healthy tunnel drops (off by default).
    var notifyOnDisconnect: Bool = false
}

private enum TunnelBarSupport {
    static var dir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TunnelBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private enum SettingsStore {
    private static var baseURL: URL { TunnelBarSupport.dir.appendingPathComponent("settings.json") }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: baseURL),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    static func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: baseURL, options: .atomic)
    }
}

private enum PortStore {
    private static var baseURL: URL { TunnelBarSupport.dir.appendingPathComponent("ports.json") }

    static func load() -> PortPreferences {
        guard let data = try? Data(contentsOf: baseURL),
              let prefs = try? JSONDecoder().decode(PortPreferences.self, from: data) else {
            return PortPreferences()
        }
        return prefs
    }

    static func save(_ prefs: PortPreferences) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        try? data.write(to: baseURL, options: .atomic)
    }
}

private final class PortLabelPickerSync: NSObject {
    private let ports: [Int]
    private let labels: [Int: String]
    private weak var nameField: NSTextField?

    init(ports: [Int], labels: [Int: String], nameField: NSTextField) {
        self.ports = ports
        self.labels = labels
        self.nameField = nameField
    }

    @objc func portChanged(_ sender: NSPopUpButton) {
        let port = ports[sender.indexOfSelectedItem]
        nameField?.stringValue = labels[port] ?? ""
    }
}

private final class PipeBox {
    var data = Data()
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private let queue = DispatchQueue(label: "com.user.tunnelbar.poll", qos: .utility)

    private let uid = getuid()
    private var launchctlDomain: String { "gui/\(uid)" }
    private let serviceLabel = "com.user.tunnelbar.ssh"
    private let barLoginLabel = "com.user.tunnelbar"
    private let plistPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/LaunchAgents/com.user.tunnelbar.ssh.plist")
    private let barLoginPlistPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/LaunchAgents/com.user.tunnelbar.plist")
    private let appPath = "/Applications/TunnelBar.app"
    private let logPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Logs/tunnelbar-ssh.log")
    private let sshConfigPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".ssh/config")

    private struct TunnelState: Equatable {
        var host: String = ""
        var availableHosts: [String] = []
        var loaded: Bool = false
        var pid: Int? = nil
        var uptime: String? = nil
        var established: Bool = false
        var ports: [Int] = []
        var openPorts: Set<Int> = []
        var loginAtStart: Bool = false
        var sshPortCount: Int = 0
        var manualPorts: [Int] = []
        /// Local port -> foreign PID when another process holds the port.
        var portConflicts: [Int: Int] = [:]
        /// Short hint for menu/tooltip (log line, conflicts, partial forwards).
        var statusDetail: String? = nil
    }

    private var currentState = TunnelState()
    private var menuIsOpen = false
    private var portPrefs = PortPreferences()
    private var appSettings = AppSettings()
    private var modalAccessoryHelper: NSObject?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        portPrefs = PortStore.load()
        appSettings = SettingsStore.load()

        let hosts = parseSSHHosts()
        if appSettings.sshHost.isEmpty || !hosts.contains(appSettings.sshHost) {
            if let preferred = pickDefaultHost(from: hosts) {
                appSettings.sshHost = preferred
                SettingsStore.save(appSettings)
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        updateIcon(for: currentState)

        let initialSettings = appSettings
        queue.async { [weak self] in
            self?.applySavedTunnelPreference(settings: initialSettings)
            self?.refreshStatus()
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuildMenu(state: currentState)
        refreshStatus()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    // MARK: - Status bar icon

    private enum StatusBadge {
        case none
        case green
        case redX
    }

    private func updateIcon(for state: TunnelState) {
        guard let button = statusItem.button else { return }
        let symbolName: String
        var tooltip: String
        let tint: NSColor
        let badge: StatusBadge
        let hostLabel = state.host.isEmpty ? "SSH Tunnel" : "SSH Tunnel (\(state.host))"

        if state.established {
            symbolName = "network"
            tooltip = "\(hostLabel): Connected (\(state.openPorts.count)/\(state.ports.count) local forwards)"
            tint = .labelColor
            badge = .green
        } else if state.loaded && state.pid != nil {
            symbolName = "network"
            tooltip = "\(hostLabel): Connecting…"
            tint = .systemOrange
            badge = .none
        } else {
            symbolName = "network"
            tooltip = state.loaded ? "\(hostLabel): Disconnected" : "\(hostLabel): Stopped"
            tint = .secondaryLabelColor
            badge = .redX
        }
        if let detail = state.statusDetail, !detail.isEmpty {
            tooltip += "\n\(detail)"
        }

        button.title = ""
        if let img = makeStatusBarImage(symbolName: symbolName, tint: tint, badge: badge) {
            button.image = img
            button.contentTintColor = nil
        } else {
            button.image = nil
            button.title = state.established ? "TB●" : "TB○"
        }
        button.toolTip = tooltip
    }

    private func makeStatusBarImage(symbolName: String, tint: NSColor, badge: StatusBadge) -> NSImage? {
        var symConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        symConfig = symConfig.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "TunnelBar")?
            .withSymbolConfiguration(symConfig) else {
            return nil
        }

        let canvas = NSSize(width: 18, height: 18)
        let image = NSImage(size: canvas)
        image.lockFocus()
        defer { image.unlockFocus() }

        let symSize = symbol.size
        let origin = NSPoint(
            x: (canvas.width - symSize.width) / 2,
            y: (canvas.height - symSize.height) / 2
        )
        symbol.draw(in: NSRect(origin: origin, size: symSize))

        let radius: CGFloat = 2.75
        let center = NSPoint(x: canvas.width - radius - 1.5, y: canvas.height - radius - 1.5)
        switch badge {
        case .green:
            let dot = NSBezierPath(ovalIn: NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2
            ))
            NSColor.white.setStroke()
            dot.lineWidth = 1
            NSColor.systemGreen.setFill()
            dot.fill()
            dot.stroke()
        case .redX:
            var xConfig = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
            xConfig = xConfig.applying(NSImage.SymbolConfiguration(hierarchicalColor: .systemRed))
            if let xSym = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(xConfig) {
                let sz = xSym.size
                xSym.draw(in: NSRect(
                    x: center.x - sz.width / 2,
                    y: center.y - sz.height / 2,
                    width: sz.width,
                    height: sz.height
                ))
            }
        case .none:
            break
        }

        image.isTemplate = false
        return image
    }

    // MARK: - Menu

    private func rebuildMenu(state: TunnelState) {
        menu.removeAllItems()

        let statusTitle: String
        if state.host.isEmpty {
            statusTitle = "No SSH Host configured in ~/.ssh/config"
        } else if state.established {
            var extra = ""
            if let pid = state.pid { extra += "PID \(pid)" }
            if let up = state.uptime { extra += (extra.isEmpty ? "" : " · ") + up }
            statusTitle = "Connected" + (extra.isEmpty ? "" : " (\(extra))")
        } else if state.loaded && state.pid != nil {
            statusTitle = "Connecting…"
        } else if state.loaded {
            statusTitle = "Disconnected (waiting to retry)"
        } else {
            statusTitle = "Stopped (unloaded)"
        }

        let headerTitle = state.host.isEmpty ? "TunnelBar" : "SSH Tunnel — \(state.host)"
        menu.addItem(disabledItem(headerTitle))
        menu.addItem(disabledItem("● \(statusTitle)"))

        if let detail = state.statusDetail, !detail.isEmpty {
            menu.addItem(disabledItem("⚠ \(truncateMenu(detail, max: 72))"))
        }

        menu.addItem(.separator())

        if state.loaded {
            let reconnect = NSMenuItem(title: "Reconnect", action: #selector(reconnectTunnel), keyEquivalent: "r")
            reconnect.target = self
            reconnect.isEnabled = !state.host.isEmpty
            menu.addItem(reconnect)

            let stop = NSMenuItem(title: "Disconnect (Unload)", action: #selector(stopTunnel), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        } else {
            let start = NSMenuItem(title: "Connect (Load)", action: #selector(startTunnel), keyEquivalent: "")
            start.target = self
            start.isEnabled = !state.host.isEmpty
            menu.addItem(start)
        }

        menu.addItem(.separator())

        // Host switcher submenu
        let hostMenuTitle = state.host.isEmpty ? "SSH Host (none)" : "SSH Host: \(state.host)"
        let hostItem = NSMenuItem(title: hostMenuTitle, action: nil, keyEquivalent: "")
        let hostSub = NSMenu()
        if state.availableHosts.isEmpty {
            hostSub.addItem(disabledItem("Add a Host entry to ~/.ssh/config"))
        } else {
            for host in state.availableHosts {
                let fwdCount = parseForwardedPorts(forHost: host).count
                let suffix = fwdCount > 0 ? " (\(fwdCount) forwards)" : ""
                let title = (host == state.host ? "✓ " : "") + host + suffix
                let item = NSMenuItem(title: title, action: #selector(selectHost(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = host
                hostSub.addItem(item)
            }
        }
        hostSub.addItem(.separator())
        let editSSH = NSMenuItem(title: "Open ~/.ssh/config…", action: #selector(openSSHConfig), keyEquivalent: "")
        editSSH.target = self
        hostSub.addItem(editSSH)
        hostItem.submenu = hostSub
        menu.addItem(hostItem)

        // Forwarded ports submenu
        let portsTitle = "Forwarded Ports (\(state.openPorts.count)/\(state.ports.count) local)"
        let portsItem = NSMenuItem(title: portsTitle, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if state.ports.isEmpty {
            sub.addItem(disabledItem("No LocalForward ports configured"))
        } else {
            let manualSet = Set(state.manualPorts)
            let tunnelUp = state.loaded && state.pid != nil
            for port in state.ports {
                let isOpen = state.openPorts.contains(port)
                let item = NSMenuItem(
                    title: portMenuTitle(
                        port: port,
                        isOpen: isOpen,
                        isManual: manualSet.contains(port),
                        conflictPID: state.portConflicts[port],
                        tunnelUp: tunnelUp
                    ),
                    action: #selector(openPort(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = port
                item.isEnabled = isOpen
                sub.addItem(item)
            }
        }
        let addPort = NSMenuItem(title: "Add Port…", action: #selector(addPortPrompt), keyEquivalent: "")
        addPort.target = self
        addPort.isEnabled = !state.host.isEmpty
        sub.addItem(.separator())
        sub.addItem(addPort)

        let rename = NSMenuItem(title: "Rename Port…", action: #selector(renamePortPrompt), keyEquivalent: "")
        rename.target = self
        rename.isEnabled = !state.ports.isEmpty
        sub.addItem(rename)

        let manage = NSMenuItem(title: "Remove Port…", action: #selector(removePortPrompt), keyEquivalent: "")
        manage.target = self
        manage.isEnabled = !state.ports.isEmpty
        sub.addItem(manage)

        portsItem.submenu = sub
        menu.addItem(portsItem)

        menu.addItem(.separator())

        let loginTitle = state.loginAtStart
            ? "✓ Launch TunnelBar at login"
            : "Launch TunnelBar at login"
        let loginItem = NSMenuItem(title: loginTitle, action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        let notifyTitle = appSettings.notifyOnDisconnect
            ? "✓ Notify when tunnel drops"
            : "Notify when tunnel drops"
        let notifyItem = NSMenuItem(title: notifyTitle, action: #selector(toggleDisconnectNotify), keyEquivalent: "")
        notifyItem.target = self
        menu.addItem(notifyItem)

        let logItem = NSMenuItem(title: "View Log…", action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit TunnelBar (tunnel keeps running)",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: - Polling

    private func refreshStatus() {
        let prefs = portPrefs
        let settings = appSettings
        queue.async { [weak self] in
            guard let self = self else { return }
            let state = self.probeState(portPrefs: prefs, settings: settings)
            DispatchQueue.main.async {
                let prev = self.currentState
                guard state != prev else { return }
                self.currentState = state
                self.updateIcon(for: state)
                if self.appSettings.notifyOnDisconnect,
                   prev.established,
                   !state.established,
                   state.loaded {
                    self.postDisconnectNotification(detail: state.statusDetail)
                }
                if self.menuIsOpen {
                    self.rebuildMenu(state: state)
                }
            }
        }
    }

    private func mergedPorts(sshPorts: [Int], prefs: PortPreferences) -> ([Int], [Int]) {
        let hidden = Set(prefs.hiddenPorts)
        let manual = prefs.manualPorts.filter { !hidden.contains($0) }
        var all = Set(sshPorts.filter { !hidden.contains($0) })
        all.formUnion(manual)
        return (all.sorted(), manual.sorted())
    }

    private func probeState(portPrefs: PortPreferences, settings: AppSettings) -> TunnelState {
        var state = TunnelState()
        state.availableHosts = parseSSHHosts()
        state.host = settings.sshHost
        let sshPorts = state.host.isEmpty ? [] : parseForwardedPorts(forHost: state.host)
        state.sshPortCount = sshPorts.count
        let (ports, manual) = mergedPorts(sshPorts: sshPorts, prefs: portPrefs)
        state.ports = ports
        state.manualPorts = manual.filter { !sshPorts.contains($0) }
        state.loginAtStart = loginItemEnabled()

        let printOut = runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(serviceLabel)"])
        if printOut.status == 0 {
            state.loaded = true
            for line in printOut.output.split(separator: "\n") {
                let s = String(line).trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("pid = ") {
                    let num = s.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    if let pid = Int(num), pid > 0 {
                        state.pid = pid
                    }
                }
            }
        }

        if let pid = state.pid {
            let psOut = runCommand("/bin/ps", ["-p", "\(pid)", "-o", "etime="])
            if psOut.status == 0 {
                let etime = psOut.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !etime.isEmpty { state.uptime = etime }
            }

            let lsofOut = runCommand("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP"])
            if lsofOut.status == 0 {
                for line in lsofOut.output.split(separator: "\n") {
                    if line.contains("(ESTABLISHED)") {
                        state.established = true
                    }
                    if line.contains("(LISTEN)") {
                        for port in state.ports {
                            if line.contains(":\(port) ") {
                                state.openPorts.insert(port)
                            }
                        }
                    }
                }
            }
        }

        state.portConflicts = portConflicts(for: state.ports, openPorts: state.openPorts, tunnelPID: state.pid)
        state.statusDetail = buildStatusDetail(state: state)
        return state
    }

    private func truncateMenu(_ text: String, max: Int) -> String {
        if text.count <= max { return text }
        return String(text.prefix(max - 1)) + "…"
    }

    private func listenerPID(port: Int) -> Int? {
        let out = runCommand("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"])
        guard out.status == 0 else { return nil }
        for line in out.output.split(separator: "\n") {
            if let pid = Int(line.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                return pid
            }
        }
        return nil
    }

    private func portConflicts(for ports: [Int], openPorts: Set<Int>, tunnelPID: Int?) -> [Int: Int] {
        var conflicts: [Int: Int] = [:]
        for port in ports where !openPorts.contains(port) {
            guard let holder = listenerPID(port: port) else { continue }
            if holder != tunnelPID {
                conflicts[port] = holder
            }
        }
        return conflicts
    }

    /// SSH forward noise when a browser hits localhost but nothing listens on the remote side.
    private func isBenignForwardLogLine(_ line: String) -> Bool {
        let s = line.lowercased()
        if s.contains("channel") && s.contains("open failed") { return true }
        if s.contains("open failed") && s.contains("connect failed") { return true }
        return false
    }

    private func filteredLogLines(_ content: String) -> (lines: [String], hiddenCount: Int) {
        var kept: [String] = []
        var hidden = 0
        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(line)
            if isBenignForwardLogLine(s) {
                hidden += 1
            } else {
                kept.append(s)
            }
        }
        return (kept, hidden)
    }

    private func readLogTail(maxBytes: UInt64 = 64 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: logPath)) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > maxBytes ? size - maxBytes : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func lastLogHint() -> String? {
        guard let content = readLogTail() else { return nil }
        let patterns: [(String, String)] = [
            ("Permission denied", "Permission denied (authentication)"),
            ("Host key verification failed", "Host key verification failed"),
            ("Connection timed out", "Connection timed out"),
            ("No route to host", "Network unreachable"),
            ("Network is unreachable", "Network unreachable"),
            ("Address already in use", "Local port already in use"),
            ("Could not request local forwarding", "Port forwarding failed"),
            ("remote port forwarding failed", "Remote forwarding failed"),
            ("Broken pipe", "Connection lost"),
            ("Connection reset by peer", "Connection reset"),
            ("Connection refused", "SSH connection refused"),
        ]
        let recent = content.split(separator: "\n").suffix(80).map(String.init)
        for line in recent.reversed() where !isBenignForwardLogLine(line) {
            for (needle, hint) in patterns where line.localizedCaseInsensitiveContains(needle) {
                return hint
            }
        }
        return nil
    }

    private func buildStatusDetail(state: TunnelState) -> String? {
        var parts: [String] = []
        if !state.established, state.loaded {
            if let log = lastLogHint() {
                parts.append(log)
            } else if state.pid == nil {
                parts.append("Waiting for SSH process (check log)")
            }
        }
        if !state.portConflicts.isEmpty {
            let sample = state.portConflicts.sorted(by: { $0.key < $1.key }).prefix(2)
            for (port, pid) in sample {
                parts.append("Port \(port) in use (PID \(pid))")
            }
            if state.portConflicts.count > 2 {
                parts.append("+\(state.portConflicts.count - 2) more port conflict(s)")
            }
        } else if state.pid != nil, state.established {
            let missing = state.ports.count - state.openPorts.count
            if missing > 0 {
                parts.append("\(missing) port(s) not listening yet")
            }
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    private func postDisconnectNotification(detail: String?) {
        let content = UNMutableNotificationContent()
        content.title = "SSH tunnel disconnected"
        content.body = detail ?? "Session lost — open View Log for details."
        let request = UNNotificationRequest(
            identifier: "com.user.tunnelbar.disconnect-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    @objc private func toggleDisconnectNotify() {
        let enable = !appSettings.notifyOnDisconnect
        if !enable {
            appSettings.notifyOnDisconnect = false
            SettingsStore.save(appSettings)
            refreshMenuIfOpen()
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if granted {
                    self.appSettings.notifyOnDisconnect = true
                    SettingsStore.save(self.appSettings)
                } else {
                    self.alert(
                        "Notifications",
                        "Allow notifications for TunnelBar in System Settings to use this option."
                    )
                }
                self.refreshMenuIfOpen()
            }
        }
    }

    private func refreshMenuIfOpen() {
        if menuIsOpen {
            rebuildMenu(state: currentState)
        }
    }

    // MARK: - SSH config parsing & editing

    private func parseSSHHosts() -> [String] {
        guard let content = try? String(contentsOfFile: sshConfigPath, encoding: .utf8) else {
            return []
        }
        var hosts: [String] = []
        var seen = Set<String>()
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[0].lowercased() == "host" else { continue }
            for token in parts.dropFirst() {
                let alias = String(token)
                if alias.contains("*") || alias.contains("?") || alias.hasPrefix("!") { continue }
                if seen.insert(alias).inserted {
                    hosts.append(alias)
                }
            }
        }
        return hosts
    }

    private func pickDefaultHost(from hosts: [String]) -> String? {
        for host in hosts {
            if !parseForwardedPorts(forHost: host).isEmpty {
                return host
            }
        }
        return hosts.first
    }

    private func parseForwardedPorts(forHost targetHost: String) -> [Int] {
        guard !targetHost.isEmpty,
              let content = try? String(contentsOfFile: sshConfigPath, encoding: .utf8) else {
            return []
        }
        var inBlock = false
        var ports = Set<Int>()
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            if first.lowercased() == "host" {
                inBlock = parts.dropFirst().contains { String($0) == targetHost }
                continue
            }
            if inBlock && first.lowercased() == "localforward" && parts.count >= 2 {
                if let port = Int(parts[1]) {
                    ports.insert(port)
                }
            }
        }
        return ports.sorted()
    }

    private func backupSSHConfigOnce() {
        let backup = sshConfigPath + ".bak"
        guard FileManager.default.fileExists(atPath: sshConfigPath),
              !FileManager.default.fileExists(atPath: backup) else { return }
        try? FileManager.default.copyItem(atPath: sshConfigPath, toPath: backup)
    }

    private func writeSSHConfigAtomically(_ content: String) -> String? {
        let dir = (sshConfigPath as NSString).deletingLastPathComponent
        let tmpPath = (dir as NSString).appendingPathComponent(".config.tunnelbar.tmp")
        do {
            try content.write(toFile: tmpPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: tmpPath
            )
            let dest = URL(fileURLWithPath: sshConfigPath)
            let tmp = URL(fileURLWithPath: tmpPath)
            if FileManager.default.fileExists(atPath: sshConfigPath) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: dest)
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: sshConfigPath
            )
            return nil
        } catch {
            try? FileManager.default.removeItem(atPath: tmpPath)
            return error.localizedDescription
        }
    }

    private func addLocalForward(port: Int, host targetHost: String) -> String? {
        guard !targetHost.isEmpty else { return "No SSH Host selected." }
        guard FileManager.default.fileExists(atPath: sshConfigPath) else {
            return "~/.ssh/config not found."
        }
        guard let raw = try? String(contentsOfFile: sshConfigPath, encoding: .utf8) else {
            return "Could not read ~/.ssh/config."
        }
        if parseForwardedPorts(forHost: targetHost).contains(port) {
            return nil
        }
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inBlock = false
        var insertIndex: Int?
        for (i, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                if inBlock { insertIndex = i }
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            if first.lowercased() == "host" {
                if inBlock, insertIndex == nil { insertIndex = i }
                inBlock = parts.dropFirst().contains { String($0) == targetHost }
                if inBlock { insertIndex = i + 1 }
                continue
            }
            if inBlock {
                insertIndex = i + 1
            }
        }
        guard let idx = insertIndex else {
            return "Host \(targetHost) not found in ~/.ssh/config."
        }

        backupSSHConfigOnce()
        lines.insert("  LocalForward \(port) 127.0.0.1:\(port)", at: idx)
        var body = lines.joined(separator: "\n")
        if !body.hasSuffix("\n") { body += "\n" }
        return writeSSHConfigAtomically(body)
    }

    private func removeLocalForward(port: Int, host targetHost: String) -> String? {
        guard !targetHost.isEmpty,
              let raw = try? String(contentsOfFile: sshConfigPath, encoding: .utf8) else {
            return "Could not read ~/.ssh/config."
        }
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inBlock = false
        var removed = false
        lines = lines.filter { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { return true }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { return true }
            if first.lowercased() == "host" {
                inBlock = parts.dropFirst().contains { String($0) == targetHost }
                return true
            }
            if inBlock,
               first.lowercased() == "localforward",
               parts.count >= 2,
               Int(parts[1]) == port {
                removed = true
                return false
            }
            return true
        }
        guard removed else { return nil }
        backupSSHConfigOnce()
        var body = lines.joined(separator: "\n")
        if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
        return writeSSHConfigAtomically(body)
    }

    // MARK: - LaunchAgents

    private func writeSSHTunnelPlist(host: String, runAtLoad: Bool) {
        guard !host.isEmpty else { return }
        let plist: [String: Any] = [
            "Label": serviceLabel,
            "ProgramArguments": [
                "/usr/bin/ssh",
                "-NT",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=yes",
                "-o", "ExitOnForwardFailure=yes",
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=5",
                "-o", "ServerAliveCountMax=3",
                host,
            ],
            "RunAtLoad": runAtLoad,
            "KeepAlive": runAtLoad,
            "ThrottleInterval": 10,
            "StandardErrorPath": logPath,
        ]
        try? FileManager.default.createDirectory(
            atPath: (plistPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        guard let out = try? PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        ) else { return }
        try? out.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
    }

    private func loginItemEnabled() -> Bool {
        if FileManager.default.fileExists(atPath: barLoginPlistPath) { return true }
        return runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"]).status == 0
    }

    private func setLoginItem(enabled: Bool) {
        if enabled {
            guard FileManager.default.fileExists(atPath: appPath) else {
                DispatchQueue.main.async {
                    self.alert("Launch at login", "Install TunnelBar to /Applications first.")
                }
                return
            }
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(barLoginLabel)</string>
              <key>ProgramArguments</key>
              <array>
                <string>/usr/bin/open</string>
                <string>-g</string>
                <string>-a</string>
                <string>\(appPath)</string>
              </array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            try? FileManager.default.createDirectory(
                atPath: (barLoginPlistPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try? plist.write(toFile: barLoginPlistPath, atomically: true, encoding: .utf8)
            if runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"]).status != 0 {
                _ = runCommand("/bin/launchctl", ["bootstrap", launchctlDomain, barLoginPlistPath])
            }
        } else {
            _ = runCommand("/bin/launchctl", ["bootout", "\(launchctlDomain)/\(barLoginLabel)"])
            try? FileManager.default.removeItem(atPath: barLoginPlistPath)
        }
        refreshStatus()
    }

    @objc private func toggleLoginItem() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.setLoginItem(enabled: !self.loginItemEnabled())
            DispatchQueue.main.async { self.refreshMenuIfOpen() }
        }
    }

    // MARK: - Port actions

    private func portMenuTitle(
        port: Int,
        isOpen: Bool,
        isManual: Bool,
        conflictPID: Int?,
        tunnelUp: Bool
    ) -> String {
        let mark = isOpen ? "●" : "○"
        let custom = portPrefs.portLabels[port]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var base: String
        if !custom.isEmpty {
            base = "\(custom) (\(port))"
        } else {
            let suffix = isManual ? " (manual)" : ""
            base = "localhost:\(port)\(suffix)"
        }
        if let pid = conflictPID {
            return "\(mark)  \(base) — in use (PID \(pid))"
        }
        if tunnelUp && !isOpen {
            return "\(mark)  \(base) — not listening"
        }
        return "\(mark)  \(base)"
    }

    private func portPickerLabel(port: Int, ssh: Set<Int>) -> String {
        let custom = portPrefs.portLabels[port]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let kind = ssh.contains(port) ? "ssh" : "manual"
        if custom.isEmpty {
            return "\(port) — localhost:\(port) (\(kind))"
        }
        return "\(port) — \(custom) (\(kind))"
    }

    @objc private func selectHost(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String, !host.isEmpty else { return }
        guard host != appSettings.sshHost else { return }
        appSettings.sshHost = host
        SettingsStore.save(appSettings)
        let settings = appSettings
        queue.async { [weak self] in
            guard let self = self else { return }
            let wasLoaded = self.sshTunnelJobLoaded()
            if wasLoaded {
                _ = self.runCommand("/bin/launchctl", ["bootout", "\(self.launchctlDomain)/\(self.serviceLabel)"])
                Thread.sleep(forTimeInterval: 0.5)
            }
            self.writeSSHTunnelPlist(host: host, runAtLoad: settings.tunnelEnabled)
            if wasLoaded || settings.tunnelEnabled {
                _ = self.runCommand("/bin/launchctl", ["bootstrap", self.launchctlDomain, self.plistPath])
                Thread.sleep(forTimeInterval: 1.0)
            }
            self.refreshStatus()
        }
        refreshMenuIfOpen()
    }

    @objc private func openSSHConfig() {
        NSWorkspace.shared.open(URL(fileURLWithPath: sshConfigPath))
    }

    @objc private func addPortPrompt() {
        let host = appSettings.sshHost
        guard !host.isEmpty else {
            alert("No SSH Host", "Select a Host from ~/.ssh/config first.")
            return
        }
        promptForPort(
            title: "Add port",
            message: "Adds LocalForward to Host \(host) in ~/.ssh/config (127.0.0.1:<port>) and reconnects if loaded."
        ) { [weak self] port in
            guard let self = self, let port = port else { return }
            self.queue.async { [weak self] in
                guard let self = self else { return }
                if let err = self.addLocalForward(port: port, host: host) {
                    DispatchQueue.main.async { self.alert("SSH config", err) }
                    return
                }
                if self.sshTunnelJobLoaded() {
                    _ = self.runCommand(
                        "/bin/launchctl",
                        ["kickstart", "-k", "\(self.launchctlDomain)/\(self.serviceLabel)"]
                    )
                }
                DispatchQueue.main.async {
                    var prefs = self.portPrefs
                    prefs.hiddenPorts.removeAll { $0 == port }
                    prefs.manualPorts.removeAll { $0 == port }
                    self.portPrefs = prefs
                    PortStore.save(prefs)
                    self.promptForPortLabel(
                        title: "Name this port",
                        message: "Optional label shown in the menu (leave blank to skip):",
                        initialName: prefs.portLabels[port] ?? ""
                    ) { [weak self] label in
                        guard let self = self else { return }
                        if let label {
                            var prefs = self.portPrefs
                            self.applyPortLabel(&prefs, port: port, label: label)
                            self.portPrefs = prefs
                            PortStore.save(prefs)
                        }
                        self.refreshMenuIfOpen()
                        self.refreshStatus()
                    }
                }
            }
        }
    }

    @objc private func renamePortPrompt() {
        let ssh = Set(parseForwardedPorts(forHost: appSettings.sshHost))
        let ports = currentState.ports
        guard !ports.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = "Rename port"
        alert.informativeText = "Custom label for the menu. Clear the name to show localhost:port again."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        for port in ports {
            popup.addItem(withTitle: portPickerLabel(port: port, ssh: ssh))
        }
        popup.selectItem(at: 0)
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        nameField.placeholderString = "e.g. Grafana"
        let stack = NSStackView(views: [popup, nameField])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 56)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let syncHelper = PortLabelPickerSync(
            ports: ports,
            labels: portPrefs.portLabels,
            nameField: nameField
        )
        nameField.stringValue = portPrefs.portLabels[ports[0]] ?? ""
        popup.target = syncHelper
        popup.action = #selector(PortLabelPickerSync.portChanged(_:))
        modalAccessoryHelper = syncHelper
        defer { modalAccessoryHelper = nil }

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let port = ports[popup.indexOfSelectedItem]
        var prefs = portPrefs
        applyPortLabel(&prefs, port: port, label: nameField.stringValue)
        portPrefs = prefs
        PortStore.save(prefs)
        refreshMenuIfOpen()
    }

    private func applyPortLabel(_ prefs: inout PortPreferences, port: Int, label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            prefs.portLabels.removeValue(forKey: port)
        } else {
            prefs.portLabels[port] = trimmed
        }
    }

    @objc private func removePortPrompt() {
        let host = appSettings.sshHost
        let ssh = Set(parseForwardedPorts(forHost: host))
        let removable = currentState.ports
        guard !removable.isEmpty else { return }

        let pickAlert = NSAlert()
        pickAlert.messageText = "Remove port"
        pickAlert.informativeText = "Choose a forwarded port."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        for port in removable {
            popup.addItem(withTitle: portPickerLabel(port: port, ssh: ssh))
        }
        popup.selectItem(at: 0)
        pickAlert.accessoryView = popup
        pickAlert.addButton(withTitle: "Continue")
        pickAlert.addButton(withTitle: "Cancel")
        guard pickAlert.runModal() == .alertFirstButtonReturn else { return }

        let port = removable[popup.indexOfSelectedItem]
        let inSSH = ssh.contains(port)

        enum RemoveChoice {
            case hideMenuOnly
            case removeFromSSHConfig
        }
        let choice: RemoveChoice
        if inSSH {
            let actionAlert = NSAlert()
            actionAlert.messageText = "Remove port \(port)"
            actionAlert.informativeText =
                "Hide in menu only keeps LocalForward in ~/.ssh/config. Removing from config deletes that line on Host \(host)."
            actionAlert.addButton(withTitle: "Hide in menu only")
            actionAlert.addButton(withTitle: "Also remove from ~/.ssh/config")
            actionAlert.addButton(withTitle: "Cancel")
            switch actionAlert.runModal() {
            case .alertFirstButtonReturn:
                choice = .hideMenuOnly
            case .alertSecondButtonReturn:
                choice = .removeFromSSHConfig
            default:
                return
            }
        } else {
            let confirm = NSAlert()
            confirm.messageText = "Remove port \(port)"
            confirm.informativeText = "Removes this menu-only port (not listed in ~/.ssh/config)."
            confirm.addButton(withTitle: "Remove")
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
            choice = .hideMenuOnly
        }

        switch choice {
        case .hideMenuOnly:
            var prefs = portPrefs
            if prefs.manualPorts.contains(port) {
                prefs.manualPorts.removeAll { $0 == port }
            } else if !prefs.hiddenPorts.contains(port) {
                prefs.hiddenPorts.append(port)
                prefs.hiddenPorts.sort()
            }
            prefs.portLabels.removeValue(forKey: port)
            portPrefs = prefs
            PortStore.save(prefs)
            refreshMenuIfOpen()
            refreshStatus()
        case .removeFromSSHConfig:
            queue.async { [weak self] in
                guard let self = self else { return }
                if let err = self.removeLocalForward(port: port, host: host) {
                    DispatchQueue.main.async { self.alert("SSH config", err) }
                    return
                }
                if self.sshTunnelJobLoaded() {
                    _ = self.runCommand(
                        "/bin/launchctl",
                        ["kickstart", "-k", "\(self.launchctlDomain)/\(self.serviceLabel)"]
                    )
                }
                DispatchQueue.main.async {
                    var prefs = self.portPrefs
                    prefs.manualPorts.removeAll { $0 == port }
                    prefs.hiddenPorts.removeAll { $0 == port }
                    prefs.portLabels.removeValue(forKey: port)
                    self.portPrefs = prefs
                    PortStore.save(prefs)
                    self.refreshMenuIfOpen()
                    self.refreshStatus()
                }
            }
        }
    }

    private func promptForPortLabel(
        title: String,
        message: String,
        initialName: String,
        completion: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = initialName
        field.placeholderString = "e.g. Grafana"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Skip")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else {
            completion(nil)
            return
        }
        completion(field.stringValue)
    }

    private func promptForPort(title: String, message: String, completion: @escaping (Int?) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.placeholderString = "e.g. 3000"
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else {
            completion(nil)
            return
        }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(text), port > 0, port < 65536 else {
            self.alert("Invalid port", "Enter a number between 1 and 65535.")
            completion(nil)
            return
        }
        completion(port)
    }

    private func alert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }

    // MARK: - Tunnel control

    private func sshTunnelJobLoaded() -> Bool {
        runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(serviceLabel)"]).status == 0
    }

    private func applySavedTunnelPreference(settings: AppSettings) {
        guard !settings.sshHost.isEmpty else { return }
        if settings.tunnelEnabled {
            writeSSHTunnelPlist(host: settings.sshHost, runAtLoad: true)
            if !sshTunnelJobLoaded() {
                _ = runCommand("/bin/launchctl", ["bootstrap", launchctlDomain, plistPath])
                Thread.sleep(forTimeInterval: 1.0)
            }
        } else if sshTunnelJobLoaded() {
            writeSSHTunnelPlist(host: settings.sshHost, runAtLoad: false)
            _ = runCommand("/bin/launchctl", ["bootout", "\(launchctlDomain)/\(serviceLabel)"])
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    @objc private func startTunnel() {
        let host = appSettings.sshHost
        guard !host.isEmpty else {
            alert("No SSH Host", "Select a Host from ~/.ssh/config first.")
            return
        }
        appSettings.tunnelEnabled = true
        SettingsStore.save(appSettings)
        queue.async { [weak self] in
            guard let self = self else { return }
            self.writeSSHTunnelPlist(host: host, runAtLoad: true)
            if !self.sshTunnelJobLoaded() {
                _ = self.runCommand("/bin/launchctl", ["bootstrap", self.launchctlDomain, self.plistPath])
                Thread.sleep(forTimeInterval: 1.0)
            }
            self.refreshStatus()
        }
    }

    @objc private func stopTunnel() {
        let host = appSettings.sshHost
        appSettings.tunnelEnabled = false
        SettingsStore.save(appSettings)
        queue.async { [weak self] in
            guard let self = self else { return }
            if !host.isEmpty {
                self.writeSSHTunnelPlist(host: host, runAtLoad: false)
            }
            if self.sshTunnelJobLoaded() {
                _ = self.runCommand("/bin/launchctl", ["bootout", "\(self.launchctlDomain)/\(self.serviceLabel)"])
                Thread.sleep(forTimeInterval: 0.5)
            }
            self.refreshStatus()
        }
    }

    @objc private func reconnectTunnel() {
        let host = appSettings.sshHost
        guard !host.isEmpty else { return }
        appSettings.tunnelEnabled = true
        SettingsStore.save(appSettings)
        queue.async { [weak self] in
            guard let self = self else { return }
            self.writeSSHTunnelPlist(host: host, runAtLoad: true)
            if self.sshTunnelJobLoaded() {
                _ = self.runCommand("/bin/launchctl", ["kickstart", "-k", "\(self.launchctlDomain)/\(self.serviceLabel)"])
            } else {
                _ = self.runCommand("/bin/launchctl", ["bootstrap", self.launchctlDomain, self.plistPath])
            }
            Thread.sleep(forTimeInterval: 1.5)
            self.refreshStatus()
        }
    }

    @objc private func openPort(_ sender: NSMenuItem) {
        guard let port = sender.representedObject as? Int,
              let url = URL(string: "http://127.0.0.1:\(port)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openLog() {
        guard let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            FileManager.default.createFile(atPath: logPath, contents: nil)
            NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
            return
        }
        let (lines, hidden) = filteredLogLines(content)
        var text = ""
        if hidden > 0 {
            text += "# Hid \(hidden) line(s): remote service down behind a forward (not a tunnel failure).\n\n"
        }
        text += lines.joined(separator: "\n")
        let viewURL = TunnelBarSupport.dir.appendingPathComponent("tunnelbar-ssh-view.log")
        try? text.write(to: viewURL, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(viewURL)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Subprocess helper

    private func runCommand(_ path: String, _ args: [String], timeout: TimeInterval = 10) -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        let box = PipeBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        do {
            try proc.run()
        } catch {
            return (-1, "")
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            if proc.isRunning { proc.terminate() }
            if done.wait(timeout: .now() + 1.0) == .timedOut, proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            _ = done.wait(timeout: .now() + 1.0)
            proc.waitUntilExit()
            return (proc.terminationStatus == 0 ? -9 : proc.terminationStatus, String(data: box.data, encoding: .utf8) ?? "")
        }
        proc.waitUntilExit()
        return (proc.terminationStatus, String(data: box.data, encoding: .utf8) ?? "")
    }
}

// MARK: - Entry

if !acquireSingleInstanceLock() {
    let alert = NSAlert()
    alert.messageText = "TunnelBar"
    alert.informativeText = "Another instance is already running."
    alert.runModal()
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
