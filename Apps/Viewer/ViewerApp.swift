import AppKit
import GlassActAV1Decode
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import SwiftUI
import os

/// Viewer app (§9): dial hosts, render. Thin — engine logic is in the package.
///
/// One connect window does double duty: the form (nearby Macs, address,
/// what to show) and, while a connection is in progress, its live status —
/// connecting, waiting for the host's approval, reconnecting. Each session
/// gets its own window, titled with the host's name, and several can be
/// open at once: each is a `SessionWindowController`. Menu commands act on
/// the session whose window is in front; what the Mac has only one of
/// (system audio, the clipboard, the system shortcut tap, View ▸ Displays,
/// the agent socket) follows the focused session.
@main
@MainActor
final class ViewerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation, NSMenuDelegate {
    /// Status paper trail. stdout only exists under Xcode/terminal; os_log
    /// makes `log show --predicate 'subsystem == "app.glassact.viewer"'` work
    /// for Finder-launched instances too.
    nonisolated static let log = Logger(subsystem: "app.glassact.viewer", category: "status")

    nonisolated(unsafe) private static var signalSources: [any DispatchSourceSignal] = []

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0) // stream prints when stdout is a pipe
        print("glassact-viewer: build \(BuildInfo.stamp)")
        log.notice("build \(BuildInfo.stamp, privacy: .public)")
        let app = NSApplication.shared
        let delegate = ViewerAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // `kill` / Ctrl-C quit through NSApp, so the session log still gets
        // its end-of-session summary.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            source.resume()
            signalSources.append(source)
        }
        app.run()
    }

    let settings = ViewerSettings.shared
    private let permissions = ViewerPermissions()
    /// Remembered host keys (trust on first use, ~/Library/Application Support/Glass Act/known_host_keys).
    let knownHosts = KnownHosts(
        url: AppPaths.dataDirectory.appendingPathComponent(IdentityFiles.knownHosts))
    /// Saved/recent hosts with cross-interface deduplication, thumbnails, and per-host settings.
    let savedHosts = SavedHostStore(directory: AppPaths.dataDirectoryURL)
    private(set) lazy var model = ConnectModel(savedHosts: savedHosts, knownHosts: knownHosts, permissions: permissions)
    private let recentHostsMenu = NSMenu(title: "Connect to Recent")
    /// MetricKit crash and hang reports, and the notice after one (§13).
    private var crashReporter: CrashReporter!
    /// Sparkle updates (§13).
    private(set) var updater: AppUpdater!
    private(set) var connectWindow: NSWindow?
    private var connectHosting: NSHostingController<ConnectView>?
    private var setupWindow: NSWindow?
    private var setupHosting: NSHostingController<SetupView>?
    private var setupTimer: Timer?
    private var setupRefitPending = false
    /// True while showing first-launch / upgrade Setup before Connect has appeared.
    private var isInitialSetup = false
    private static let setupVersionKey = "glassact.viewer.setupVersion"
    private static let currentSetupVersion = 1
    private var settingsWindow: NSWindow?
    private var settingsTimer: Timer?
    private var uninstallWindow: NSWindow?
    private var uninstallHosting: NSHostingController<UninstallView>?
    private var uninstallRefitPending = false
    private(set) var isUninstalling = false
    /// This viewer's TLS identity (in the keychain; a file in unsigned
    /// builds), presented to hosts; they admit it once their user approves
    /// its key. One for every session.
    private(set) var viewerIdentity: SecIdentity?
    private var viewerIdentitySource = ""
    private(set) var viewerFingerprint = ""
    /// Remembered session window content sizes per host and display mode (#194).
    let windowSizes = SessionWindowSizeStore()
    private(set) var noPause = false
    private(set) var cursorMetadata = true

    // Sessions: one per open host, in the order they were opened.
    private(set) var sessions: [SessionWindowController] = []
    private var nextSessionID = 1
    /// The dial the connect window is following (its status, sign-in and
    /// Cancel), if any. Set by `connect()`; sessions take and release it.
    var connectOwner: SessionWindowController?
    /// The session whose window was key last: system audio plays, the
    /// clipboard syncs and View ▸ Displays acts for it.
    private(set) weak var focusedSession: SessionWindowController?
    /// View menu, which shows the focused session's Displays submenu.
    private var viewMenu: NSMenu?
    private var installedDisplaysItem: NSMenuItem?

    // Agents (Settings › Agents): the socket other programs on this Mac use
    // to drive a session. It follows the focused session, except that one an
    // agent is using right now keeps it.
    private let agentTarget = AgentTarget()
    private weak var agentTargetSession: SessionWindowController?
    private var agentServer: AgentSocketServer?
    private var agentIdleTimer: Timer?
    // System shortcuts (View › Send System Shortcuts, Settings › Keyboard, #47).
    private let systemShortcutTap = SystemShortcutTap()
    private var menuTracking = false
    private var voiceOverObserver: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let dir = AppPaths.dataDirectory
            let (identity, source) = try QUICIdentity.loadForApp(directory: dir, name: "viewer-identity",
                                                                 commonName: "glassact-viewer")
            viewerIdentity = identity
            viewerIdentitySource = source.description
            viewerFingerprint = try QUICIdentity.fingerprint(of: identity)
            print("glassact-viewer key: \(QUICIdentity.keyString(viewerFingerprint)) (\(source.description))")
        } catch {
            print("glassact-viewer: identity error: \(error)")
        }
        SessionLog.shared.writeHeader(arguments: CommandLine.arguments, displays: NSScreen.screens.map { s in
            "\(Int(s.frame.width))x\(Int(s.frame.height))@\(Int(s.backingScaleFactor))x"
        })
        SessionLog.shared.write("identity", "viewer_fp=\(viewerFingerprint) source=\(viewerIdentitySource)")
        print("glassact-viewer: session log \(SessionLog.shared.url.path)")
        crashReporter = CrashReporter(appName: "Glass Act Viewer", prefix: "viewer") { [weak self] text in
            self?.note(text)
        }
        crashReporter.onNotice = { [weak self] notice in self?.model.crashNotice = notice }
        model.onReportCrash = { [weak self] in self?.crashReporter.report() }
        model.onDismissCrash = { [weak self] in self?.crashReporter.dismiss() }
        crashReporter.start()
        updater = AppUpdater { [weak self] text in self?.note(text) }
        updater.start()
        model.restore()
        let isUpgrade = !model.host.isEmpty || !model.recents.isEmpty || !savedHosts.hosts.isEmpty
        model.onConnect = { [weak self] in self?.connect() }
        model.onCancel = { [weak self] in self?.connectOwner?.cancelConnecting() }
        model.onSignIn = { [weak self] in self?.connectOwner?.signIn() }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        model.onForgetHostKey = { [weak self] host in self?.forgetKeysForSavedHost(host) }
        permissions.onAccessibilityGranted = { [weak self] in
            guard let self else { return }
            if (self.setupWindow != nil || self.settingsWindow?.isVisible == true)
                && !self.settings.sendSystemShortcuts {
                self.settings.sendSystemShortcuts = true
            }
            self.updateSystemShortcutCapture()
        }
        buildMainMenu()
        NotificationCenter.default.addObserver(forName: ViewerSettings.allowAgentsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAgentSharing() }
        }
        updateAgentSharing()
        systemShortcutTap.onKey = { [weak self] key in
            self?.handleCapturedSystemKey(key)
        }
        systemShortcutTap.onEvent = { detail in
            SessionLog.shared.write("system_shortcuts", detail)
        }
        NotificationCenter.default.addObserver(forName: ViewerSettings.hearAllSessionsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                for session in self?.sessions ?? [] { session.audioPolicyChanged() }
            }
        }
        NotificationCenter.default.addObserver(forName: ViewerSettings.sendSystemShortcutsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateSystemShortcutCapture(promptIfNeeded: self.settings.sendSystemShortcuts)
            }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuTracking = true
                self?.releaseHeldInputEverywhere()
                self?.updateSystemShortcutCapture()
            }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuTracking = false
                self?.updateSystemShortcutCapture()
            }
        }
        voiceOverObserver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateSystemShortcutCapture() } }
        }
        if viewerFingerprint.isEmpty {
            model.notice = .init(kind: .problem,
                                 text: "This viewer has no identity, so hosts will refuse it. See the session log.")
        }
        // Scriptable demos: --host H --port P --fingerprint F auto-connects.
        let args = CommandLine.arguments
        func value(of flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        noPause = args.contains("--no-pause")
        // Cursor as metadata (§5) is client policy: the metadata cursor
        // (default) wins on pointer latency; --burned-cursor keeps the host
        // drawing it into pixels
        // (exact transient shapes, e.g. drag badges, at frame latency).
        cursorMetadata = !args.contains("--burned-cursor")
        // Quality policy: floor + sharpness preference (presented-scale is
        // automatic). --quality-floor auto|high|medium|low ; --prefer-sharpness ; --prefer-smoothness
        switch value(of: "--quality-floor") {
        case "auto": settings.qualityFloor = 0
        case "high": settings.qualityFloor = 1
        case "medium": settings.qualityFloor = 2
        case "low": settings.qualityFloor = 3
        default: break
        }
        if args.contains("--prefer-sharpness") { settings.motionPreference = 1 }
        if args.contains("--prefer-smoothness") { settings.motionPreference = 2 }
        switch value(of: "--color") {
        case "auto", "p3": settings.colorPreference = ColorPreference.automatic.rawValue
        case "10bit": settings.colorPreference = ColorPreference.tenBit.rawValue
        case "hdr": settings.colorPreference = ColorPreference.hdr.rawValue
        default: break
        }
        // Prefill from args, but only auto-dial when explicitly asked
        // (--auto-connect / --connect) — otherwise wait for the Connect button.
        if let host = value(of: "--host") {
            model.host = host
            model.activeHostID = nil
            model.activeSettings = settings.defaultConnectionSettings
        }
        if let port = value(of: "--port") { model.port = port }
        if let fp = value(of: "--fingerprint") { model.hostKey = fp }
        if args.contains("--prefer-sharpness") || args.contains("--prefer-smoothness")
            || value(of: "--quality-floor") != nil || value(of: "--color") != nil {
            model.activeSettings = settings.defaultConnectionSettings
        }
        let autoConnect = args.contains("--auto-connect") || args.contains("--connect")
        let seenSetup = UserDefaults.standard.integer(forKey: Self.setupVersionKey)
        let needsSetup = seenSetup < Self.currentSetupVersion
            && !autoConnect
            && !(isUpgrade && permissions.accessibility)
        if needsSetup {
            isInitialSetup = true
            // Upgrading users likely already granted Local Network; check silently
            // so the Setup row starts green instead of showing Allow….
            if isUpgrade { model.nearby.start() }
            showSetup(mode: isUpgrade ? .upgrade : .firstLaunch)
        } else {
            if seenSetup < Self.currentSetupVersion && !autoConnect {
                UserDefaults.standard.set(Self.currentSetupVersion, forKey: Self.setupVersionKey)
            }
            showConnectWindow()
            if autoConnect { connect() }
        }
    }

    /// Clicking the Dock icon with nothing on screen brings back the connect window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if isInitialSetup, let setupWindow {
                setupWindow.makeKeyAndOrderFront(nil)
            } else {
                showConnectWindow()
            }
        }
        return true
    }

    /// A status line: the session log and the console, not the UI — the
    /// UI shows phases (ConnectModel), not the protocol's narration.
    func note(_ text: String) {
        print("glassact-viewer: \(text)")
        SessionLog.shared.text("status", text)
    }

    @objc private func showSessionLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([SessionLog.shared.url])
    }

    @objc private func showCrashReports() {
        crashReporter.revealReports()
    }

    @objc private func openCurrentLog() {
        SessionLog.shared.flush()
        NSWorkspace.shared.open(SessionLog.shared.url)
    }

    /// Help › Send Logs to Host: this launch's log, the crash and hang
    /// reports (§13), and other logs from the last 24 h of sessions with
    /// this host only, over the live session.
    /// Whether an earlier launch's log was only about this host: it has a
    /// session, and every session in it was with this host (by address, or
    /// by its key when the address differs). Another host's address, key
    /// and session details stay off this one.
    nonisolated static func logIsOnlyAbout(_ url: URL, target: String, hostKey: String) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var sessions = 0
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: " session_start ") else { continue }
            sessions += 1
            let fields = line[range.upperBound...]
            let sameHost = fields.hasPrefix(target + " ")
                || (!hostKey.isEmpty && fields.contains(" host_fp=\(hostKey) "))
            if !sameHost { return false }
        }
        return sessions > 0
    }

    @objc private func sendLogsToHost() {
        let session = frontSession ?? focusedSession
        guard let session, let controller = session.controller else {
            model.notice = .init(kind: .info, text: "Connect to a host first, then send it your logs.")
            showConnectWindow()
            return
        }
        SessionLog.shared.flush()
        let dir = SessionLog.shared.url.deletingLastPathComponent()
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let (target, hostKey) = (controller.logTarget, controller.uploadHostKey)
        // This launch's log goes too. With another host's session in it
        // (several sessions at once), only this session's lines and the
        // app's own go: a copy, under the same name, without the other
        // hosts' addresses, keys and session details.
        var currentLog = SessionLog.shared.url
        let currentLogIsShareable = Self.logIsOnlyAbout(SessionLog.shared.url, target: target, hostKey: hostKey)
        if !currentLogIsShareable, let filtered = Self.sessionOnlyCopy(of: currentLog, session: session.id) {
            note("this launch's log covers other hosts' sessions too: sending only this session's lines")
            currentLog = filtered
        }
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("viewer-") && $0.pathExtension == "log" }
            .compactMap { url -> (URL, Date, Int)? in
                let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                guard let date = v?.contentModificationDate, date >= cutoff,
                      url == SessionLog.shared.url || Self.logIsOnlyAbout(url, target: target, hostKey: hostKey)
                else { return nil }
                guard url == SessionLog.shared.url else { return (url, date, v?.fileSize ?? 0) }
                let size = (try? currentLog.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return (currentLog, date, size)
            }
            .sorted { $0.1 > $1.1 }
        // Crash and hang reports first (newest first, any age: there are at
        // most 20). Their bare names (`viewer-crash-….json`) are valid
        // upload names, so they land beside the logs in the Host's
        // from-viewer folder.
        let reports = crashReporter.store.reports().map { url in
            (url, Date.distantPast, (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let candidates = reports + files
        // Only what this host doesn't have yet: a file goes again only if it
        // grew since it was sent (the current log always has). Re-sending the
        // whole day each time would cost ~2.7 MB on a tether.
        let sentSizes = Self.uploadedLogs(for: hostKey)
        // ≤ 512 KB per upload, newest first (~30 s at the paced 16 KB/s);
        // anything older still unsent goes on a later upload.
        var picked: [URL] = [], budget = 512 << 10, skipped = 0
        for (url, _, size) in candidates where size <= budget {
            if sentSizes[url.lastPathComponent] == size { skipped += 1; continue }
            picked.append(url)
            budget -= size
        }
        if !picked.contains(currentLog) { picked.insert(currentLog, at: 0) }
        SessionLog.shared.write("log_upload", "files=\(picked.count) already_sent=\(skipped)")
        controller.sendLogs(picked, onFileSent: { name, size in
            MainActor.assumeIsolated { Self.noteUploadedLog(name, size: size, for: hostKey) }
        }) { [weak self] text in
            MainActor.assumeIsolated { self?.note(text) } // delivered on main
        }
    }

    /// `url` with only `session`'s lines and untagged ones, written to a
    /// fresh temporary folder under the same file name (the Host files
    /// uploads by name).
    private static func sessionOnlyCopy(of url: URL, session: Int) -> URL? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("log-upload-\(UUID().uuidString)", isDirectory: true)
        let copy = dir.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try SessionLogFilter.onlySession(session, in: text).write(to: copy, atomically: true, encoding: .utf8)
            return copy
        } catch {
            return nil
        }
    }

    /// Per-host ledger of uploaded logs: file name → size when sent.
    private static let uploadedLogsKey = "glassact.viewer.uploadedLogs"
    private static func uploadedLogs(for host: String) -> [String: Int] {
        let all = UserDefaults.standard.dictionary(forKey: uploadedLogsKey) as? [String: [String: Int]] ?? [:]
        return all[host] ?? [:]
    }
    private static func noteUploadedLog(_ name: String, size: Int, for host: String) {
        var all = UserDefaults.standard.dictionary(forKey: uploadedLogsKey) as? [String: [String: Int]] ?? [:]
        var mine = all[host] ?? [:]
        mine[name] = size
        // Bounded: names older than the 24 h window never match again anyway.
        if mine.count > 200 {
            for key in mine.keys.sorted().prefix(mine.count - 200) { mine[key] = nil }
        }
        all[host] = mine
        UserDefaults.standard.set(all, forKey: uploadedLogsKey)
    }

    @objc func showConnectWindow() {
        if connectWindow == nil {
            buildConnectWindow()
        }
        connectWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func showNewConnectionSheet() {
        showConnectWindow()
        if model.phase == .idle {
            model.showingNewConnection = true
        }
    }

    @objc private func showPermissions() {
        showSetup(mode: .manage)
    }

    private func showSetup(mode: SetupView.Mode) {
        permissions.refresh()
        if let setupWindow {
            setupWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let view = SetupView(permissions: permissions, nearby: model.nearby, mode: mode,
                             onContentSizeChanged: { [weak self] in self?.scheduleSetupWindowRefit() },
                             onDone: { [weak self] in self?.finishSetup() })
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = HostedWindowSizing.sizingOptions
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = mode == .manage ? "Permissions" : "Set Up Glass Act Viewer"
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        HostedWindowSizing.fitInitial(window, hosting)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        setupWindow = window
        setupHosting = hosting
        setupTimer?.invalidate()
        setupTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.permissions.refresh()
                self?.scheduleSetupWindowRefit()
            }
        }
    }

    private func finishSetup() {
        setupWindow?.close() // windowWillClose marks completion and opens Connect on initial setup
    }

    private func scheduleSetupWindowRefit() {
        guard !HostedWindowSizing.swiftUISizesWindows, !setupRefitPending else { return }
        setupRefitPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setupRefitPending = false
            guard let window = self.setupWindow, let hosting = self.setupHosting else { return }
            HostedWindowSizing.fit(window, hosting)
        }
    }

    @objc private func showSettings() {
        permissions.refresh()
        if settingsWindow == nil {
            let view = SettingsView(settings: settings, permissions: permissions, viewerFingerprint: viewerFingerprint,
                                    knownHosts: knownHosts, nearby: model.nearby) { [weak self] key, fingerprint in
                self?.forgetRememberedWindowSizes(addressKey: key, fingerprint: fingerprint)
            }
            let hosting = NSHostingController(rootView: view)
            // A scrolling grouped Form shouldn't fight user resizing (or trip
            // the macOS < 27 update-constraints loop, #173): give the window
            // explicit bounds and let the user resize freely.
            hosting.sizingOptions = []
            let window = NSWindow(contentViewController: hosting)
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .resizable]
            window.contentMinSize = NSSize(width: 460, height: 380)
            let initialHeight = min(640, (NSScreen.main?.visibleFrame.height ?? 720) - 80)
            window.setContentSize(NSSize(width: 540, height: max(420, initialHeight)))
            if !window.setFrameUsingName("GlassActViewerSettings") {
                window.center()
            }
            window.setFrameAutosaveName("GlassActViewerSettings")
            window.isReleasedWhenClosed = false
            window.delegate = self
            settingsWindow = window
        }
        if settingsTimer == nil {
            settingsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.permissions.refresh() }
            }
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func showAbout() {
        AboutPanel.show(tagline: "Shows and controls another Mac’s screen — pixel-exact, over a lossy network.")
    }

    @objc private func showUninstall() {
        if let uninstallWindow {
            uninstallWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        permissions.refresh()
        let privacyAnchor: String? = permissions.accessibility ? "Privacy_Accessibility" : nil
        let privacyActions: [UninstallConfig.PrivacyAction] = permissions.accessibility
            ? [
                .init(title: "Device Control…", anchor: "Privacy_Accessibility"),
                .init(title: "Privacy & Security…", anchor: nil),
            ]
            : [.init(title: "Privacy & Security…", anchor: nil)]
        let config = UninstallConfig(
            appName: "Glass Act Viewer",
            subtitle: "Removes Glass Act Viewer’s key, data, logs, and preferences, then reveals the app in Finder so you can drag it to the Trash.",
            activeSessionWarning: sessions.isEmpty ? nil
                : sessions.count == 1 ? "Your active session will be disconnected."
                : "Your \(sessions.count) active sessions will be disconnected.",
            items: [
                .init(symbol: "key.fill", tint: .orange, title: "Keychain Identity & Passwords",
                      detail: "This Mac’s viewer key and any saved Remote Unlock passwords in the keychain. If you reinstall later, hosts will ask you to sign in or approve again."),
                .init(symbol: "folder.fill", tint: .blue, title: "Viewer Data & Logs",
                      detail: "Remembered host keys, session logs, crash reports, and the local agent socket."),
                .init(symbol: "gearshape.fill", tint: .gray, title: "Preferences",
                      detail: "Saved hosts, recent connections, window sizes, and Viewer settings."),
                .init(symbol: "folder.fill", tint: .red, title: "Glass Act Viewer.app",
                      detail: "Revealed in Finder so you can drag it to the Trash (macOS doesn’t let sandboxed apps trash themselves)."),
            ],
            privacyDetail: "macOS doesn’t let apps remove their own privacy permissions. If you granted Glass Act Viewer "
                + "permissions (such as \(UninstallConfig.deviceControlPaneName), Local Network, or Paste from Other Apps), "
                + "remove them in System Settings.",
            privacyActions: privacyActions,
            defaultOpenPrivacy: permissions.accessibility
                || model.nearby.access == .allowed
                || permissions.clipboard == .alwaysAllow,
            defaultPrivacyAnchor: privacyAnchor,
            fallbackTitle: "Glass Act Viewer Data Removed",
            fallbackDetail: "Drag Glass Act Viewer from Finder to the Trash, then quit."
        )
        let view = UninstallView(
            config: config,
            onContentSizeChanged: { [weak self] in self?.scheduleUninstallWindowRefit() },
            onCancel: { [weak self] in self?.uninstallWindow?.close() },
            onUninstall: { [weak self] openPrivacy, finish in
                self?.performUninstall(openPrivacy: openPrivacy, privacyAnchor: privacyAnchor, finish: finish)
            },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = HostedWindowSizing.sizingOptions
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Uninstall Glass Act Viewer"
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        HostedWindowSizing.fitInitial(window, hosting)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        uninstallWindow = window
        uninstallHosting = hosting
    }

    private func scheduleUninstallWindowRefit() {
        guard !HostedWindowSizing.swiftUISizesWindows, !uninstallRefitPending else { return }
        uninstallRefitPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.uninstallRefitPending = false
            guard let window = self.uninstallWindow, let hosting = self.uninstallHosting else { return }
            HostedWindowSizing.fit(window, hosting)
        }
    }

    private func performUninstall(openPrivacy: Bool, privacyAnchor: String?,
                                  finish: @escaping @MainActor (Bool) -> Void) {
        isUninstalling = true
        connectOwner = nil
        setupTimer?.invalidate(); setupTimer = nil
        settingsTimer?.invalidate(); settingsTimer = nil
        agentIdleTimer?.invalidate(); agentIdleTimer = nil
        model.nearby.stop()
        systemShortcutTap.stop()
        agentServer?.stop(); agentServer = nil
        let open = sessions
        sessions.removeAll()
        for session in open { session.shutdown(bye: ViewerBye.quit) }
        for session in open { session.waitUntilClosed(timeout: 1) }
        crashReporter.stop()
        SessionLog.shared.close()
        for session in open { session.discardForUninstall() }
        connectWindow?.close()
        settingsWindow?.close()
        setupWindow?.close()

        Uninstaller.removeKeychainIdentity(name: "viewer-identity")
        HostUnlockCredentials.deleteAllPasswords()
        _ = Uninstaller.removeViewerData(viewerSocket: AgentPaths.viewerSocket)
        Uninstaller.removePreferences()

        if openPrivacy {
            UninstallView.openPrivacyPane(privacyAnchor)
        }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        finish(true)
        NSApp.terminate(nil)
    }

    /// The standard menus. Key equivalents are safe while a session has
    /// focus: CanvasView claims every key equivalent first
    /// (performKeyEquivalent) and forwards it to the host, so ⌘C, ⌘Q… act on
    /// the remote Mac; these menus are for the mouse and the other windows.
    private func buildMainMenu() {
        let main = NSMenu()
        @discardableResult
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = modifiers
            i.target = target
            return i
        }
        let services = NSMenu()
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        submenu("Glass Act Viewer", [
            item("About Glass Act Viewer", #selector(showAbout), target: self),
        ] + (updater.isEnabled ? [updater.menuItem()] : []) + [
            .separator(),
            item("Settings…", #selector(showSettings), ",", target: self),
            item("Permissions…", #selector(showPermissions), target: self),
            .separator(),
            servicesItem,
            .separator(),
            item("Hide Glass Act Viewer", #selector(NSApplication.hide(_:)), "h", target: NSApp),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option],
                 target: NSApp),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
            .separator(),
            item("Uninstall Glass Act…", #selector(showUninstall), target: self),
            .separator(),
            item("Quit Glass Act Viewer", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
        ])
        recentHostsMenu.delegate = self
        let recentItem = NSMenuItem(title: "Connect to Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentHostsMenu
        submenu("Connection", [
            item("Hosts…", #selector(showConnectWindow), "k", target: self),
            item("New Connection…", #selector(showNewConnectionSheet), "n", target: self),
            recentItem,
            .separator(),
            item("Disconnect", #selector(disconnect), "d", [.command, .shift], target: self),
            item("Stop Agent", #selector(stopAgent), "", target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        let audioMenu = NSMenu(title: "Audio")
        for preset in AudioBitratePreset.allCases {
            let mi = item("Quality: \(preset.title)", #selector(selectAudioBitratePreset(_:)), target: self)
            mi.tag = preset.rawValue
            audioMenu.addItem(mi)
        }
        audioMenu.addItem(.separator())
        audioMenu.addItem(item("Low-Latency 5 ms Packets", #selector(toggleAudioLowLatency5ms), target: self))
        let audioMenuItem = NSMenuItem(title: "Audio", action: nil, keyEquivalent: "")
        audioMenuItem.submenu = audioMenu
        viewMenu = submenu("View", [
            // The focused session's Displays submenu goes first
            // (installDisplaysMenuItem), hidden unless its host has displays
            // to pick from (DisplaysMenu).
            // Mouse-driven while a session has focus: every key equivalent
            // goes to the host (CanvasView.performKeyEquivalent).
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            .separator(),
            audioMenuItem,
            item("Send System Shortcuts", #selector(toggleSendSystemShortcuts), target: self),
        ])
        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            // The two key equivalents a session window keeps from its host
            // (SessionShortcuts), so the keyboard can always switch sessions.
            item("Next Session", #selector(selectNextSession), SessionShortcuts.next,
                 [.command, .control], target: self),
            item("Previous Session", #selector(selectPreviousSession), SessionShortcuts.previous,
                 [.command, .control], target: self),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp),
        ])
        NSApp.windowsMenu = window
        let help = submenu("Help", [
            item("Send Logs to Host", #selector(sendLogsToHost), target: self),
            .separator(),
            item("Open Current Log", #selector(openCurrentLog), target: self),
            item("Show Logs in Finder", #selector(showSessionLogs), target: self),
            item("Show Crash Reports in Finder", #selector(showCrashReports), target: self),
            .separator(),
            item("Copy Viewer ID", #selector(copyViewerFingerprint), target: self),
        ])
        NSApp.helpMenu = help
        NSApp.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(disconnect):
            return frontSession != nil
        case #selector(sendLogsToHost):
            return (frontSession ?? focusedSession)?.controller != nil
        case #selector(stopAgent):
            return sessions.contains { $0.agentActive }
        case #selector(selectNextSession), #selector(selectPreviousSession):
            return sessionWindowCount > 1
        case #selector(copyViewerFingerprint):
            return !viewerFingerprint.isEmpty
        case #selector(showNewConnectionSheet):
            return model.phase == .idle
        case #selector(connectToRecentMenuItem(_:)):
            return connectOwner == nil && model.phase == .idle
        case #selector(toggleSendSystemShortcuts):
            menuItem.state = effectiveSendSystemShortcuts ? .on : .off
            return true
        case #selector(selectAudioBitratePreset(_:)):
            let preset = AudioBitratePreset(rawValue: menuItem.tag) ?? .balanced
            let activeLayout = frontSession?.currentAudioLayout
                ?? AudioChannelLayout(rawValue: settings.audioChannelLayout) ?? .stereo
            menuItem.title = preset.label(for: activeLayout)
            menuItem.state = effectiveAudioBitratePreset == preset ? .on : .off
            return true
        case #selector(toggleAudioLowLatency5ms):
            menuItem.state = effectiveAudioFrameDuration == .ms5 ? .on : .off
            return true
        default:
            return true
        }
    }

    // View ▸ Audio and Send System Shortcuts change the front session's
    // host (remembered for it), else the defaults for new connections.

    private var effectiveSendSystemShortcuts: Bool {
        frontSession?.sendsSystemShortcuts ?? settings.sendSystemShortcuts
    }

    private var effectiveAudioBitratePreset: AudioBitratePreset {
        frontSession?.audioBitratePreset ?? AudioBitratePreset(rawValue: settings.audioBitratePreset) ?? .balanced
    }

    private var effectiveAudioFrameDuration: AudioFrameDuration {
        frontSession?.audioFrameDuration ?? AudioFrameDuration(rawValue: settings.audioFrameDuration) ?? .ms10
    }

    @objc private func selectAudioBitratePreset(_ sender: NSMenuItem) {
        let raw = sender.tag
        if let session = frontSession {
            session.updateSettings { $0.audioBitratePreset = raw }
            session.applyLiveAudioConfig()
        } else {
            settings.audioBitratePreset = raw
        }
    }

    @objc private func toggleAudioLowLatency5ms() {
        let next: AudioFrameDuration = effectiveAudioFrameDuration == .ms5 ? .ms10 : .ms5
        if let session = frontSession {
            session.updateSettings { $0.audioFrameDuration = next.rawValue }
            session.applyLiveAudioConfig()
        } else {
            settings.audioFrameDuration = next.rawValue
        }
    }

    @objc private func toggleSendSystemShortcuts() {
        if let session = frontSession {
            let next = !session.sendsSystemShortcuts
            session.updateSettings { $0.sendSystemShortcuts = next }
            updateSystemShortcutCapture(promptIfNeeded: next)
        } else {
            settings.sendSystemShortcuts.toggle()
        }
    }

    // MARK: - Recent Connections menu & Dock menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentHostsMenu else { return }
        populateRecentHostsMenu(menu, limit: 15)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "Glass Act")
        let saved = model.resolvedLists.saved
        if !saved.isEmpty {
            let header = NSMenuItem(title: "Recent Connections", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            populateRecentHostsMenu(menu, limit: 8, clearFirst: false)
            menu.addItem(.separator())
        }
        let newItem = NSMenuItem(title: "New Connection…", action: #selector(showNewConnectionSheet), keyEquivalent: "")
        newItem.target = self
        newItem.isEnabled = model.phase == .idle
        menu.addItem(newItem)
        return menu
    }

    private func populateRecentHostsMenu(_ menu: NSMenu, limit: Int, clearFirst: Bool = true) {
        if clearFirst { menu.removeAllItems() }
        let saved = Array(model.resolvedLists.saved.prefix(limit))
        if saved.isEmpty {
            let empty = NSMenuItem(title: "No Recent Connections", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for resolved in saved {
            let title = resolved.displayName
            let item = NSMenuItem(title: title, action: #selector(connectToRecentMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = resolved.id
            item.image = NSImage(systemSymbolName: resolved.symbol, accessibilityDescription: nil)
            if sessions.contains(where: { $0.target.activeHostID == resolved.host.id && $0.canvasWindow != nil }) {
                item.state = .on
            }
            menu.addItem(item)
        }
    }

    @objc private func connectToRecentMenuItem(_ sender: NSMenuItem) {
        guard connectOwner == nil, model.phase == .idle,
              let id = sender.representedObject as? UUID,
              let resolved = model.resolvedLists.saved.first(where: { $0.id == id })
        else { return }
        showConnectWindow()
        model.connectToSaved(resolved)
    }

    private func forgetKeysForSavedHost(_ host: SavedHost) {
        for ep in host.knownAddresses {
            try? knownHosts.forget(host: ep.host, port: ep.port)
            windowSizes.forget(fingerprint: host.fingerprint, addressKey: ep.normalizedKey)
        }
        if let fp = host.fingerprint {
            for entry in knownHosts.all where entry.fingerprint == fp {
                try? knownHosts.forget(key: entry.key)
            }
            windowSizes.forget(fingerprint: fp, addressKey: nil)
            HostUnlockCredentials.deletePassword(forFingerprint: fp)
        }
    }

    @objc private func copyViewerFingerprint() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewerFingerprint, forType: .string)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !isInitialSetup && !isUninstalling
    }

    private func buildConnectWindow() {
        let view = ConnectView(model: model)
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Glass Act" // Window menu
        window.minSize = NSSize(width: 580, height: 440)
        window.setContentSize(NSSize(width: 780, height: 560))
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false // ARC owns it; avoid AppKit double-release on close
        window.center()
        window.setFrameAutosaveName("GlassActConnectWindow")
        window.makeKeyAndOrderFront(nil)
        connectWindow = window
        connectHosting = hosting
    }

    // MARK: - Sessions

    /// Connect: a new session for what the form says, beside any already
    /// open. The connect window follows it until its window opens.
    @objc private func connect() {
        guard connectOwner == nil, model.phase == .idle else { return }
        let host = model.trimmedHost
        guard !host.isEmpty else { return }
        guard let port = UInt16(model.port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            model.notice = .init(kind: .problem, text: "Enter a port number from 1 to 65535.")
            model.showAdvanced = true
            return
        }
        // A host already open comes to the front instead: a host shows one
        // viewer at a time, so a second session would only bump the first.
        // The same Mac by another address (its IP and its .local name) is
        // caught by the key it presented last time.
        let savedKey = model.activeHostID.flatMap { id in savedHosts.hosts.first { $0.id == id }?.fingerprint }
        let candidate = MultiSession.Candidate(
            host: host, port: port,
            hostKey: SavedHost.normalizeFingerprint(model.hostKey) ?? savedKey ?? knownHosts.fingerprint(host: host, port: port),
            savedHostID: model.activeHostID)
        if let id = MultiSession.duplicate(of: candidate, among: sessions.map { $0.policyEntry }),
           let open = sessions.first(where: { $0.id == id }) {
            model.notice = .init(kind: .info, text: "Already connected to “\(open.sessionName)”.")
            open.bringToFront()
            return
        }
        guard let target = model.takeDialTarget(port: port) else { return }
        model.save()
        model.notice = nil
        let session = SessionWindowController(app: self, id: nextSessionID, target: target)
        nextSessionID += 1
        sessions.append(session)
        SessionLog.shared.write("session_open", "sid=\(session.id) open=\(sessions.count)")
        connectOwner = session
        if focusedSession == nil { setFocus(session) }
        session.dial()
    }

    /// Another open session already shows the Mac `session` just reached
    /// (the same key under an address the check before dialing didn't know).
    func openDuplicate(of session: SessionWindowController) -> SessionWindowController? {
        let entry = session.policyEntry
        let candidate = MultiSession.Candidate(host: entry.host, port: entry.port, hostKey: entry.hostKey,
                                               savedHostID: entry.savedHostID)
        guard let id = MultiSession.duplicate(of: candidate, among: sessions.map { $0.policyEntry }, excluding: session.id)
        else { return nil }
        return sessions.first { $0.id == id }
    }

    /// The shared clipboard bookkeeping (Settings › Share the clipboard between hosts).
    let clipboardLedger = ClipboardLedger()

    /// Show an alert about a session that ended without a modal run loop
    /// (which would stall every other session's timers): as a sheet on the
    /// connect window (brought up as `surfaceConnectWindow` does), else on
    /// the window in front; app-modal only with no window to hang it on.
    func presentAlert(_ alert: NSAlert, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        surfaceConnectWindow()
        let candidates = [connectWindow, frontSession?.anyWindow, NSApp.keyWindow]
        if let window = candidates.compactMap({ $0 }).first(where: { $0.isVisible && $0.attachedSheet == nil }) {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { completion(response) }
            }
        } else {
            completion(alert.runModal())
        }
    }

    /// A session ended for a reason to read: show it in the connect window.
    /// With another session's window in use, the connect window comes up
    /// behind it, without taking the keyboard, and the Dock icon bounces once.
    func surfaceConnectWindow() {
        guard !isUninstalling else { return }
        if let key = NSApp.keyWindow, sessions.contains(where: { $0.anyWindow === key }) {
            if connectWindow == nil { showConnectWindow(); return }
            connectWindow?.order(.below, relativeTo: key.windowNumber)
            NSApp.requestUserAttention(.informationalRequest)
        } else {
            showConnectWindow()
        }
    }

    /// Open session windows: Next/Previous Session (⌃⌘] / ⌃⌘[) switch between them when there
    /// are two or more, and go to the Host otherwise (`SessionShortcuts`).
    var sessionWindowCount: Int { sessions.filter { $0.hasWindow }.count }

    /// Window ▸ Next Session / Previous Session.
    @objc private func selectNextSession() { cycleSessions(forward: true) }
    @objc private func selectPreviousSession() { cycleSessions(forward: false) }

    private func cycleSessions(forward: Bool) {
        let current = frontSession ?? focusedSession
        guard let id = MultiSession.cycle(from: current?.id, in: sessions.map { $0.policyEntry }, forward: forward),
              let next = sessions.first(where: { $0.id == id }) else { return }
        next.bringToFront()
    }

    /// Two open hosts with the same name: their windows add the address.
    func updateSessionTitles() {
        let clashing = MultiSession.needsAddressInTitle(sessions.map { $0.policyEntry })
        for session in sessions { session.setTitleNeedsAddress(clashing.contains(session.id)) }
    }

    /// The session the menus act on: the one whose window is in front (or
    /// whose dial the connect window shows, while that's in front).
    private var frontSession: SessionWindowController? {
        for window in [NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }) {
            let window = window.sheetParent ?? window
            if let session = sessions.first(where: { $0.anyWindow === window }) { return session }
            if window === connectWindow, let connectOwner { return connectOwner }
        }
        return nil
    }

    /// The session whose window has the keyboard right now.
    private var keySession: SessionWindowController? {
        sessions.first { $0.anyWindow?.isKeyWindow == true }
    }

    /// Connection › Disconnect: the front session.
    @objc private func disconnect() {
        frontSession?.disconnect()
    }

    /// A session ended (disconnected, gave up, cancelled): forget it.
    func sessionDidEnd(_ session: SessionWindowController) {
        sessions.removeAll { $0 === session }
        SessionLog.shared.write("session_close", "sid=\(session.id) open=\(sessions.count)")
        if connectOwner === session {
            connectOwner = nil
            model.phase = .idle
        }
        let fallback = MultiSession.focus(afterEnding: session.id, focused: focusedSession?.id,
                                          remaining: sessions.map { $0.policyEntry })
        setFocus(sessions.first { $0.id == fallback })
        updateAgentSharing()
        updateSystemShortcutCapture()
        updateSessionTitles()
        guard !isUninstalling else { return }
        // Back to the connect window, unless other sessions are still on screen.
        if !sessions.contains(where: { $0.hasWindow }) { showConnectWindow() }
    }

    func sessionDidOpenWindow(_ session: SessionWindowController) {
        if focusedSession == nil { setFocus(session) }
        updateSessionTitles()
        publishAgentRoster()
        installDisplaysMenuItem()
        updateSystemShortcutCapture()
    }

    func sessionDidBecomeKey(_ session: SessionWindowController) {
        setFocus(session)
        updateSystemShortcutCapture()
    }

    private func setFocus(_ session: SessionWindowController?) {
        guard focusedSession !== session else { return }
        let previous = focusedSession
        focusedSession = session
        previous?.focusChanged()
        session?.focusChanged()
        if let session { SessionLog.shared.write("focus", "sid=\(session.id)") }
        installDisplaysMenuItem()
        retargetAgents()
    }

    /// View ▸ Displays is the focused session's.
    private func installDisplaysMenuItem() {
        guard let viewMenu else { return }
        let wanted = focusedSession?.displaysMenu.viewMenuItem
        guard installedDisplaysItem !== wanted else { return }
        if let old = installedDisplaysItem, let menu = old.menu { menu.removeItem(old) }
        installedDisplaysItem = nil
        if let wanted, wanted.menu == nil {
            viewMenu.insertItem(wanted, at: 0)
            installedDisplaysItem = wanted
        }
    }

    /// A new session window opens a step down and right of the last one,
    /// not on top of it.
    func cascade(_ window: NSWindow) {
        guard let last = sessions.last(where: { $0.anyWindow != nil && $0.anyWindow !== window })?.anyWindow
        else { return }
        window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 26, y: last.frame.maxY - 26))
        if let screen = window.screen ?? last.screen {
            window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
        }
    }

    private func releaseHeldInputEverywhere() {
        for session in sessions { session.controller?.releaseHeldInput() }
    }

    func forgetRememberedWindowSizes(addressKey: String, fingerprint: String) {
        let stillKnown = knownHosts.all.contains { $0.fingerprint == fingerprint }
        windowSizes.forget(fingerprint: stillKnown ? nil : fingerprint, addressKey: addressKey)
        if !stillKnown, let norm = SavedHost.normalizeFingerprint(fingerprint) {
            for var saved in savedHosts.hosts where saved.fingerprint == norm {
                saved.fingerprint = nil
                savedHosts.update(saved)
            }
        }
    }

    // MARK: - Agents (Settings › Agents)

    /// The drivers agents reach through the socket: the default one
    /// (swapped per dial and as the focus moves) and every session's, for
    /// a command that names its session (`viewer_session`). Read on the
    /// socket's thread, so behind a lock.
    private final class AgentTarget: @unchecked Sendable {
        struct Listed {
            var id: Int
            var name: String
            var address: String
            var focused: Bool
            var agentActive: Bool
            var driver: AgentDriver?
        }
        private let lock = NSLock()
        private var current: AgentDriver?
        private var currentID: Int?
        private var listed: [Listed] = []
        var driver: AgentDriver? { lock.withLock { current } }
        func set(_ driver: AgentDriver?, id: Int?) { lock.withLock { current = driver; currentID = id } }
        func setRoster(_ roster: [Listed]) { lock.withLock { listed = roster } }

        /// `viewer_sessions`: what's open, and which one gets commands that
        /// don't name a session.
        func roster() -> [String: Any] {
            lock.withLock {
                ["sessions": listed.map { s -> [String: Any] in
                    ["session": s.id, "name": s.name, "address": s.address, "focused": s.focused,
                     "agent_active": s.agentActive, "connected": s.driver != nil,
                     "default": s.id == currentID]
                }]
            }
        }

        func driver(for session: Int) -> AgentDriver? {
            lock.withLock { listed.first { $0.id == session }?.driver }
        }

        func hasSession(_ session: Int) -> Bool {
            lock.withLock { listed.contains { $0.id == session } }
        }
    }

    /// Keep the agents' list of sessions current.
    private func publishAgentRoster() {
        let allowed = settings.allowAgents
        agentTarget.setRoster(sessions.map { session in
            AgentTarget.Listed(id: session.id, name: session.sessionName,
                               address: HostEndpoint(host: session.target.host, port: session.target.port).displayAddress,
                               focused: session.isFocused, agentActive: session.agentActive,
                               driver: allowed ? session.controller?.agentDriver : nil)
        })
    }

    /// Serve `viewer.sock` while agents are allowed, pointed at a session's
    /// driver (none between sessions).
    func updateAgentSharing() {
        let allowed = settings.allowAgents
        for session in sessions { session.updateAgentDriver(allowed: allowed) }
        retargetAgents()
        if allowed, agentServer == nil {
            let target = agentTarget
            let server = AgentSocketServer(path: AgentPaths.viewerSocket) { op, args in
                if op == "viewer_sessions" { return target.roster() }
                // A command can name its session (`glassact --session viewer:<n>`).
                if let named = AgentDriver.viewerSessionArgument(args) {
                    guard target.hasSession(named) else {
                        throw AgentDriver.Failure("Glass Act Viewer has no session \(named) (see viewer_sessions)")
                    }
                    guard let driver = target.driver(for: named) else {
                        if op == "status" { return ["connected": false, "via": "Glass Act Viewer", "session": named, "error": "session \(named) isn't connected right now"] }
                        throw AgentDriver.Failure("Glass Act Viewer's session \(named) isn't connected right now")
                    }
                    var rest = args
                    rest.removeValue(forKey: AgentDriver.viewerSessionKey)
                    return try driver.perform(op, rest)
                }
                guard let driver = target.driver else {
                    if op == "status" { return ["connected": false, "via": "Glass Act Viewer", "error": "Glass Act Viewer isn't connected to a host"] }
                    throw AgentDriver.Failure("Glass Act Viewer isn't connected to a host")
                }
                return try driver.perform(op, args)
            }
            do {
                try server.start()
                agentServer = server
                note("agents can use the focused session (\(AgentPaths.viewerSocket.path))")
            } catch {
                note("agents: \(error)")
            }
            // CLI agents connect per command: an agent quiet for 30 s is done.
            agentIdleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for session in self.sessions where session.agentActive {
                        guard let driver = session.controller?.agentDriver, driver.idleUS > 30_000_000 else { continue }
                        driver.endAgentSession()
                    }
                }
            }
        } else if !allowed, let server = agentServer {
            server.stop()
            agentServer = nil
            agentIdleTimer?.invalidate()
            agentIdleTimer = nil
        }
    }

    /// The socket drives the focused session; one an agent is using right
    /// now keeps it, so a click into another window never moves an agent
    /// mid-task onto a different Mac.
    private func retargetAgents() {
        let entries = sessions.map { $0.policyEntry }
        let id = MultiSession.agentTarget(current: agentTargetSession.flatMap { $0.ended ? nil : $0.id },
                                          focused: focusedSession?.id, entries: entries)
        agentTargetSession = sessions.first { $0.id == id }
        agentTarget.set(settings.allowAgents ? agentTargetSession?.controller?.agentDriver : nil, id: agentTargetSession?.id)
        publishAgentRoster()
    }

    /// A session's agent started or stopped.
    func agentActivityChanged() {
        retargetAgents()
    }

    /// Connection › Stop Agent: end every agent's turn and drop their connections.
    @objc private func stopAgent() {
        agentTarget.driver?.endAgentSession()
        for session in sessions where session.agentActive {
            session.controller?.agentDriver?.endAgentSession()
            session.agentActiveChanged(false)
        }
        agentServer?.stop()
        agentServer = nil
        agentIdleTimer?.invalidate()
        agentIdleTimer = nil
        updateAgentSharing()
    }

    /// Quit closes every session cleanly (a host otherwise waits out its
    /// liveness timeout before accepting the next viewer), saying why: the
    /// wait (normally one round trip) lets the goodbyes out before exit.
    func applicationWillTerminate(_ notification: Notification) {
        if isUninstalling { return }
        systemShortcutTap.stop()
        for session in sessions { session.shutdown(bye: ViewerBye.quit) }
        agentServer?.stop()
        for session in sessions { session.waitUntilClosed(timeout: 1) }
        SessionLog.shared.write("quit", "sessions=\(sessions.count)")
        SessionLog.shared.flush() // the session_end summary must reach disk
    }

    /// Closing Setup finishes onboarding (opening Connect on first launch).
    /// (Session windows have their session as delegate.)
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow {
            settingsTimer?.invalidate()
            settingsTimer = nil
            return
        }
        if window === uninstallWindow {
            uninstallWindow = nil
            uninstallHosting = nil
            return
        }
        if window === setupWindow {
            setupTimer?.invalidate()
            setupTimer = nil
            setupWindow = nil
            setupHosting = nil
            if !isUninstalling {
                UserDefaults.standard.set(Self.currentSetupVersion, forKey: Self.setupVersionKey)
                if isInitialSetup {
                    isInitialSetup = false
                    showConnectWindow()
                }
            }
        }
    }

    // MARK: - System shortcuts (View › Send System Shortcuts, #47)

    func applicationDidBecomeActive(_ notification: Notification) {
        permissions.refresh()
        updateSystemShortcutCapture()
    }

    func applicationWillResignActive(_ notification: Notification) {
        releaseHeldInputEverywhere()
        updateSystemShortcutCapture(forceInactive: true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        releaseHeldInputEverywhere()
        updateSystemShortcutCapture()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === setupWindow || window === settingsWindow {
            permissions.refresh()
        }
    }

    /// The Mac has one shortcut tap: it captures for the session window
    /// that has the keyboard, never one behind it.
    private var isSessionAcceptingSystemShortcuts: Bool {
        NSApp.isActive && !menuTracking && keySession?.acceptsSystemShortcuts == true
    }

    func updateSystemShortcutCapture(promptIfNeeded: Bool = false, forceInactive: Bool = false) {
        permissions.refresh()
        if promptIfNeeded && !permissions.accessibility {
            permissions.requestAccessibility()
        }
        // Running while any open session window sends system shortcuts.
        let wanted = sessions.contains { $0.canvasWindow != nil && $0.controller != nil && $0.sendsSystemShortcuts }
        guard wanted else {
            if systemShortcutTap.isRunning {
                systemShortcutTap.stop()
                SessionLog.shared.write("system_shortcuts", "started=0")
            }
            return
        }
        let capturing = !forceInactive && isSessionAcceptingSystemShortcuts
        let a11y = ViewerPermissions.localAccessibility()
        if systemShortcutTap.isRunning {
            if !permissions.accessibility {
                // Permission was revoked while the session was open.
                systemShortcutTap.stop()
                SessionLog.shared.write("system_shortcuts", "started=0 revoked=1")
                return
            }
            systemShortcutTap.update(capturing: capturing, localAccessibility: a11y)
            if capturing { systemShortcutTap.checkHealth() }
        } else if permissions.accessibility {
            let started = systemShortcutTap.start(capturing: capturing, localAccessibility: a11y)
            SessionLog.shared.write("system_shortcuts", "started=\(started ? 1 : 0) ax=1")
        }
    }

    private func handleCapturedSystemKey(_ key: SystemShortcutTap.CapturedKey) {
        guard isSessionAcceptingSystemShortcuts, let controller = keySession?.controller else { return }
        if key.isKeyDown {
            for event in SystemShortcuts.reconcileModifiers(modifierFlags: key.modifierFlags, heldKeys: controller.held.keys) {
                controller.sendInput(kind: event.kind, x: event.x, y: event.y, a: event.a, b: event.b)
            }
        }
        let forwarded = Int(Int32(bitPattern: KeyModifiers.forwarded(key.modifierFlags)))
        controller.sendInput(kind: key.isKeyDown ? 5 : 6, x: Int(key.keyCode), y: 0, a: forwarded, b: 0)
        if !key.isKeyDown {
            // The tap delivers keyDown/keyUp on DispatchQueue.main.async while AppKit delivers
            // flagsChanged on its own event queue. If ⌘/⇧/⌥/⌃ was already let go before keyDown
            // ran, reconcileModifiers re-pressed it for the shortcut; release any modifier no
            // longer held locally right after the shortcut key goes up.
            controller.releaseStaleModifiers(modifierFlags: NSEvent.modifierFlags.rawValue)
        }
    }
}
