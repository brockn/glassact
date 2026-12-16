import AppKit
import GlassActAV1Decode
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import SwiftUI
import os

/// One Viewer session (§9): a dial to one host, its redials and sign-in, and
/// the session window that shows it. The app delegate keeps a list of these,
/// so several hosts can be open at once, each in its own window.
///
/// The connect window follows one dial at a time: the session that is the
/// app's `connectOwner` mirrors its `phase` into the `ConnectModel` (and
/// takes the sign-in form). A session that loses its connection while
/// another dial has the connect window redials quietly.
///
/// What the whole Mac has only one of follows the focused session (the one
/// whose window was key last): system audio, clipboard sync, the system
/// shortcut tap and View ▸ Displays.
@MainActor
final class SessionWindowController: NSObject, NSWindowDelegate {
    private unowned let app: ViewerAppDelegate
    /// Short and unique for this launch: the session log's `sid=` and the
    /// `[n]` on status lines.
    let id: Int
    /// Who to dial and how, frozen at Connect (`ConnectModel.DialTarget`).
    private(set) var target: ConnectModel.DialTarget
    private(set) var controller: ViewerController?
    /// The session window while it shows a live picture.
    private(set) var canvasWindow: NSWindow?
    /// The session window held open while the session reconnects: its last
    /// picture, frozen under a "Reconnecting…" banner. The next connection
    /// presents into it, so it keeps its place, size and full screen.
    private(set) var pausedWindow: NSWindow?
    /// The session's window, live or held open while it reconnects.
    var anyWindow: NSWindow? { canvasWindow ?? pausedWindow }
    var hasWindow: Bool { anyWindow != nil }
    /// Another open session has the same name: the title adds the address.
    private var titleNeedsAddress = false
    /// What the session window is called: the nearby Mac's name, else the address.
    private(set) var sessionName: String
    /// Ended for good (disconnected, gave up, cancelled): the app drops it.
    private(set) var ended = false

    /// This session's stage. The connect window shows it while this session
    /// is the app's `connectOwner`.
    private(set) var phase: ConnectModel.Phase = .idle {
        didSet { mirrorPhase() }
    }

    private var model: ConnectModel { app.model }

    private var configurePoll: Timer?
    private var configurePollInFlight = false
    /// Connected, waiting for the first picture before showing the session
    /// window (`presentOnFirstPicture`).
    private var picturePoll: Timer?
    private var picturePollInFlight = false
    private var picturePollGeneration = 0
    private var picturePollSharedWindow = false
    /// The scheduled automatic redial, cancellable from the connect window.
    private var pendingRedial: DispatchWorkItem?
    /// When this run of approval-wait redials began (nil when not waiting).
    private var approvalWaitStarted: Date?
    private static let approvalWaitLimit: TimeInterval = 180
    /// The key this dial pinned ("" = trust on first use).
    private var dialPin = ""
    /// This Connect already asked the host how new viewers get in (§3.9);
    /// later redials don't ask again.
    private var askedHowToJoin = false
    /// Bumped by endSession: an answer for an abandoned attempt is dropped.
    private var signInGeneration = 0
    private var trustingOnFirstUse = false
    private var pendingSignInSecret: SecretBytes?
    // Per-canvas-window state, released in teardownCanvasWindow().
    private var titleTimer: Timer?
    private var occlusionObserver: NSObjectProtocol?
    private var thumbnailTimer: Timer?
    private var reconnect = ReconnectPolicy()
    // Single-window mode + Host screen-lock flow (§4.10)
    private var singleWindowFlow = SingleWindowFlow()
    private var singleWindowMode: Bool { singleWindowFlow.sharingSingleWindow }
    private var selectedWindowID: UInt32 { singleWindowFlow.selectedWindowID }
    private var selectedWindowTitle = ""
    private var windowPicker: WindowPicker?
    /// Display choice (§4.10): this window's Displays overview popover, and
    /// View ▸ Displays while this session has the focus.
    let displaysMenu = DisplaysMenu()
    // Remote unlock (§4.10): interactive Lock Screen banner + optional sheet + pending Keychain save.
    private let unlockModel = RemoteUnlockModel()
    private var unlockSheetWindow: NSWindow?
    private var pendingUnlockSaveSecret: SecretBytes?
    private var pendingUnlockSaveFingerprint: String?
    private var pendingUnlockSaveTimer: Timer?
    private var unlockSendTimeoutWork: DispatchWorkItem?
    /// What the host's HOST_NOTICE / Remote Unlock state asks this window to show (nil: nothing).
    private var canvasNotice: CanvasNotice?
    /// The picture's grid now: the window's first, then each in-session change (a display
    /// pick, a refit), for the live subtitle's size.
    private var shownGrid: TileGrid?
    /// An agent is driving this session (Settings › Agents).
    private(set) var agentActive = false

    init(app: ViewerAppDelegate, id: Int, target: ConnectModel.DialTarget) {
        self.app = app
        self.id = id
        self.target = target
        self.sessionName = target.displayName
        super.init()
        displaysMenu.onPick = { [weak self] id in self?.controller?.selectDisplay(id) }
        displaysMenu.onRequestSnapshots = { [weak self] in self?.controller?.requestDisplaySnapshots(maxSide: 640) }
        displaysMenu.onWillShowPopover = { [weak self] in self?.controller?.releaseHeldInput() }
        wireUnlockModel()
    }

    // MARK: - Status and the connect window

    /// A status line: the session log and the console, tagged with this session.
    private func note(_ text: String) {
        print("glassact-viewer[\(id)]: \(text)")
        SessionLog.shared.text("status", "[\(id)] \(text)")
    }

    /// A session-log event, tagged with this session.
    private func log(_ kind: String, _ fields: String = "") {
        SessionLog.shared.write(kind, fields.isEmpty ? "sid=\(id)" : fields + " sid=\(id)")
    }

    var isConnectOwner: Bool { app.connectOwner === self }

    /// Take the connect window for this dial's status, unless another dial
    /// has it. Returns whether this session has it now.
    @discardableResult
    private func claimConnectWindow() -> Bool {
        if app.connectOwner == nil, !ended {
            app.connectOwner = self
            mirrorPhase()
        }
        return isConnectOwner
    }

    private func mirrorPhase() {
        guard isConnectOwner else { return }
        switch phase {
        case .idle, .inSession:
            // In its window (or over): the connect window is free for the next connection.
            app.connectOwner = nil
            model.phase = .idle
            model.connectHint = nil
        default:
            model.phase = phase
        }
    }

    private func showConnectWindowIfOwner() {
        if claimConnectWindow() { app.showConnectWindow() }
    }

    /// Whether this session has the focus (system audio, clipboard, shortcuts).
    var isFocused: Bool { app.focusedSession === self }

    /// This session's sound is heard: it's in front, or every session's is
    /// (Settings › Play sound from every session).
    var playsAudio: Bool { isFocused || ViewerSettings.shared.hearAllSessions }
    private var audioMuted = false

    /// The focus moved to or from this session.
    func focusChanged() {
        audioPolicyChanged()
        if !isFocused { controller?.releaseHeldInput() }
    }

    /// Mute (or unmute) this session's sound. A muted session also asks its
    /// host for the Low bitrate — the existing AUDIO_CONFIG, no new wire —
    /// so a session in the background doesn't spend bandwidth on sound
    /// nobody hears; coming forward asks for its own bitrate again.
    func audioPolicyChanged() {
        let muted = !playsAudio
        guard let controller, muted != audioMuted else { return }
        audioMuted = muted
        controller.setAudioMuted(muted)
        applyLiveAudioConfig()
    }

    func bringToFront() {
        if let window = anyWindow {
            window.makeKeyAndOrderFront(nil)
        } else if isConnectOwner {
            app.showConnectWindow()
        }
        NSApp.activate()
    }

    /// This session as the multi-session rules see it.
    var policyEntry: MultiSession.Entry {
        MultiSession.Entry(id: id, name: sessionName, host: target.host, port: target.port,
                           hostKey: activeHostFingerprint, savedHostID: target.activeHostID,
                           hasWindow: hasWindow, agentActive: agentActive)
    }

    /// The window's name: the host's, with its address when another open
    /// session has the same name.
    private var windowTitleName: String {
        MultiSession.title(name: sessionName, host: target.host, port: target.port, disambiguate: titleNeedsAddress)
    }

    func setTitleNeedsAddress(_ needed: Bool) {
        guard needed != titleNeedsAddress else { return }
        titleNeedsAddress = needed
        if let window = anyWindow, !singleWindowMode { window.title = windowTitleName }
    }

    // MARK: - Dialing

    /// Dial (the first time, and each redial) with this session's target.
    func dial() {
        guard controller == nil, !ended else { return }
        pendingRedial?.cancel()
        pendingRedial = nil
        let host = target.host, port = target.port
        // Pin: what the user typed, else the key remembered for this
        // host:port, else trust on first use (remembered once a session
        // actually comes up — see rememberHostKeyIfNew).
        let typed = target.hostKey
        let fingerprint = typed.isEmpty ? (app.knownHosts.fingerprint(host: host, port: port) ?? "") : typed
        trustingOnFirstUse = fingerprint.isEmpty
        dialPin = fingerprint
        if phase == .idle { phase = .connecting }
        note(trustingOnFirstUse ? "connecting to a new host (trust on first use)…" : "connecting…")
        let sessionSettings = target.activeSettings
        // A redial into a held window asks for that window's screen and size.
        let screen = pausedWindow?.screen ?? NSScreen.main ?? app.connectWindow?.screen ?? NSScreen.screens.first
        let colorPref = ColorPreference(rawValue: sessionSettings.colorPreference) ?? .automatic
        let displaySupportsP3 = screen?.canRepresent(.p3) ?? false
        let displaySupportsEDR = (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.0
        let requestedColorCaps = colorPref.requestedCaps(displaySupportsP3: displaySupportsP3,
                                                         displaySupportsEDR: displaySupportsEDR)
        let audioLayout = AudioChannelLayout(rawValue: sessionSettings.audioChannelLayout) ?? .stereo
        // A session in the background starts at the Low bitrate (it plays silence).
        let audioBitrate = playsAudio
            ? AudioBitratePreset(rawValue: sessionSettings.audioBitratePreset) ?? .balanced
            : .low
        let audioFrameDuration = AudioFrameDuration(rawValue: sessionSettings.audioFrameDuration) ?? .ms10
        let controller = ViewerController(host: host, port: port, fingerprint: fingerprint,
                                          identity: app.viewerIdentity, cursorMetadata: app.cursorMetadata,
                                          videoDecoders: .glassAct(av1: sessionSettings.videoAV1),
                                          maximumFramesPerSecond: screen?.maximumFramesPerSecond ?? 60,
                                          // The Host is still sharing a display while the picker opens.
                                          systemAudio: target.shareMode != .window,
                                          audioChannelLayout: audioLayout,
                                          audioBitratePreset: audioBitrate,
                                          audioFrameDuration: audioFrameDuration,
                                          requestedColorCaps: requestedColorCaps)
        controller.logTag = String(id)
        // One clipboard, several hosts: only the focused session syncs it.
        controller.pasteboard = FocusGatedPasteboard(
            MacPasteboard(), session: id, ledger: app.clipboardLedger,
            isFocused: { [weak self] in MainActor.assumeIsolated { self?.isFocused ?? false } },
            shareBetweenHosts: { MainActor.assumeIsolated { ViewerSettings.shared.shareClipboardBetweenHosts } })
        let tag = id
        controller.onStatus = { text in
            print("glassact-viewer[\(tag)]: \(text)")
            SessionLog.shared.text("status", "[\(tag)] \(text)")
            ViewerAppDelegate.log.notice("[\(tag, privacy: .public)] \(text, privacy: .public)")
        }
        canvasNotice = nil
        resetRemoteUnlockForNewDial()
        displaysMenu.clearSnapshots()
        controller.onHostNotice = { [weak self, weak controller] code in
            guard let self, let controller, self.controller === controller else { return }
            self.hostNoticeChanged(code)
        }
        controller.onUnlockState = { [weak self, weak controller] state in
            guard let self, let controller, self.controller === controller else { return }
            self.handleUnlockState(state)
        }
        controller.onDisplaySnapshot = { [weak self, weak controller] snapshot in
            guard let self, let controller, self.controller === controller else { return }
            self.displaysMenu.receiveSnapshot(snapshot)
        }
        // Identity-checked: a late failure from a controller we already
        // replaced must not tear down the new session.
        controller.onConnectionFailed = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.handleConnectionFailure()
        }
        controller.onHostKeyChanged = { [weak self, weak controller] expected, presented in
            guard let self, let controller, self.controller === controller else { return }
            self.handleHostKeyChanged(expected: expected, presented: presented)
        }
        controller.onWindowList = { [weak self, weak controller] windows in
            guard let self, let controller, self.controller === controller,
                  self.singleWindowFlow.receivedWindowList() else { return }
            self.showWindowPicker(windows)
        }
        controller.onHostEndedSession = { [weak self, weak controller] reason in
            guard let self, let controller, self.controller === controller else { return }
            self.handleHostEndedSession(reason)
        }
        controller.onIncompatibleHost = { [weak self, weak controller] version in
            guard let self, let controller, self.controller === controller else { return }
            self.handleIncompatibleHost(version)
        }
        controller.onGeometryChanged = { [weak self, weak controller] w, h in
            guard let self, let controller, self.controller === controller else { return }
            self.handleGeometryChanged(w, h)
        }
        controller.onDisplayPickerChanged = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.displaysMenu.update(controller.displayPicker)
        }
        singleWindowFlow.beginSession(singleWindow: target.shareMode == .window)
        controller.singleWindow = singleWindowFlow.userChoseSingleWindow
        controller.setQualityPrefs(floor: sessionSettings.qualityFloor,
                                   motionPreference: sessionSettings.motionPreference)
        controller.setAudioMuted(!playsAudio)
        audioMuted = !playsAudio
        self.controller = controller
        app.updateAgentSharing() // a new dial gets a new driver; agents keep their socket
        if app.noPause {
            controller.setPauseEnabled(false)
            note("--no-pause — pausing while occluded disabled (demo mode)")
        }
        controller.start()

        // Handshake geometry (set BEFORE start): the request rides HELLO_OK,
        // the host holds pixels until settled — no data at a rejected size.
        // Single-window mode skips this: the canvas is the window's own pixels,
        // so there's no display resolution to negotiate.
        handshakeUsedRememberedSize = false
        if !singleWindowFlow.userChoseSingleWindow,
           let screen {
            let mode = target.resolution.rawValue + 1 // 1=ClientRes 2=Scale 3=Native 4=Virtual
            let scale = Int(screen.backingScaleFactor)
            // frame, not visibleFrame: display MODES are full-screen sizes.
            var pts = screen.frame.size
            if mode == Int(GeometryMode.virtualDisplay) || mode == Int(GeometryMode.scale) {
                // A virtual display the size of the session window (it then
                // follows the window — see requestVirtualDisplaySize): the
                // remembered windowed size clamped to this screen, else most of
                // the screen. Scale Down fits the same window, so its picture
                // shows 1:1: scaled to the full screen, it overflowed the
                // visible area (menu bar, Dock) and opened a pan viewport instead.
                let screenMax = Self.largestWindowContentSize(on: screen)
                if let held = pausedWindow {
                    pts = held.styleMask.contains(.fullScreen)
                        ? screen.frame.size
                        : held.contentView?.bounds.size ?? held.contentLayoutRect.size
                    handshakeUsedRememberedSize = true
                } else if let windowMode = SessionWindowMode(geometryMode: UInt8(mode)),
                   let remembered = app.windowSizes.size(fingerprint: activeHostFingerprint,
                                                         addressKey: activeAddressKey,
                                                         mode: windowMode) {
                    app.windowSizes.promote(fingerprint: activeHostFingerprint, addressKey: activeAddressKey,
                                            mode: windowMode)
                    pts = SessionWindowSizing.handshakeContentSize(remembered: remembered,
                                                                   mode: windowMode,
                                                                   screenMax: screenMax)
                    handshakeUsedRememberedSize = true
                } else {
                    pts = screenMax
                }
            }
            let name = ["", "Client Resolution", "Scale", "Native", "Virtual Display"][mode]
            note("geometry request: \(name) \(Int(pts.width))×\(Int(pts.height)) @\(scale)x"
                 + (handshakeUsedRememberedSize ? " (remembered)" : ""))
            controller.setRequestedGeometry(mode: UInt8(mode),
                                            widthPoints: Int(pts.width),
                                            heightPoints: Int(pts.height), scale: scale)
            requestedGeometry = (UInt8(mode), Int(pts.width), Int(pts.height), scale)
        }
        // Main-runloop timers fire on the main thread; the bodies are
        // main-actor methods (assumeIsolated also checks that at runtime).
        configurePoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.configurePollFired() }
        }
    }

    private func configurePollFired() {
        guard !configurePollInFlight, let controller else { return }
        configurePollInFlight = true
        controller.configuredGrid { [weak self] grid in
            guard let self else { return }
            self.configurePollInFlight = false
            // A stale answer from a session that has since been replaced.
            guard let grid, self.controller === controller, self.configurePoll != nil else { return }
            self.configured(grid: grid)
        }
    }

    private func configured(grid: TileGrid) {
        configurePoll?.invalidate()
        configurePoll = nil
        approvalWaitStarted = nil
        rememberHostKeyIfNew()
        let supportsWindowList = controller?.hostSupportsWindowList() == true
        if singleWindowFlow.userChoseSingleWindow && singleWindowFlow.selectedWindowID == 0
            && !supportsWindowList && singleWindowFlow.hostNotice != HostNotice.screenLocked {
            note("host did not offer window list — showing full display")
        }
        let actions = singleWindowFlow.sessionConfigured(hostSupportsWindowList: supportsWindowList)
        applySingleWindowActions(actions)
    }

    private func stopPicturePoll() {
        picturePoll?.invalidate()
        picturePoll = nil
        picturePollInFlight = false
        picturePollGeneration += 1
    }

    /// Show the session window only once the canvas has content: on a slow
    /// link the first tiles or video frame can take seconds, and a window
    /// shown at the handshake sat black meanwhile. The connect window says
    /// what's happening until then. Uses the canvas as configured when the
    /// picture arrives (an in-session resize before it only changes the size).
    private func presentOnFirstPicture(sharedWindow: Bool) {
        if picturePoll != nil && picturePollSharedWindow == sharedWindow { return }
        stopPicturePoll()
        picturePollSharedWindow = sharedWindow
        let generation = picturePollGeneration
        phase = .loadingPicture
        picturePoll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.picturePollFired(sharedWindow: sharedWindow, generation: generation)
            }
        }
    }

    private func picturePollFired(sharedWindow: Bool, generation: Int) {
        guard !picturePollInFlight, let controller else { return }
        picturePollInFlight = true
        controller.hasPicture { [weak self] ready in
            guard let self, self.picturePollGeneration == generation else { return }
            self.picturePollInFlight = false
            guard ready, self.controller === controller, self.picturePoll != nil,
                  let grid = controller.configuredGrid() else { return }
            // Presenting into a window mid full-screen animation crashes
            // AppKit: a held window's picture waits for the transition to end.
            if self.pausedWindow != nil, self.inFullScreenTransition { return }
            self.stopPicturePoll()
            self.openCanvasWindow(grid: grid, sharedWindow: sharedWindow)
            if sharedWindow { self.maybeRequestHostFit(grid: grid) }
        }
    }

    /// Trust on first use: the first session with an unpinned host proved
    /// out (both TLS directions + the HELLO), so remember the key it used.
    private func rememberHostKeyIfNew() {
        guard trustingOnFirstUse, let presented = controller?.observedHostFingerprint else { return }
        trustingOnFirstUse = false
        do {
            try app.knownHosts.remember(host: target.host, port: target.port, fingerprint: presented)
            app.windowSizes.migrateAddressToFingerprint(addressKey: target.addressKey, fingerprint: presented)
            let code = controller?.verificationCode().map { " · code \($0)" } ?? ""
            note("trusted new host key \(presented) for \(target.host):\(target.port)\(code)")
        } catch {
            note("couldn't remember the host key: \(error.localizedDescription)")
        }
    }

    /// The host ended the session on purpose (single-window mode: the shared
    /// window closed or its app quit). No redial: there's nothing to
    /// reconnect to.
    private func handleHostEndedSession(_ reason: String) {
        log("ended_by_host", "reason=\"\(reason)\"")
        endSession(reporting: .init(kind: .info, text: "“\(sessionName)” ended the session: \(reason)."))
    }

    /// The host runs a different build (another wire version): the two
    /// ends must match (until 1.0 the protocol changes between builds), so
    /// redialing can't help. Say which side is behind, and offer to update.
    private func handleIncompatibleHost(_ hostVersion: UInt8) {
        log("incompatible_host", "host_wire=\(hostVersion) viewer_wire=\(WireVersion.current)")
        endSession()
        let hostNewer = hostVersion > WireVersion.current
        let which = hostNewer ? "this Viewer" : "Glass Act Host on “\(sessionName)”"
        model.notice = .init(kind: .problem,
                             text: "Didn’t connect: “\(sessionName)” runs a \(hostNewer ? "newer" : "older") "
                                 + "version of Glass Act. Update \(which).",
                             detail: "host protocol \(hostVersion), this Viewer \(WireVersion.current)")
        let alert = NSAlert()
        alert.messageText = "“\(sessionName)” runs a different version of Glass Act"
        alert.informativeText = "This Host and Viewer are too far apart in version to work together. "
            + (hostNewer ? "The Host is newer: update this Viewer."
                         : "This Viewer is newer: update Glass Act Host on “\(sessionName)” (its menu › Check for Updates…).")
        let offerUpdate = hostNewer && app.updater.isEnabled
        if offerUpdate {
            alert.addButton(withTitle: "Check for Updates…")
            alert.addButton(withTitle: "Not Now")
        }
        // A sheet, not runModal: a modal loop would stall every other
        // session's main-run-loop timers until it's answered.
        app.presentAlert(alert) { [app] response in
            if offerUpdate, response == .alertFirstButtonReturn { app.updater.checkForUpdates(nil) }
        }
    }

    /// A pinned host presented a different key: never redial into it. Like
    /// SSH, re-trusting is a deliberate act (forget, then connect again).
    private func handleHostKeyChanged(expected: String, presented: String) {
        endSession()
        let dialHost = target.host, dialPort = target.port
        let remembered = app.knownHosts.fingerprint(host: dialHost, port: dialPort) == expected
        model.notice = .init(kind: .problem, text: "Didn’t connect: “\(sessionName)” presented a different key.",
                             detail: "expected \(expected), presented \(presented)")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = remembered ? "“\(sessionName)” has a new identity"
                                       : "The host key doesn’t match"
        let source = remembered ? "the one remembered from earlier connections" : "the host key you entered"
        alert.informativeText = """
            \(dialHost) presented a different key than \(source).

            Expected:  \(SettingsView.abbreviated(expected))
            Presented: \(SettingsView.abbreviated(presented))

            This happens when the host’s identity was reset — and it’s also exactly \
            what someone listening in between would look like. Only continue if you \
            know why it changed.
            """
        alert.addButton(withTitle: "Cancel")
        if remembered {
            let forget = alert.addButton(withTitle: "Forget Saved Key")
            forget.hasDestructiveAction = true
        }
        let addressKey = target.addressKey
        app.presentAlert(alert) { [app] response in
            guard response == .alertSecondButtonReturn else { return }
            try? app.knownHosts.forget(host: dialHost, port: dialPort)
            HostUnlockCredentials.deletePassword(forFingerprint: expected)
            app.forgetRememberedWindowSizes(addressKey: addressKey, fingerprint: expected)
            app.model.notice = .init(kind: .info,
                                     text: "Forgot the saved key. Connect again to trust the host’s new key — "
                                        + "then check the code it shows matches.")
        }
    }

    /// The user cancelled from the connect window (connecting, waiting for
    /// approval, reconnecting, or choosing a window).
    func cancelConnecting() {
        note("cancelled")
        endSession()
    }

    /// Connection › Disconnect, or the session window closed.
    func disconnect() {
        guard !ended else { return }
        note("disconnected by the user")
        let name = sessionName
        endSession()
        model.notice = .init(kind: .info, text: "Disconnected from “\(name)”.")
    }

    /// End the session for a reason the person should see: the connect
    /// window comes forward with it, even while other sessions are open
    /// (without taking the keyboard from one of them).
    private func endSession(reporting notice: ConnectModel.Notice) {
        endSession()
        model.notice = notice
        app.surfaceConnectWindow()
    }

    /// Drop the session, whatever stage it reached. The app forgets it.
    func endSession() {
        guard !ended else { return }
        thumbnailTimer?.invalidate(); thumbnailTimer = nil
        if !app.isUninstalling, canvasWindow != nil, !singleWindowFlow.awaitingUnlockForPicker {
            captureActiveHostThumbnail()
        }
        pendingRedial?.cancel(); pendingRedial = nil
        configurePoll?.invalidate(); configurePoll = nil
        stopPicturePoll()
        windowPicker?.close(); windowPicker = nil
        teardownCanvasWindow()
        controller?.agentDriver?.endAgentSession()
        controller?.stop(); controller = nil
        agentActiveChanged(false)
        reconnect.reset()
        approvalWaitStarted = nil
        askedHowToJoin = false
        signInGeneration += 1
        pendingSignInSecret?.wipe()
        pendingSignInSecret = nil
        if isConnectOwner {
            model.signInPassword = ""
            model.signInSaveUnlockPassword = false
            model.signInError = nil
            model.signInBusy = false
            model.signInHostKey = nil
            model.connectHint = nil
        }
        singleWindowFlow.reset()
        selectedWindowTitle = ""
        canvasNotice = nil
        resetRemoteUnlockForNewDial()
        displaysMenu.clearSnapshots()
        handshakeUsedRememberedSize = false
        phase = .idle // frees the connect window
        ended = true
        app.sessionDidEnd(self)
    }

    /// Quit or uninstall: say goodbye to the host. The caller then waits
    /// (`waitUntilClosed`) for every session, so the goodbyes go out together.
    func shutdown(bye: UInt8) {
        pendingRedial?.cancel(); pendingRedial = nil
        configurePoll?.invalidate(); configurePoll = nil
        stopPicturePoll()
        thumbnailTimer?.invalidate(); thumbnailTimer = nil
        saveWindowSizeOnTeardown()
        controller?.agentDriver?.endAgentSession()
        controller?.stop(bye: bye)
    }

    func waitUntilClosed(timeout: Double) {
        controller?.waitUntilClosed(timeout: timeout)
    }

    /// Uninstall, after `shutdown`: close every window without saving anything.
    func discardForUninstall() {
        controller = nil
        windowPicker?.close(); windowPicker = nil
        teardownCanvasWindow()
        ended = true
    }

    /// The host sent its shareable-window list → show the picker. On pick, tell
    /// the host to swap its capture to that window: the host reconfigures in
    /// place (no reconnect) and re-HELLOs at the window's dimensions, which
    /// arrives as onGeometryChanged and waits for the picked window's first
    /// frame before opening the presentation window.
    private func showWindowPicker(_ windows: [WireWindow]) {
        let picker = WindowPicker()
        windowPicker = picker
        picker.show(windows: windows, hostName: sessionName, onPick: { [weak self] id in
            guard let self else { return }
            self.windowPicker = nil
            self.singleWindowFlow.pickedWindow(id)
            self.syncSingleWindowControllerFlag()
            self.selectedWindowTitle = windows.first { $0.windowID == id }.map {
                [$0.appName, $0.title].filter { !$0.isEmpty }.joined(separator: " — ")
            } ?? "Shared window"
            self.note("sharing \(self.selectedWindowTitle)…")
            self.phase = .loadingPicture
            self.controller?.selectWindow(id)
        }, onCancel: { [weak self] in
            guard let self else { return }
            self.windowPicker = nil
            self.singleWindowFlow.cancelledPicker()
            self.cancelConnecting()
        })
    }

    /// In-session geometry change (§4.10; window pick / resize / fullscreen /
    /// revert): the canvas was reconfigured on the live connection. After a
    /// pick (when no canvas is up yet), wait for the picked window's first
    /// real frame so no stale Lock Screen frame flashes; otherwise rebuild its
    /// present surfaces to the new grid in place — no reconnect, no window
    /// recreation.
    private func handleGeometryChanged(_ width: Int, _ height: Int) {
        guard let grid = controller?.configuredGrid() else { return }
        note("geometry \(width)×\(height)")
        if canvasWindow == nil {
            if let action = singleWindowFlow.receivedGeometryChanged(canvasOpen: false) {
                applySingleWindowActions([action])
            }
        } else {
            shownGrid = grid
            rebuildCanvasContent(grid: grid)
        }
    }

    /// If the shared window's native size is larger than the viewer's screen,
    /// ask the host to resize the real window down to fit (preserving
    /// aspect). The host resizes + re-HELLOs, and the content settles crisp at
    /// native pixels instead of pan-scrolling or minifying. Sent once per open;
    /// a window that already fits is left at native (crispest).
    private func maybeRequestHostFit(grid: TileGrid) {
        guard let visible = NSScreen.main?.visibleFrame.size else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let naturalW = CGFloat(grid.width) / scale
        let naturalH = CGFloat(grid.height) / scale
        let maxW = visible.width * 0.9, maxH = visible.height * 0.9
        guard naturalW > maxW || naturalH > maxH else { return } // already fits → keep native
        let fit = min(maxW / naturalW, maxH / naturalH)
        let tw = Int((naturalW * fit).rounded())
        let th = Int((naturalH * fit).rounded())
        note("fitting window to screen (\(tw)×\(th))…")
        controller?.windowControl(action: WindowAction.resize, width: tw, height: th)
    }

    /// Reconfigure the presentation to a new grid IN PLACE, keeping the same
    /// window (and its user-chosen size) and the same CanvasView — the new-dim
    /// canvas fit-scales into it, crisp once the host's native pixels match.
    /// Swapping the contentView here would crash AppKit's window-transform
    /// animation, so we reconfigure the existing view instead.
    private func rebuildCanvasContent(grid: TileGrid) {
        let colorMode = controller?.configuredColorMode() ?? .sRGB8
        (canvasWindow?.contentView as? CanvasView)?.reconfigure(grid: grid, colorMode: colorMode)
        refitWindow(to: grid)
    }

    static let unlimitedSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

    /// The remote screen changed size mid-session (someone at the host
    /// picked another resolution, the shared display changed, auto-scale
    /// halved the capture). A fit window keeps its aspect lock on the new
    /// picture, so it stays edge to edge: left on the old one, a new shape
    /// would sit in black bars. Same shape (auto-scale, a Scale Down
    /// re-fit): the window keeps its size and the picture scales to fill
    /// it. A new shape: the window reshapes at about its current area.
    private func refitWindow(to grid: TileGrid) {
        guard let window = canvasWindow, !singleWindowMode, !virtualMode, !canvasPanMode else { return }
        let scale = window.backingScaleFactor
        let natural = NSSize(width: CGFloat(grid.width) / scale, height: CGFloat(grid.height) / scale)
        let fullScreen = window.styleMask.contains(.fullScreen)
        let current = window.contentLayoutRect.size
        let previous = (fullScreen ? windowedLimits?.aspect : window.contentAspectRatio) ?? natural
        let sameShape = previous.width > 0
            && abs((natural.width / natural.height) / (previous.width / previous.height) - 1) < 0.005
        if fullScreen {
            // Applied on leaving full screen; a full-screen reshape's
            // picture isn't the windowed one (its restore re-fits).
            guard !fullScreenReshaped else { return }
            windowedLimits = (Self.unlimitedSize, natural)
            return
        }
        window.contentAspectRatio = natural
        guard !sameShape else { return }
        let bound = window.screen?.visibleFrame.size ?? current
        let area = current.width * current.height
        let wantW = (area * natural.width / natural.height).squareRoot()
        let target = Self.aspectFitSize(natural, within: NSSize(
            width: min(bound.width - 40, wantW),
            height: min(bound.height - 40, wantW * natural.height / natural.width)),
            allowUpscale: true)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height) // keep the top-left
        isProgrammaticResize = true
        window.setFrame(frame, display: true, animate: false)
        openedCanvasSize = window.contentView?.bounds.size
        isProgrammaticResize = false
        // Reshaped programmatically for a new display aspect (e.g. Displays menu);
        // don't overwrite the user's saved size on teardown unless they resize again.
        windowSizeEditedByUser = false
    }

    /// The largest size with `natural`'s aspect that fits `bound`, never
    /// past 1:1 unless `allowUpscale`. The height follows the rounded width, so the aspect is
    /// exact to the point and no sliver of the window goes uncovered.
    static func aspectFitSize(_ natural: NSSize, within bound: NSSize, allowUpscale: Bool = false) -> NSSize {
        SessionWindowSizing.aspectFitSize(natural, within: bound, allowUpscale: allowUpscale)
    }

    /// A flaky radio should cost seconds, not a manual re-dial: tear the
    /// session down and redial with the same parameters, bounded.
    private func handleConnectionFailure() {
        guard let failed = controller else { return }
        let wasInSession = canvasWindow != nil
        // A host that hasn't approved this viewer refuses the handshake until
        // its user answers; keep redialing (outside the retry budget) while
        // both screens show the code, up to a limit.
        let awaitingApproval = failed.lastFailureAwaitsApproval && !wasInSession
        // A refused redial usually fails before the host's key is seen, so
        // without a code; while its user is still deciding, keep the code
        // shown (the same host and key, the same code). Otherwise the wait
        // turned into "Reconnecting" and gave up after the retry budget
        // instead of the approval limit.
        let code = awaitingApproval ? failed.verificationCode() : phase.approvalCode
        let presentedKey = failed.observedHostFingerprint
        let reason = failed.lastFailureReason
        configurePoll?.invalidate()
        configurePoll = nil
        stopPicturePoll()
        windowPicker?.close()
        windowPicker = nil
        // A full-display session keeps its window through the reconnect; a
        // shared window's session reopens once the window is picked again.
        // (A redial that fails again leaves a held window held.)
        let keepWindow = (wasInSession && !singleWindowMode && !singleWindowFlow.userChoseSingleWindow)
            || pausedWindow != nil
        singleWindowFlow.connectionLost()
        canvasNotice = nil
        if keepWindow { pauseCanvasWindow() } else { teardownCanvasWindow() }
        failed.stop()
        controller = nil
        // A first dial that never reached a session may be the host refusing
        // a key it hasn't approved — under TLS 1.3 that can look like any
        // dropped connection from here. Ask it (once per Connect) how new
        // viewers get in: a sign-in with its Mac's account, its user's
        // approval, or not at all. Only with the connect window to ask in.
        if !wasInSession, !askedHowToJoin, phase == .connecting, isConnectOwner {
            askedHowToJoin = true
            askHowToJoin(code: code, presentedKey: presentedKey, reason: reason)
            return
        }
        continueAfterFailure(code: code, wasInSession: wasInSession, reason: reason)
    }

    /// Redial (or give up) after a failed dial or a lost session. `code`:
    /// the host's user is deciding whether to approve this viewer.
    private func continueAfterFailure(code: String?, wasInSession: Bool, reason: String) {
        if let code {
            let started = approvalWaitStarted ?? Date()
            approvalWaitStarted = started
            if Date().timeIntervalSince(started) > Self.approvalWaitLimit {
                log("gave_up", "reason=approval_timeout")
                endSession(reporting: .init(kind: .problem,
                                            text: "“\(sessionName)” didn’t approve this viewer. Connect again, "
                                               + "then click Allow on the host."))
                return
            }
            reconnect.reset()
            phase = .awaitingApproval(code: code)
        }
        guard let attempt = reconnect.nextAttempt() else {
            log("gave_up", "attempts=\(ReconnectPolicy.maxAttempts)")
            endSession(reporting: .init(kind: .problem,
                                        text: model.nearby.isBlocked
                                           ? "Couldn’t reach “\(sessionName)”. Glass Act Viewer isn’t allowed on the local "
                                               + "network — turn on Local Network for it in Privacy & Security."
                                           : "Couldn’t reach “\(sessionName)”. Check that Glass Act Host is running "
                                               + "there and that both Macs are on the same network.",
                                        detail: reason.isEmpty ? nil : reason))
            return
        }
        note("reconnecting (attempt \(attempt)/\(ReconnectPolicy.maxAttempts))…")
        log("reconnect", "attempt=\(attempt) of=\(ReconnectPolicy.maxAttempts)")
        if code == nil, wasInSession || phase != .connecting {
            phase = .reconnecting(attempt: attempt)
        } else if code == nil, trustingOnFirstUse, isConnectOwner {
            // A host that hasn't approved this viewer can also just hold the
            // handshake while its user decides.
            model.connectHint = "If this is your first time connecting, “\(sessionName)” may be asking "
                + "its user to allow this viewer."
        }
        if pausedWindow != nil {
            // Its own window says so; the connect window stays free for other hosts.
            showReconnectingNotice(attempt: attempt)
        } else {
            // The connect window shows the redial, unless another dial has
            // it: then this one redials quietly.
            showConnectWindowIfOwner()
        }
        let redial = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.dial() }
        }
        pendingRedial = redial
        DispatchQueue.main.asyncAfter(deadline: .now() + ReconnectPolicy.delaySeconds, execute: redial)
    }

    // MARK: - Signing in to a host (§3.9)

    /// Ask the host how new viewers get in: sign in (show the form), ask its
    /// user (the code), or not at all. No answer (unreachable, or a host
    /// without sign-in) carries on with the usual redial.
    private func askHowToJoin(code: String?, presentedKey: String?, reason: String) {
        let generation = signInGeneration
        // Pin what this dial pinned; on a first connection, the key the host
        // just presented — so the form talks to the same machine.
        let pin = dialPin.isEmpty ? (presentedKey ?? "") : dialPin
        note("asking how new viewers join…")
        SignInClient.send(SignInRequest(op: .query, device: ViewerSession.computerName),
                          host: target.host, port: target.port, pinnedFingerprint: pin,
                          identity: app.viewerIdentity, timeout: 5) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.controller == nil, !self.ended
                    else { return }
                    self.handleHowToJoin(outcome, code: code, pin: pin, reason: reason)
                }
            }
        }
    }

    private func handleHowToJoin(_ outcome: SignInClient.Outcome, code: String?, pin: String, reason: String) {
        note("join: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .signInAvailable? where isConnectOwner:
            model.signInHostKey = trustingOnFirstUse ? (outcome.hostFingerprint ?? pin) : nil
            if model.signInUser.isEmpty { model.signInUser = NSUserName() }
            pendingSignInSecret?.wipe()
            pendingSignInSecret = nil
            model.signInPassword = ""
            model.signInSaveUnlockPassword = false
            model.signInError = nil
            phase = .signingIn
            app.showConnectWindow()
        case .approved?: // this key is approved: the failure was something else
            continueAfterFailure(code: nil, wasInSession: false, reason: reason)
        case .closed?:
            hostIsClosed()
        case .askOnHost?: // its user decides; both screens show the code
            let hostKey = outcome.hostFingerprint ?? (pin.isEmpty ? nil : pin)
            let askCode = code ?? hostKey.map {
                QUICIdentity.verificationCode(hostFingerprint: $0, viewerFingerprint: app.viewerFingerprint)
            }
            continueAfterFailure(code: askCode, wasInSession: false, reason: reason)
        default: // no answer: unreachable, or a host without sign-in
            continueAfterFailure(code: code, wasInSession: false, reason: reason)
        }
    }

    /// The connect window's Sign In button (this session owns it).
    func signIn() {
        guard isConnectOwner, model.canSignIn else { return }
        let generation = signInGeneration
        let pin = dialPin.isEmpty ? (model.signInHostKey ?? "") : dialPin
        let password = model.signInPassword
        let request = SignInRequest(op: .signIn, user: model.signInUser.trimmingCharacters(in: .whitespaces),
                                    password: password, device: ViewerSession.computerName)
        pendingSignInSecret?.wipe()
        if model.signInSaveUnlockPassword, case let .success(secret) = HostUnlockCredentials.secretBytes(fromPassword: password) {
            pendingSignInSecret = secret
        } else {
            pendingSignInSecret = nil
        }
        model.signInPassword = ""
        model.signInBusy = true
        model.signInError = nil
        note("signing in…")
        SignInClient.send(request, host: target.host, port: target.port, pinnedFingerprint: pin,
                          identity: app.viewerIdentity) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.phase == .signingIn else { return }
                    self.handleSignIn(outcome, pin: pin)
                }
            }
        }
    }

    private func handleSignIn(_ outcome: SignInClient.Outcome, pin: String) {
        let signInSecret = pendingSignInSecret
        pendingSignInSecret = nil
        defer { signInSecret?.wipe() }
        model.signInBusy = false
        note("sign in: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .approved?:
            // The key the password went to is this host's: remember it now
            // (a first connection would otherwise wait for the session).
            let verifiedKey = outcome.hostFingerprint ?? (pin.isEmpty ? nil : pin)
            if trustingOnFirstUse, let key = outcome.hostFingerprint {
                try? app.knownHosts.remember(host: target.host, port: target.port, fingerprint: key)
                app.windowSizes.migrateAddressToFingerprint(addressKey: target.addressKey, fingerprint: key)
            }
            if let signInSecret, let verifiedKey {
                if case let .failure(err) = HostUnlockCredentials.savePassword(signInSecret, forFingerprint: verifiedKey) {
                    note("remote unlock password not saved: \(err)")
                } else {
                    note("saved remote unlock password in Keychain")
                }
            }
            model.signInSaveUnlockPassword = false
            model.signInHostKey = nil
            model.signInError = nil
            phase = .connecting
            reconnect.reset()
            dial()
        case .wrongCredentials?:
            model.signInError = "The name or password is incorrect."
        case .tooManyAttempts?:
            let minutes = max(1, (Int(outcome.response?.retryAfterSeconds ?? 60) + 59) / 60)
            model.signInError = minutes == 1 ? "Too many attempts. Try again in a minute."
                                             : "Too many attempts. Try again in \(minutes) minutes."
        case .closed?:
            hostIsClosed()
        case .askOnHost?:
            // Its user changed the setting meanwhile: dial, and they'll be asked.
            phase = .connecting
            dial()
        default:
            model.signInError = "Couldn’t reach “\(sessionName)”. Check that it’s still on the network and try again."
        }
    }

    private func hostIsClosed() {
        endSession(reporting: .init(kind: .problem,
                                    text: "“\(sessionName)” isn’t accepting new viewers. On that Mac, choose who can "
                                       + "connect in Glass Act Host › Options › New Viewers."))
    }

    /// Drop the presentation window and everything scoped to it (otherwise
    /// the title timer and occlusion observer would pile up across
    /// reconnects and keep polling the old session).
    private func teardownCanvasWindow() {
        saveWindowSizeOnTeardown()
        activeWindowMode = nil
        windowSizeEditedByUser = false
        openedCanvasSize = nil
        virtualResizeWork?.cancel()
        virtualResizeWork = nil
        scaleRefitWork?.cancel()
        scaleRefitWork = nil
        fullScreenReshaped = false
        titleTimer?.invalidate()
        titleTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        dismissUnlockSheet()
        let hadWindow = hasWindow
        for window in [canvasWindow, pausedWindow].compactMap({ $0 }) {
            (window.contentView as? CanvasView)?.stopPresenting()
            window.delegate = nil
            window.orderOut(nil)
        }
        canvasWindow = nil
        pausedWindow = nil
        displaysMenu.attach(to: nil)
        if hadWindow { app.updateSystemShortcutCapture() }
    }

    /// The connection dropped mid-session: hold the window open on its last
    /// picture while redialing, instead of closing it (and reopening it
    /// somewhere else). The next connection presents into it.
    private func pauseCanvasWindow() {
        guard let window = canvasWindow else { return } // already held
        virtualResizeWork?.cancel()
        virtualResizeWork = nil
        scaleRefitWork?.cancel()
        scaleRefitWork = nil
        fullScreenReshaped = false // the next connection asks for the session's own shape
        titleTimer?.invalidate()
        titleTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        dismissUnlockSheet()
        if let canvas = window.contentView as? CanvasView {
            canvas.stopPresenting()
            canvas.isInputEnabled = false
        }
        canvasWindow = nil
        pausedWindow = window
        displaysMenu.attach(to: nil)
        log("window_held", "reason=reconnect")
        showReconnectingNotice(attempt: nil)
        app.updateSystemShortcutCapture()
    }

    private func showReconnectingNotice(attempt: Int?) {
        guard let window = pausedWindow else { return }
        let notice = CanvasNotice(
            text: "Reconnecting to “\(sessionName)”…",
            detail: attempt.map { "Attempt \($0) of \(ReconnectPolicy.maxAttempts)" },
            placement: .center,
            actions: [CanvasNoticeAction(title: "Disconnect", symbolName: nil, isPrimary: false,
                                         handler: { [weak self] in self?.disconnect() })])
        (window.contentView as? CanvasView)?.showNotice(notice)
        window.subtitle = "Reconnecting…"
    }

    // MARK: - Agents (Settings › Agents)

    /// Give this session's controller an agent driver while agents are
    /// allowed (a new dial gets a new one); take it away when they aren't.
    func updateAgentDriver(allowed: Bool) {
        if let controller {
            if allowed, controller.agentDriver == nil {
                agentActiveChanged(false) // a new session starts with no agent driving
                let driver = AgentDriver(session: controller.session, label: "agent")
                let host = sessionName
                driver.statusExtras = { ["host": host, "via": "Glass Act Viewer"] }
                driver.onActiveChanged = { [weak self] active in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.agentActiveChanged(active) } }
                }
                controller.agentDriver = driver
            } else if !allowed, let driver = controller.agentDriver {
                driver.endAgentSession()
                controller.agentDriver = nil
            }
        }
        if !allowed || controller == nil { agentActiveChanged(false) }
    }

    func agentActiveChanged(_ active: Bool) {
        guard agentActive != active else { return }
        agentActive = active
        note(active ? "an agent is using this session" : "the agent stopped")
        if let window = canvasWindow {
            let current = window.subtitle
            window.subtitle = active ? "Agent active · " + current : current.replacingOccurrences(of: "Agent active · ", with: "")
        }
        app.agentActivityChanged()
    }

    // MARK: - Audio (View › Audio) and system shortcuts, per host

    /// The channel layout playing now, else the one this session asked for.
    var currentAudioLayout: AudioChannelLayout {
        if let telemetry = controller?.audioTelemetry() {
            switch telemetry.channels {
            case 8: return .surround71
            case 6: return .surround51
            default: return .stereo
            }
        }
        return AudioChannelLayout(rawValue: target.activeSettings.audioChannelLayout) ?? .stereo
    }

    var audioBitratePreset: AudioBitratePreset {
        AudioBitratePreset(rawValue: target.activeSettings.audioBitratePreset) ?? .balanced
    }

    var audioFrameDuration: AudioFrameDuration {
        AudioFrameDuration(rawValue: target.activeSettings.audioFrameDuration) ?? .ms10
    }

    var sendsSystemShortcuts: Bool { target.activeSettings.sendSystemShortcuts }

    /// Change this host's connection settings, remembered for it, and apply
    /// live audio changes.
    func updateSettings(_ change: (inout ConnectionSettings) -> Void) {
        change(&target.activeSettings)
        if let hostID = target.activeHostID {
            app.savedHosts.updateSettings(id: hostID, change)
        }
    }

    func applyLiveAudioConfig() {
        guard let controller else { return }
        let preset = audioMuted ? .low : audioBitratePreset
        let layout = currentAudioLayout
        let bps: UInt32 = preset == .balanced ? 0 : preset.bitrateBPS(for: layout)
        controller.sendAudioConfig(AudioConfig(bitrateBPS: bps, frameDuration: audioFrameDuration, fecMode: .automatic))
    }

    /// Ready for a captured system shortcut: its canvas has the keyboard.
    var acceptsSystemShortcuts: Bool {
        guard sendsSystemShortcuts,
              controller != nil,
              let window = canvasWindow,
              window.isKeyWindow,
              window.attachedSheet == nil,
              let canvas = window.contentView as? CanvasView,
              window.firstResponder === canvas
        else { return false }
        return true
    }

    // MARK: - Host notices and Remote Unlock (§4.10)

    private func syncSingleWindowControllerFlag() {
        controller?.singleWindow = singleWindowFlow.sharingSingleWindow || singleWindowFlow.awaitingUnlockForPicker
    }

    private func updateCanvasNotice(singleWindowBanner: SingleWindowFlow.CanvasBanner? = nil) {
        let banner = singleWindowBanner ?? singleWindowFlow.banner
        switch banner {
        case .sessionOffScreen?:
            canvasNotice = CanvasNotice(
                text: "This Mac switched to another user, so its screen can't be shared right now. "
                    + "Switch back at the Mac, or use Screen Sharing to reach its login window.",
                placement: .center)
        default:
            if unlockModel.state.canShowUnlockBanner {
                unlockModel.hostName = sessionName
                unlockModel.hostFingerprint = activeHostFingerprint
                unlockModel.refreshSavedStatus()
                let title = banner == .unlockToChooseWindow
                    ? "This Mac is locked — unlock it to choose a window."
                    : "This Mac is locked."
                let detail = unlockSheetWindow == nil ? unlockModel.state.feedback?.text : nil
                let detailIsError = unlockModel.state.feedback?.isError ?? false
                var actions: [CanvasNoticeAction] = []
                if unlockModel.isBusy {
                    actions.append(CanvasNoticeAction(
                        title: unlockModel.isAuthenticatingBiometry ? "Authenticating…" : "Unlocking…",
                        symbolName: nil, isPrimary: true, isEnabled: false, handler: {}
                    ))
                } else if unlockModel.hasSavedPassword {
                    actions.append(CanvasNoticeAction(
                        title: "Unlock with \(unlockModel.biometry.label)",
                        symbolName: unlockModel.biometry.symbolName,
                        isPrimary: true,
                        handler: { [weak self] in self?.unlockWithSavedPassword() }
                    ))
                    actions.append(CanvasNoticeAction(
                        title: "Password…",
                        symbolName: nil,
                        isPrimary: false,
                        handler: { [weak self] in self?.presentUnlockSheet() }
                    ))
                } else {
                    actions.append(CanvasNoticeAction(
                        title: "Unlock…",
                        symbolName: "lock.open.fill",
                        isPrimary: true,
                        handler: { [weak self] in self?.presentUnlockSheet() }
                    ))
                }
                canvasNotice = CanvasNotice(
                    text: title,
                    detail: detail,
                    detailIsError: detailIsError,
                    placement: .topBanner,
                    actions: actions
                )
            } else if banner == .unlockToChooseWindow {
                canvasNotice = CanvasNotice(
                    text: "This Mac is locked — unlock it to choose a window.",
                    placement: .topBanner)
            } else {
                canvasNotice = nil
            }
        }
        (canvasWindow?.contentView as? CanvasView)?.showNotice(canvasNotice)
    }

    private func wireUnlockModel() {
        unlockModel.onSubmitPassword = { [weak self] password, save in
            self?.submitTypedUnlockPassword(password, saveInKeychain: save)
        }
        unlockModel.onUnlockWithSaved = { [weak self] in
            self?.unlockWithSavedPassword()
        }
        unlockModel.onRemoveSaved = { [weak self] in
            guard let self else { return }
            HostUnlockCredentials.deletePassword(forFingerprint: self.unlockModel.hostFingerprint)
            self.unlockModel.refreshSavedStatus()
            self.updateCanvasNotice()
        }
        unlockModel.onCancel = { [weak self] in
            self?.dismissUnlockSheet()
        }
    }

    private func resetRemoteUnlockForNewDial() {
        dismissUnlockSheet()
        clearPendingUnlockSave()
        unlockSendTimeoutWork?.cancel()
        unlockSendTimeoutWork = nil
        unlockModel.reset()
    }

    private func clearPendingUnlockSave() {
        pendingUnlockSaveTimer?.invalidate()
        pendingUnlockSaveTimer = nil
        pendingUnlockSaveSecret?.wipe()
        pendingUnlockSaveSecret = nil
        pendingUnlockSaveFingerprint = nil
    }

    private func presentUnlockSheet() {
        guard let window = canvasWindow, unlockSheetWindow == nil, unlockModel.state.canShowUnlockBanner else { return }
        controller?.releaseHeldInput()
        unlockModel.hostName = sessionName
        unlockModel.hostFingerprint = activeHostFingerprint
        unlockModel.passwordInput = ""
        unlockModel.saveInKeychain = false
        unlockModel.refreshSavedStatus()
        let hosting = NSHostingController(rootView: UnlockSheetView(model: unlockModel))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.isReleasedWhenClosed = false
        unlockSheetWindow = sheet
        updateCanvasNotice()
        window.beginSheet(sheet) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.unlockSheetWindow = nil
                self.unlockModel.passwordInput = ""
                self.updateCanvasNotice()
            }
        }
    }

    private func dismissUnlockSheet() {
        guard let sheet = unlockSheetWindow else { return }
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.orderOut(nil)
        }
        unlockSheetWindow = nil
        unlockModel.passwordInput = ""
    }

    private func submitTypedUnlockPassword(_ password: String, saveInKeychain: Bool) {
        guard let controller else { return }
        switch HostUnlockCredentials.secretBytes(fromPassword: password) {
        case let .failure(err):
            unlockModel.state.showError(err.userMessage)
            updateCanvasNotice()
        case let .success(sendSecret):
            clearPendingUnlockSave()
            if saveInKeychain, let fp = HostUnlockCredentials.accountKey(forFingerprint: activeHostFingerprint) {
                let saveCopy = sendSecret.withUnsafeBytes { SecretBytes(copying: $0) }
                pendingUnlockSaveSecret = saveCopy
                pendingUnlockSaveFingerprint = fp
            }
            sendUnlockSecret(sendSecret, via: controller)
        }
    }

    private func unlockWithSavedPassword() {
        guard let controller, !unlockModel.isBusy else { return }
        let fp = activeHostFingerprint
        guard let normalized = HostUnlockCredentials.accountKey(forFingerprint: fp) else {
            unlockModel.state.showError(HostUnlockCredentials.Failure.invalidHostKey.userMessage ?? "Host key unavailable.")
            updateCanvasNotice()
            return
        }
        controller.releaseHeldInput()
        unlockModel.isAuthenticatingBiometry = true
        unlockModel.state.clearFeedback()
        updateCanvasNotice()
        let name = sessionName.isEmpty ? "your Mac" : sessionName
        HostUnlockCredentials.loadPassword(forFingerprint: normalized, reason: "Unlock “\(name)”") { [weak self, weak controller] result in
            guard let self else { return }
            self.unlockModel.isAuthenticatingBiometry = false
            guard let controller, self.controller === controller else {
                if case let .success(secret) = result { secret.wipe() }
                return
            }
            switch result {
            case let .success(secret):
                guard self.unlockModel.state.canShowUnlockBanner else {
                    secret.wipe()
                    return
                }
                self.clearPendingUnlockSave()
                self.sendUnlockSecret(secret, via: controller)
            case .failure(.cancelled):
                self.updateCanvasNotice()
            case let .failure(err):
                if err == .notFound { self.unlockModel.refreshSavedStatus() }
                if let msg = err.userMessage {
                    self.unlockModel.state.showError(msg)
                }
                self.updateCanvasNotice()
            }
        }
    }

    private func sendUnlockSecret(_ secret: SecretBytes, via controller: ViewerController) {
        unlockModel.state.beginSend()
        updateCanvasNotice()
        controller.sendUnlockPassword(secret)
        unlockSendTimeoutWork?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clearPendingUnlockSave()
                self.unlockModel.state.sendTimedOut()
                self.updateCanvasNotice()
            }
        }
        unlockSendTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    private func handleUnlockState(_ state: UInt8) {
        let outcome = unlockModel.state.receivedUnlockState(state)
        switch outcome {
        case .available:
            note("remote unlock is available for this session")
            unlockModel.hostFingerprint = activeHostFingerprint
            unlockModel.refreshSavedStatus()
        case .typed:
            unlockSendTimeoutWork?.cancel()
            unlockSendTimeoutWork = nil
            note("remote unlock password typed on host")
            if pendingUnlockSaveSecret != nil {
                pendingUnlockSaveTimer?.invalidate()
                pendingUnlockSaveTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.clearPendingUnlockSave() }
                }
            }
        case .notLocked:
            unlockSendTimeoutWork?.cancel()
            unlockSendTimeoutWork = nil
            clearPendingUnlockSave()
            dismissUnlockSheet()
        case .failed:
            unlockSendTimeoutWork?.cancel()
            unlockSendTimeoutWork = nil
            clearPendingUnlockSave()
            note("remote unlock refused or not ready on host")
        case .ignored:
            return
        }
        updateCanvasNotice()
    }

    private func applySingleWindowActions(_ actions: [SingleWindowFlow.Action]) {
        syncSingleWindowControllerFlag()
        for action in actions {
            switch action {
            case let .updateBanner(banner):
                updateCanvasNotice(singleWindowBanner: banner)
            case .closeWindowPicker:
                windowPicker?.close()
                windowPicker = nil
            case let .requestWindowList(closeTemporaryCanvas):
                stopPicturePoll()
                // The phase first: the connect window is only taken for a dial in progress.
                phase = .choosingWindow
                if closeTemporaryCanvas {
                    teardownCanvasWindow()
                    controller?.windowVisibilityChanged(visible: true)
                    showConnectWindowIfOwner()
                }
                note("loading window list…")
                controller?.requestWindowList()
            case let .presentFullDisplay(closeExistingCanvas):
                if closeExistingCanvas {
                    stopPicturePoll()
                    teardownCanvasWindow()
                    controller?.windowVisibilityChanged(visible: true)
                    phase = .loadingPicture
                    showConnectWindowIfOwner()
                }
                presentOnFirstPicture(sharedWindow: false)
            case .presentPickedWindow:
                presentOnFirstPicture(sharedWindow: true)
            }
        }
    }

    private func hostNoticeChanged(_ code: UInt8) {
        let previous = singleWindowFlow.hostNotice
        switch code {
        case HostNotice.sessionOffScreen:
            if previous != code { note("the host's session went off the screen (another user)") }
        case HostNotice.screenLocked:
            if previous != code { note("the host's screen is locked") }
        case HostNotice.none:
            if previous == HostNotice.sessionOffScreen {
                note("the host's session is back on the screen")
            } else if previous == HostNotice.screenLocked {
                note("the host's screen unlocked")
            }
        default:
            return // a newer host's notice this viewer doesn't know
        }
        let unlocked = unlockModel.state.receivedHostNotice(code)
        displaysMenu.setHostScreenLocked(code == HostNotice.screenLocked)
        if unlocked {
            unlockSendTimeoutWork?.cancel()
            unlockSendTimeoutWork = nil
            if let secret = pendingUnlockSaveSecret, let fp = pendingUnlockSaveFingerprint {
                if case let .failure(err) = HostUnlockCredentials.savePassword(secret, forFingerprint: fp) {
                    note("remote unlock password not saved: \(err)")
                } else {
                    note("saved remote unlock password in Keychain after confirmed unlock")
                }
            }
            clearPendingUnlockSave()
            dismissUnlockSheet()
            unlockModel.refreshSavedStatus()
        } else if code == HostNotice.sessionOffScreen {
            clearPendingUnlockSave()
            dismissUnlockSheet()
        }
        let actions = singleWindowFlow.receivedHostNotice(code, canvasOpen: canvasWindow != nil)
        applySingleWindowActions(actions)
        updateCanvasNotice()
    }

    // MARK: - The session window

    private func openCanvasWindow(grid: TileGrid, sharedWindow: Bool = false) {
        guard let controller else { return }
        // A temporary full-display Lock Screen while waiting to pick a window.
        let temporaryLockDisplay = !sharedWindow && singleWindowFlow.userChoseSingleWindow
        // A window held open through a reconnect takes the new picture, in
        // place: same spot, same size, still full screen if it was.
        let held: NSWindow? = (!sharedWindow && !temporaryLockDisplay) ? pausedWindow : nil
        // The Mac turned out to be one already open under another address
        // (its key matched once the handshake showed it): keep the session
        // that was there first.
        if held == nil, canvasWindow == nil, let other = app.openDuplicate(of: self) {
            log("duplicate_session", "of=\(other.id)")
            endSession(reporting: .init(kind: .info,
                                        text: "“\(other.sessionName)” is already open in another window."))
            other.bringToFront()
            return
        }
        if held == nil { teardownCanvasWindow() } // never stack a second window's timers/observers
        reconnect.sessionEstablished() // a configured session resets the retry budget
        note("HELLO applied — canvas \(grid.width)×\(grid.height), presenting"
             + (sharedWindow ? " (single window)" : "") + (held != nil ? " (same window)" : ""))
        let screen = held?.screen ?? NSScreen.main ?? app.connectWindow?.screen ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2
        let natural = NSSize(width: CGFloat(grid.width) / scale, height: CGFloat(grid.height) / scale)
        // Native mode and the canvas doesn't fit this screen at 1:1 → pan
        // viewport (1:1, edge-scroll). Otherwise fit-scale the whole canvas:
        // only Native promises every pixel at full size, and any other mode's
        // picture that turns out a little too big (the menu bar and Dock
        // aren't part of a display mode) should shrink, not scroll.
        let visible = screen?.visibleFrame.size ?? natural
        let screenMax = screen.map(Self.largestWindowContentSize(on:))
        // Windowed mode always fit-scales into the viewer's screen — never pan
        // (pan is for a full display that exceeds the screen at 1:1). We also
        // ask the host to shrink the real window to fit (see maybeRequestHostFit),
        // so the fit-scale is transient and it settles crisp at native pixels.
        // The temporary Lock Screen also fit-scales cleanly (no pan viewport,
        // no virtual-display resize).
        var panMode = !temporaryLockDisplay && target.resolution == .native
            && (natural.width > visible.width || natural.height > visible.height)
        // Virtual Display: the canvas IS the window's size (1:1), never a
        // pan viewport; the window's size drives the host display's.
        virtualMode = !sharedWindow && !temporaryLockDisplay
            && target.resolution.rawValue + 1 == Int(GeometryMode.virtualDisplay)
            && controller.hostSupportsVirtualDisplay()
        lastVirtualRequest = virtualMode ? (Int(natural.width.rounded()), Int(natural.height.rounded())) : nil
        if sharedWindow || virtualMode || temporaryLockDisplay { panMode = false }
        canvasPanMode = panMode
        let sessionMode: SessionWindowMode? = (!sharedWindow && !temporaryLockDisplay)
            ? SessionWindowMode(geometryMode: UInt8(target.resolution.rawValue + 1))
            : nil
        let window: NSWindow
        let size: NSSize
        var remembered: CGSize?
        if let held {
            window = held
            pausedWindow = nil
            size = held.contentView?.bounds.size ?? held.contentLayoutRect.size
            log("presenting",
                "canvas=\(grid.width)x\(grid.height) single_window=0"
                    + " window=\(Int(size.width))x\(Int(size.height)) reused=1")
        } else {
            remembered = sessionMode.flatMap { mode in
                let saved = app.windowSizes.size(fingerprint: activeHostFingerprint,
                                                 addressKey: activeAddressKey,
                                                 mode: mode)
                if saved != nil {
                    app.windowSizes.promote(fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
                }
                return saved
            }
            size = SessionWindowSizing.initialContentSize(
                natural: natural,
                visibleFrameSize: screen?.visibleFrame.size,
                screenMax: screenMax,
                mode: sessionMode,
                virtualMode: virtualMode,
                panMode: panMode,
                remembered: remembered,
                handshakeAppliedRemembered: handshakeUsedRememberedSize
            )
            log("presenting",
                "canvas=\(grid.width)x\(grid.height) single_window=\(sharedWindow ? 1 : 0)"
                    + " window=\(Int(size.width))x\(Int(size.height)) remembered=\(remembered != nil ? 1 : 0)")
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false // ARC owns it; avoid AppKit double-release on close
            // One window per session, never merged into tabs: a tab switch
            // animates the window over the live present layer (see windowShouldZoom).
            window.tabbingMode = .disallowed
            if !sharedWindow {
                // Full screen takes over the whole screen (aspect-fit on black;
                // edge to edge with Virtual Display). Pushing the pointer to the
                // very top reveals the menu bar and window controls as usual.
                window.collectionBehavior.insert(.fullScreenPrimary)
            }
            window.delegate = self
            if sharedWindow {
                // Free resize: dragging the frame fit-scales locally, and the
                // committed size drives a host window resize (windowDidEndLiveResize
                // → WINDOW_CONTROL resize) so the host re-captures at native pixels.
                // No aspect/max lock — the host is authoritative over the real size.
                window.contentMinSize = NSSize(width: 160, height: 120)
            } else if virtualMode {
                // Free resize: the committed size becomes the host display's.
                window.contentMinSize = NSSize(width: 320, height: 200)
            } else if panMode {
                window.contentMaxSize = NSSize(width: natural.width, height: natural.height)
            } else {
                // Locked to the picture's shape, any size: a window bigger than
                // the picture upscales it (Scale Down then re-fits the host's
                // picture to the window, `scheduleScaleRefit`).
                window.contentAspectRatio = natural
            }
            window.center()
            // A second session window shouldn't land exactly on the first.
            app.cascade(window)
        }
        if sharedWindow {
            // Present the remote window as a native-feeling local window: its
            // own title, and the traffic-light buttons drive the host window
            // (green → host fullscreen, red → end session, yellow → local
            // minimize + auto-pause). We deliberately do NOT make the viewer
            // window itself fullscreen/zoom — a local window-transform
            // animation over the live present layer crashes AppKit's animation
            // machinery. The host fullscreens; our window fit-scales the result.
            window.title = selectedWindowTitle.isEmpty ? "Shared Window" : selectedWindowTitle
            window.subtitle = windowTitleName
        } else {
            window.title = windowTitleName
            window.subtitle = Self.sizeSubtitle(grid, panMode: panMode)
        }
        let colorMode = controller.configuredColorMode()
        let canvas = CanvasView(controller: controller, grid: grid, colorMode: colorMode, panMode: panMode)
        canvas.frame = NSRect(origin: .zero, size: size)
        canvas.autoresizingMask = [.width, .height]
        canvas.onFirstResponderChanged = { [weak self] in self?.app.updateSystemShortcutCapture() }
        canvas.isLocalShortcut = { [weak self] event in
            SessionShortcuts.isLocal(characters: event.charactersIgnoringModifiers,
                                     modifierFlags: event.modifierFlags.rawValue,
                                     sessionWindows: self?.app.sessionWindowCount ?? 0)
        }
        if !sharedWindow && !temporaryLockDisplay {
            canvas.onSizeSettled = { [weak self] settledSize in
                self?.handleCanvasSizeSettled(settledSize)
            }
        }
        activeWindowMode = sessionMode
        if held == nil { windowSizeEditedByUser = false }
        openedCanvasSize = size
        isProgrammaticResize = true
        window.contentView = canvas // a held window's frozen canvas (and its old controller) goes
        canvas.showNotice(canvasNotice)
        canvasWindow = window
        if held == nil { presentNewWindow(window) }
        window.makeFirstResponder(canvas) // keyboard/mouse capture
        window.acceptsMouseMovedEvents = true
        canvas.startPresenting()
        app.updateSystemShortcutCapture()
        openedCanvasSize = canvas.bounds.size
        isProgrammaticResize = false
        if held != nil {
            // The host may come back another shape (a display changed meanwhile);
            // the window follows it as it would mid-session, and a full-screen
            // window takes the screen's shape again.
            refitWindow(to: grid)
            if virtualMode {
                scheduleVirtualDisplayResize()
            } else if !panMode && target.resolution == .scaleToFit {
                scheduleScaleRefit()
            }
            if window.styleMask.contains(.fullScreen) { reshapeHostForFullScreen(window) }
        } else if !handshakeUsedRememberedSize, remembered != nil {
            if virtualMode {
                let wanted = (Int(size.width.rounded()), Int(size.height.rounded()))
                if lastVirtualRequest.map({ $0 != wanted }) ?? true {
                    scheduleVirtualDisplayResize()
                }
            } else if !virtualMode && !panMode && target.resolution == .scaleToFit {
                scheduleScaleRefit()
            }
        }
        displaysMenu.attach(to: window)
        displaysMenu.update(controller.displayPicker)
        // Our own attempt is in its window: the connect window goes.
        let hideConnectWindow = isConnectOwner
        phase = .inSession
        let saved = model.noteConnected(&target,
                                        fingerprint: activeHostFingerprint,
                                        hostSupportsAV1: controller.hostSupportsAV1(),
                                        hostSupports10Bit: controller.hostSupports10Bit(),
                                        hostSupportsHDR: controller.hostSupportsHDR(),
                                        hostSupportsSurround51: controller.hostSupportsSurround51(),
                                        hostSupportsSurround71: controller.hostSupportsSurround71())
        if let saved {
            sessionName = saved.name
            if !sharedWindow { window.title = windowTitleName }
        }
        displaysMenu.setHostScreenLocked(unlockModel.state.isHostScreenLocked)
        updateCanvasNotice()
        scheduleInitialThumbnailCapture()
        // Content pauses while the window can't be seen (minimized, hidden,
        // fully covered).
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window,
            queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                self?.controller?.windowVisibilityChanged(
                    visible: window.occlusionState.contains(.visible))
            }
        }
        controller.windowVisibilityChanged(visible: window.occlusionState.contains(.visible))
        if hideConnectWindow { app.connectWindow?.orderOut(nil) }
        app.sessionDidOpenWindow(self)
        // Live subtitle: bandwidth (+ codec) for every session; g2g appended
        // on full-display sessions. The title stays the host's (or the shared
        // window's) name.
        shownGrid = grid
        titleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSubtitle(grid: self?.shownGrid ?? grid, sharedWindow: sharedWindow) }
        }
    }

    /// A new session window comes forward and takes the keyboard, unless
    /// the person is working in another session's window: then it opens
    /// just behind that one, and the keyboard stays where it is.
    private func presentNewWindow(_ window: NSWindow) {
        let key = NSApp.keyWindow.map { $0.sheetParent ?? $0 }
        if let key, app.sessions.contains(where: { $0 !== self && $0.anyWindow === key }) {
            window.order(.below, relativeTo: key.windowNumber)
            note("opened behind the session window in use")
        } else {
            window.makeKeyAndOrderFront(nil) // → windowDidBecomeKey: the focus moves here
        }
    }

    /// The picture's size, and the host display's beside it where they differ (HOST_DISPLAY: Scale
    /// Down, a halved capture): "5120 × 2880 shown at 2896 × 1628".
    private static func sizeText(_ grid: TileGrid, hostDisplay: (width: Int, height: Int)?) -> String {
        guard let d = hostDisplay, d.width != grid.width || d.height != grid.height else { return "\(grid.width) × \(grid.height)" }
        return "\(d.width) × \(d.height) shown at \(grid.width) × \(grid.height)"
    }

    private static func sizeSubtitle(_ grid: TileGrid, panMode: Bool) -> String {
        "\(grid.width) × \(grid.height)" + (panMode ? " · move to an edge to pan" : "")
    }

    private func refreshSubtitle(grid: TileGrid, sharedWindow: Bool) {
        guard let window = canvasWindow else { return }
        let base = (agentActive ? "Agent active · " : "") + (sharedWindow ? windowTitleName : Self.sizeText(grid, hostDisplay: controller?.hostDisplaySize))
        let g2g = sharedWindow ? nil : controller?.glassToGlassMedianMS().map { String(format: "%.0f ms latency", $0) }
        controller?.bandwidthSummary { [weak window] bw in
            window?.subtitle = ([base] + [bw, g2g].compactMap { $0 }).joined(separator: " · ")
        }
    }

    // MARK: - Window-chrome control (single-window sessions)

    /// Green → drive the HOST window fullscreen and REFUSE the local zoom
    /// (return false). The host reconfigures in-session and re-HELLOs at
    /// fullscreen dims, which fit-scale crisp into our window — no local
    /// window-transform animation (that path crashes AppKit).
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        guard window == canvasWindow, selectedWindowID != 0 else { return true }
        controller?.windowControl(action: WindowAction.fullscreen)
        note("full-screen requested on host…")
        return false
    }

    // MARK: - Full screen (full-display sessions)

    /// The full-screen transition animates the window; presenting into it
    /// mid-animation crashes AppKit (see windowShouldZoom), so presents
    /// pause across the transition. The windowed size limits (≤ 1:1, canvas
    /// aspect) are lifted while full screen — the canvas aspect-fits on
    /// black.
    private var windowedLimits: (max: NSSize, aspect: NSSize)?

    /// Full screen means "I'm using the other Mac": a pointer sweep into a
    /// corner is aimed at the remote screen, so this Mac's hot corners stay
    /// quiet (macOS 27; full screen's auto-hidden Dock satisfies its
    /// precondition).
    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = [])
        -> NSApplication.PresentationOptions {
        guard window === anyWindow else { return proposedOptions }
        var options = proposedOptions
        // Hot corners stay live in full screen before macOS 27, which has no option for them.
        if #available(macOS 27, *) { options.formUnion(.disableScreenCornerInteractions) }
        // AppKit raises on hideDock + autoHideDock together; add one only if neither is set.
        if options.isDisjoint(with: [.hideDock, .autoHideDock]) { options.insert(.autoHideDock) }
        return options
    }

    /// Zoom (the green button's option-click, a title-bar double-click)
    /// fills the screen, which can ignore the aspect lock: keep it.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        guard window === anyWindow, window.contentAspectRatio.width > 0,
              !virtualMode, !canvasPanMode, !singleWindowMode else { return newFrame }
        let room = window.contentRect(forFrameRect: newFrame).size
        let content = Self.aspectFitSize(window.contentAspectRatio, within: NSSize(
            width: min(room.width, window.contentMaxSize.width), height: min(room.height, window.contentMaxSize.height)))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: newFrame.midX - frame.width / 2, y: newFrame.maxY - frame.height)
        return frame
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        inFullScreenTransition = true
        (window.contentView as? CanvasView)?.stopPresenting()
        windowedLimits = (window.contentMaxSize, window.contentAspectRatio)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        window.resizeIncrements = NSSize(width: 1, height: 1) // clears the aspect lock
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        inFullScreenTransition = false
        // Held through a reconnect: the next connection asks for this shape.
        guard window === canvasWindow else { return }
        (window.contentView as? CanvasView)?.startPresenting()
        log("full_screen", "on=1 size=\(Int(window.frame.width))x\(Int(window.frame.height))")
        scheduleVirtualDisplayResize()
        reshapeHostForFullScreen(window)
        // Scale Down re-fits to the full-screen window (unless the host took the screen's shape)
        if target.resolution == .scaleToFit, !fullScreenReshaped { scheduleScaleRefit() }
    }

    /// Full screen with a picture of another shape: ask the host to take
    /// this screen's shape, so it fills the screen edge to edge. A virtual
    /// display of the screen's size when the host can make one, else Client
    /// Resolution. Not Native ("every pixel at full size"), Fit to Window
    /// (it already follows the window) or a single shared window.
    private func reshapeHostForFullScreen(_ window: NSWindow) {
        guard target.activeSettings.fullScreenReshapesHost, !virtualMode, !singleWindowMode,
              !singleWindowFlow.userChoseSingleWindow, !canvasPanMode,
              target.resolution != .native, let controller, let screen = window.screen,
              let grid = controller.configuredGrid() else { return }
        let screenSize = screen.frame.size
        let pictureAspect = CGFloat(grid.width) / CGFloat(grid.height)
        let screenAspect = screenSize.width / screenSize.height
        guard abs(pictureAspect / screenAspect - 1) > 0.005 else { return } // already its shape
        let mode = controller.hostSupportsVirtualDisplay() ? GeometryMode.virtualDisplay : GeometryMode.clientResolution
        let scale = Int(screen.backingScaleFactor)
        fullScreenReshaped = true
        log("full_screen_reshape", "on=1 mode=\(mode) size=\(Int(screenSize.width))x\(Int(screenSize.height))")
        controller.requestResize(mode: mode, widthPoints: Int(screenSize.width),
                                 heightPoints: Int(screenSize.height), scale: scale)
    }

    /// Leaving full screen after a reshape: ask for the session's own
    /// geometry again; the window re-fits to it when it arrives.
    private func restoreHostShapeAfterFullScreen() {
        guard fullScreenReshaped else { return }
        fullScreenReshaped = false
        guard let controller, let g = requestedGeometry else { return }
        log("full_screen_reshape", "on=0 mode=\(g.mode) size=\(g.w)x\(g.h)")
        controller.requestResize(mode: g.mode, widthPoints: g.w, heightPoints: g.h, scale: g.scale)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        inFullScreenTransition = true
        (window.contentView as? CanvasView)?.stopPresenting()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        if let limits = windowedLimits {
            window.contentMaxSize = limits.max
            if limits.aspect.width > 0 { window.contentAspectRatio = limits.aspect }
            windowedLimits = nil
        }
        inFullScreenTransition = false
        guard window === canvasWindow else { return } // held through a reconnect
        (window.contentView as? CanvasView)?.startPresenting()
        log("full_screen", "on=0")
        scheduleVirtualDisplayResize()
        // (after a reshape, its restore asks for the session's own geometry; else Scale Down re-fits
        // to the window it's back in)
        let reshaped = fullScreenReshaped
        restoreHostShapeAfterFullScreen()
        if target.resolution == .scaleToFit, !reshaped { scheduleScaleRefit() }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard window === anyWindow else { return }
        inFullScreenTransition = false
        if window === canvasWindow { (window.contentView as? CanvasView)?.startPresenting() }
    }

    // MARK: - Virtual Display follows the window

    /// The session uses a host virtual display sized to this window.
    private var virtualMode = false
    /// The session window is a 1:1 pan viewport (Native on a smaller screen).
    private var canvasPanMode = false
    /// The geometry this session asked for at connect, to ask for again
    /// when a full-screen reshape ends.
    private var requestedGeometry: (mode: UInt8, w: Int, h: Int, scale: Int)?
    /// The host took this screen's shape for full screen
    /// (`ViewerSettings.fullScreenReshapesHost`).
    private var fullScreenReshaped = false
    private var scaleRefitWork: DispatchWorkItem?
    /// The last size (points) asked of the host.
    private var lastVirtualRequest: (Int, Int)?
    private var virtualResizeWork: DispatchWorkItem?
    private var inFullScreenTransition = false
    /// The display mode of the open session window whose size should be remembered
    /// (nil for single-window sessions and the temporary Lock Screen before picking).
    private var activeWindowMode: SessionWindowMode?
    /// True once a non-programmatic resize settled on the current session window, so moving
    /// to a smaller display (clamped on open) doesn't overwrite a larger saved size on close.
    private var windowSizeEditedByUser = false
    /// Guards programmatic frame changes (initial open, aspect refit on display switch) so
    /// they don't look like manual user resizes.
    private var isProgrammaticResize = false
    /// True when `dial()` already applied a remembered size to `setRequestedGeometry`.
    private var handshakeUsedRememberedSize = false
    /// Initial content size of the open canvas window (points), to ignore zero-delta live-resize ends.
    private var openedCanvasSize: CGSize?

    var activeHostFingerprint: String? {
        controller?.observedHostFingerprint ?? (dialPin.isEmpty ? nil : dialPin)
    }

    private var activeAddressKey: String? {
        guard !target.host.isEmpty, target.port > 0 else { return nil }
        return target.addressKey
    }

    private func canSaveCanvasWindowSize(_ window: NSWindow) -> Bool {
        activeWindowMode != nil
            && !singleWindowMode
            && !singleWindowFlow.userChoseSingleWindow
            && !inFullScreenTransition
            && !window.styleMask.contains(.fullScreen)
            && !window.isMiniaturized
    }

    private func handleCanvasSizeSettled(_ size: CGSize) {
        if virtualMode {
            scheduleVirtualDisplayResize()
        } else if !singleWindowMode, !singleWindowFlow.userChoseSingleWindow, !canvasPanMode,
                  target.resolution == .scaleToFit {
            scheduleScaleRefit()
        }
        guard !isProgrammaticResize else { return }
        recordWindowSizeIfEligible(size)
    }

    private func recordWindowSizeIfEligible(_ size: CGSize) {
        guard let window = canvasWindow, canSaveCanvasWindowSize(window),
              let mode = activeWindowMode else { return }
        if !windowSizeEditedByUser, let opened = openedCanvasSize,
           Int(size.width.rounded()) == Int(opened.width.rounded()),
           Int(size.height.rounded()) == Int(opened.height.rounded()) {
            return
        }
        windowSizeEditedByUser = true
        app.windowSizes.save(size, fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
    }

    private func saveWindowSizeOnTeardown() {
        guard !app.isUninstalling,
              let window = anyWindow,
              windowSizeEditedByUser || window.inLiveResize,
              canSaveCanvasWindowSize(window),
              let mode = activeWindowMode,
              let size = window.contentView?.bounds.size
        else { return }
        app.windowSizes.save(size, fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
    }

    /// Once the window's size has settled (end of a drag, full screen in or
    /// out), ask the host for a virtual display that size. Until it arrives
    /// the old picture fit-scales; then it's 1:1 again.
    private func scheduleVirtualDisplayResize() {
        guard virtualMode else { return }
        virtualResizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.requestVirtualDisplaySize() }
        }
        virtualResizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Scale Down follows the window: once a resize settles, ask the host to
    /// re-fit its picture to the window, so a bigger window gets more host
    /// pixels instead of an upscaled picture (never past the host display's
    /// own resolution). Not during a full-screen reshape, which asks for the
    /// screen's shape itself.
    private func scheduleScaleRefit() {
        scaleRefitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.requestScaleRefit() }
        }
        scaleRefitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func requestScaleRefit() {
        guard target.resolution == .scaleToFit, !fullScreenReshaped, !inFullScreenTransition,
              let window = canvasWindow, let size = window.contentView?.bounds.size,
              let screen = window.screen, let controller else { return }
        // Only when it matters (`ScaleRefit`): the window outgrew the picture
        // (it would upscale) or is clearly smaller, either way. A small
        // difference, like the window's first layout, isn't worth a capture
        // rebuild.
        guard let grid = controller.configuredGrid() else { return }
        let px = (width: Double(size.width * screen.backingScaleFactor), height: Double(size.height * screen.backingScaleFactor))
        guard ScaleRefit.shouldRefit(window: px, picture: (grid.width, grid.height)) else { return }
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let scale = Int(screen.backingScaleFactor)
        if let g = requestedGeometry, g.mode == GeometryMode.scale, g.w == w, g.h == h, g.scale == scale { return }
        requestedGeometry = (GeometryMode.scale, w, h, scale)
        log("scale_refit", "size=\(w)x\(h) scale=\(scale)")
        controller.requestResize(mode: GeometryMode.scale, widthPoints: w, heightPoints: h, scale: scale)
    }

    private func requestVirtualDisplaySize() {
        guard virtualMode, !inFullScreenTransition, let window = canvasWindow,
              let size = window.contentView?.bounds.size, let screen = window.screen else { return }
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let fullScreen = window.styleMask.contains(.fullScreen)
        if let last = lastVirtualRequest, last == (w, h) { return }
        lastVirtualRequest = (w, h)
        let scale = Int(screen.backingScaleFactor)
        let f = window.frame, v = screen.visibleFrame
        log("virtual_resize", "size=\(w)x\(h) scale=\(scale) full_screen=\(fullScreen ? 1 : 0)"
            + " window=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))"
            + " visible=\(Int(v.minX)),\(Int(v.minY)),\(Int(v.width))x\(Int(v.height))")
        controller?.requestResize(mode: GeometryMode.virtualDisplay, widthPoints: w, heightPoints: h, scale: scale)
    }

    /// Like Client Resolution's window: the largest session window that
    /// fits this screen's usable area under its title bar (a small margin
    /// all round, as the Client Resolution window has).
    static func largestWindowContentSize(on screen: NSScreen) -> NSSize {
        let vis = screen.visibleFrame
        let frame = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                       styleMask: [.titled, .closable, .miniaturizable, .resizable])
        let chromeH = frame.height - 100
        return NSSize(width: (vis.width - 20).rounded(.down), height: (vis.height - chromeH - 20).rounded(.down))
    }

    // MARK: - Window delegate (the session window)

    /// Closing the session window ends this session.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              !app.isUninstalling, window === anyWindow else { return }
        disconnect()
    }

    /// Red → tell the host to stop single-window capture (revert to display),
    /// then let the window close (which ends the session).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender == canvasWindow, selectedWindowID != 0 {
            controller?.windowControl(action: WindowAction.endSession)
        }
        return true
    }

    /// Resize-drag ended → commit the host window to the new size (points).
    /// During the drag the canvas just fit-scales locally (instant); on release
    /// the host re-captures at native pixels and re-HELLOs, and the content
    /// snaps crisp — one round-trip per drag, not per mouse-move.
    func windowDidEndLiveResize(_ notification: Notification) {
        // (A window held through a reconnect keeps its new size: the next
        // connection presents at it.)
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        if selectedWindowID != 0 {
            let size = window.contentView?.frame.size ?? window.frame.size
            controller?.windowControl(action: WindowAction.resize,
                                      width: Int(size.width.rounded()),
                                      height: Int(size.height.rounded()))
            return
        }
        if let size = window.contentView?.bounds.size,
           windowSizeEditedByUser || size != openedCanvasSize {
            recordWindowSizeIfEligible(size)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        app.sessionDidBecomeKey(self)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === anyWindow else { return }
        controller?.releaseHeldInput()
        app.updateSystemShortcutCapture()
    }

    func windowWillBeginSheet(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === canvasWindow else { return }
        controller?.releaseHeldInput()
        app.updateSystemShortcutCapture(forceInactive: true)
    }

    func windowDidEndSheet(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === canvasWindow else { return }
        app.updateSystemShortcutCapture()
    }

    // MARK: - Thumbnails for the connect window's cards

    private func scheduleInitialThumbnailCapture() {
        thumbnailTimer?.invalidate()
        thumbnailTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.canvasWindow != nil, !self.singleWindowFlow.awaitingUnlockForPicker else { return }
                self.captureActiveHostThumbnail()
            }
        }
    }

    private func captureActiveHostThumbnail() {
        guard let controller, let hostID = target.activeHostID else { return }
        let store = app.savedHosts
        controller.captureThumbnail { jpeg in
            guard let jpeg else { return }
            store.saveThumbnail(jpeg, for: hostID)
        }
    }
}
