import Foundation
import GlassActSession
import Testing

/// Several Viewer sessions at once (`MultiSession`, `SessionLogFilter`,
/// `FocusGatedPasteboard`).
@Suite struct MultiSessionTests {
    private static let keyA = String(repeating: "a1", count: 32)
    private static let keyB = String(repeating: "b2", count: 32)

    private func entry(_ id: Int, name: String = "Mac", host: String = "10.0.0.1", port: UInt16 = 4433,
                       key: String? = nil, saved: UUID? = nil, window: Bool = true,
                       agent: Bool = false) -> MultiSession.Entry {
        .init(id: id, name: name, host: host, port: port, hostKey: key, savedHostID: saved,
              hasWindow: window, agentActive: agent)
    }

    // MARK: - Duplicates

    @Test func duplicateByAddressKeyOrSavedHost() {
        let saved = UUID()
        let open = [entry(1, host: "Studio.local", key: Self.keyA), entry(2, host: "10.0.0.9", saved: saved)]
        // The same address, however it's spelled.
        #expect(MultiSession.duplicate(of: .init(host: "studio.local.", port: 4433), among: open) == 1)
        // The same Mac by another address: its key.
        #expect(MultiSession.duplicate(of: .init(host: "10.0.0.5", port: 4433, hostKey: Self.keyA), among: open) == 1)
        // The same saved host.
        #expect(MultiSession.duplicate(of: .init(host: "other", port: 4433, savedHostID: saved), among: open) == 2)
        // Another port is another Host.
        #expect(MultiSession.duplicate(of: .init(host: "studio.local", port: 4434), among: open) == nil)
        // A different key is a different Mac.
        #expect(MultiSession.duplicate(of: .init(host: "10.0.0.5", port: 4433, hostKey: Self.keyB), among: open) == nil)
        // A session never duplicates itself.
        #expect(MultiSession.duplicate(of: .init(host: "studio.local", port: 4433), among: open, excluding: 1) == nil)
    }

    // MARK: - Focus

    @Test func focusMovesOnlyWhenTheFocusedSessionEnds() {
        let remaining = [entry(1), entry(2, window: false), entry(3)]
        #expect(MultiSession.focus(afterEnding: 5, focused: 1, remaining: remaining) == 1)
        // The newest with a window wins over a newer one still dialing.
        #expect(MultiSession.focus(afterEnding: 1, focused: 1,
                                   remaining: [entry(2), entry(3, window: false)]) == 2)
        #expect(MultiSession.focus(afterEnding: 1, focused: 1, remaining: [entry(3, window: false)]) == 3)
        #expect(MultiSession.focus(afterEnding: 1, focused: 1, remaining: []) == nil)
    }

    // MARK: - Agents

    @Test func agentKeepsItsSessionWhileActiveElseFollowsFocus() {
        let busy = [entry(1, agent: true), entry(2)]
        #expect(MultiSession.agentTarget(current: 1, focused: 2, entries: busy) == 1)
        let idle = [entry(1), entry(2)]
        #expect(MultiSession.agentTarget(current: 1, focused: 2, entries: idle) == 2)
        #expect(MultiSession.agentTarget(current: nil, focused: nil, entries: idle) == 2)
        #expect(MultiSession.agentTarget(current: 1, focused: nil, entries: []) == nil)
    }

    // MARK: - Next / previous session

    @Test func cycleWrapsThroughWindowsInOpeningOrder() {
        let entries = [entry(1), entry(2, window: false), entry(3), entry(4)]
        #expect(MultiSession.cycle(from: 1, in: entries, forward: true) == 3)
        #expect(MultiSession.cycle(from: 4, in: entries, forward: true) == 1)
        #expect(MultiSession.cycle(from: 1, in: entries, forward: false) == 4)
        #expect(MultiSession.cycle(from: nil, in: entries, forward: true) == 1)
        #expect(MultiSession.cycle(from: nil, in: entries, forward: false) == 4)
        #expect(MultiSession.cycle(from: 1, in: [entry(1, window: false)], forward: true) == nil)
    }

    /// ⌃⌘] / ⌃⌘[ switch sessions only with two windows open; with one they go to the Host.
    @Test func sessionShortcutsAreLocalOnlyWithSeveralWindows() {
        let ctrlCmd = SessionShortcuts.modifiers
        let shift: UInt = 1 << 17
        let capsLock: UInt = 1 << 16
        #expect(SessionShortcuts.isLocal(characters: "]", modifierFlags: ctrlCmd, sessionWindows: 2))
        #expect(SessionShortcuts.isLocal(characters: "[", modifierFlags: ctrlCmd | capsLock, sessionWindows: 3))
        #expect(!SessionShortcuts.isLocal(characters: "]", modifierFlags: ctrlCmd, sessionWindows: 1))
        #expect(!SessionShortcuts.isLocal(characters: "[", modifierFlags: ctrlCmd, sessionWindows: 0))
        #expect(!SessionShortcuts.isLocal(characters: "]", modifierFlags: ctrlCmd | shift, sessionWindows: 2))
        #expect(!SessionShortcuts.isLocal(characters: "]", modifierFlags: 1 << 20, sessionWindows: 2))
        #expect(!SessionShortcuts.isLocal(characters: "p", modifierFlags: ctrlCmd, sessionWindows: 2))
    }

    // MARK: - Titles

    @Test func collidingNamesGetTheirAddress() {
        let entries = [entry(1, name: "Mac mini"), entry(2, name: "mac mini"), entry(3, name: "Studio")]
        #expect(MultiSession.needsAddressInTitle(entries) == [1, 2])
        #expect(MultiSession.title(name: "Mac mini", host: "10.0.0.1", port: 4433, disambiguate: true)
                    == "Mac mini — 10.0.0.1")
        #expect(MultiSession.title(name: "Mac mini", host: "10.0.0.1", port: 5000, disambiguate: true)
                    == "Mac mini — 10.0.0.1:5000")
        #expect(MultiSession.title(name: "Studio", host: "10.0.0.2", port: 4433, disambiguate: false) == "Studio")
    }

    // MARK: - Session log

    @Test func logFilterKeepsOnlyOneSessionsLines() {
        let log = """
            t=0.001 wall=x build=1
            t=0.100 session_open sid=1 open=1
            t=0.200 session_start alpha:4433 host_fp=tofu viewer_fp=ab cursor=meta sid=1
            t=0.300 session_start beta:4433 host_fp=tofu viewer_fp=ab cursor=meta sid=2
            t=0.400 status text="[1] connecting…"
            t=0.500 status text="[2] connecting…"
            t=0.600 status text="[12] not session 1"
            t=0.700 stats interval_s=5.0 sid=12
            t=0.800 system_shortcuts started=1 ax=1
            """
        let kept = SessionLogFilter.onlySession(1, in: log)
        #expect(kept == """
            t=0.001 wall=x build=1
            t=0.100 session_open sid=1 open=1
            t=0.200 session_start alpha:4433 host_fp=tofu viewer_fp=ab cursor=meta sid=1
            t=0.400 status text="[1] connecting…"
            t=0.800 system_shortcuts started=1 ax=1
            """)
        #expect(!kept.contains("beta"))
    }

    // MARK: - Clipboard

    private final class FakePasteboard: ViewerPasteboard {
        var changeCount = 0
        var text: String?
        func shareableText() -> String? { text }
        func setText(_ text: String) {
            self.text = text
            changeCount += 1
        }
        func localCopy(_ text: String) { setText(text) }
    }

    @Test func onlyTheFocusedSessionSyncsAndHostsStayApart() {
        let pb = FakePasteboard()
        let ledger = ClipboardLedger()
        var focused = 1
        var share = false
        let a = FocusGatedPasteboard(pb, session: 1, ledger: ledger,
                                     isFocused: { focused == 1 }, shareBetweenHosts: { share })
        let b = FocusGatedPasteboard(pb, session: 2, ledger: ledger,
                                     isFocused: { focused == 2 }, shareBetweenHosts: { share })
        let bSeen = b.changeCount

        // Host A copies while focused: it lands on this Mac.
        a.setText("from A")
        #expect(pb.text == "from A")
        // B, unfocused, sees no change and shares nothing.
        #expect(b.changeCount == bSeen)
        #expect(b.shareableText() == nil)
        // Host B's copy while unfocused is dropped.
        b.setText("from B")
        #expect(pb.text == "from A")

        // Switching to B: the change shows, but A's text isn't passed to B.
        focused = 2
        #expect(b.changeCount != bSeen)
        #expect(b.shareableText() == nil)
        // A local copy goes to B.
        pb.localCopy("typed here")
        #expect(b.shareableText() == "typed here")

        // Shared between hosts: an unfocused host's copy lands, and the
        // focused session passes it on.
        share = true
        a.setText("A again")
        #expect(pb.text == "A again")
        #expect(b.shareableText() == "A again")
    }

    @Test func aLocalCopyWhileUnfocusedIsSentOnFocus() {
        let pb = FakePasteboard()
        let ledger = ClipboardLedger()
        var focused = 2
        let a = FocusGatedPasteboard(pb, session: 1, ledger: ledger,
                                     isFocused: { focused == 1 }, shareBetweenHosts: { false })
        let seen = a.changeCount
        pb.localCopy("for A")
        #expect(a.changeCount == seen) // held back while unfocused
        focused = 1
        #expect(a.changeCount != seen)
        #expect(a.shareableText() == "for A")
    }
}

#if os(macOS)
/// Agents naming one of the Viewer's sessions (`--session viewer:<n>`).
@Suite struct ViewerSessionAddressingTests {
    @Test func viewerSessionNames() {
        #expect(AgentLauncher.viewerSession(in: "viewer:2") == 2)
        #expect(AgentLauncher.viewerSession(in: "viewer") == nil)
        #expect(AgentLauncher.viewerSession(in: "viewer:0") == nil)
        #expect(AgentLauncher.viewerSession(in: "viewer:x") == nil)
        #expect(AgentLauncher.viewerSession(in: "work") == nil)
        #expect(AgentLauncher.viewerSession(in: nil) == nil)
    }

    @Test func viewerSessionArgumentAcceptsNumbersAndDigits() {
        #expect(AgentDriver.viewerSessionArgument([AgentDriver.viewerSessionKey: 3]) == 3)
        #expect(AgentDriver.viewerSessionArgument([AgentDriver.viewerSessionKey: 3.0]) == 3)
        #expect(AgentDriver.viewerSessionArgument([AgentDriver.viewerSessionKey: " 4 "]) == 4)
        #expect(AgentDriver.viewerSessionArgument([AgentDriver.viewerSessionKey: 3.5]) == nil)
        #expect(AgentDriver.viewerSessionArgument([:]) == nil)
    }
}
#endif
