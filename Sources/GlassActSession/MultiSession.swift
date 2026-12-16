public import Foundation

/// The rules for a Viewer with several sessions open at once (the Mac
/// Viewer app: one window per host). Pure functions over a snapshot of the
/// open sessions, so the app stays thin and `swift test` covers the policy.
public enum MultiSession {
    /// One open session, as the policy sees it.
    public struct Entry: Equatable, Sendable {
        /// Unique for the app's launch; the session log's `sid=`.
        public var id: Int
        /// The session window's title: the saved or nearby name, else the address.
        public var name: String
        public var host: String
        public var port: UInt16
        /// The host's key once known (seen, pinned or remembered), normalized.
        public var hostKey: String?
        public var savedHostID: UUID?
        /// Its window is on screen (live, or held open while it reconnects).
        public var hasWindow: Bool
        /// An agent is driving it right now.
        public var agentActive: Bool

        public init(id: Int, name: String, host: String, port: UInt16, hostKey: String? = nil,
                    savedHostID: UUID? = nil, hasWindow: Bool = false, agentActive: Bool = false) {
            self.id = id
            self.name = name
            self.host = host
            self.port = port
            self.hostKey = hostKey.flatMap(SavedHost.normalizeFingerprint)
            self.savedHostID = savedHostID
            self.hasWindow = hasWindow
            self.agentActive = agentActive
        }
    }

    /// A Mac to connect to, checked against what's open.
    public struct Candidate: Sendable {
        public var host: String
        public var port: UInt16
        public var hostKey: String?
        public var savedHostID: UUID?

        public init(host: String, port: UInt16, hostKey: String? = nil, savedHostID: UUID? = nil) {
            self.host = host
            self.port = port
            self.hostKey = hostKey.flatMap(SavedHost.normalizeFingerprint)
            self.savedHostID = savedHostID
        }
    }

    /// The open session that is already this Mac, if any: the same saved
    /// host, the same key (the same Mac by another address: its IP and its
    /// `.local` name), or the same address. A host shows one viewer at a
    /// time, so a second session would only bump the first.
    public static func duplicate(of candidate: Candidate, among open: [Entry], excluding: Int? = nil) -> Int? {
        let host = HostEndpoint.normalizeHost(candidate.host)
        return open.first { entry in
            guard entry.id != excluding else { return false }
            if let saved = candidate.savedHostID, entry.savedHostID == saved { return true }
            if let key = candidate.hostKey, entry.hostKey == key { return true }
            return HostEndpoint.normalizeHost(entry.host) == host && entry.port == candidate.port
        }?.id
    }

    /// The focus after `ended` goes: unchanged unless it was the focused
    /// one, then the newest session with a window, else the newest at all.
    public static func focus(afterEnding ended: Int, focused: Int?, remaining: [Entry]) -> Int? {
        if let focused, focused != ended, remaining.contains(where: { $0.id == focused }) { return focused }
        let others = remaining.filter { $0.id != ended }
        return (others.last(where: { $0.hasWindow }) ?? others.last)?.id
    }

    /// The session an unaddressed agent command drives: the one an agent
    /// is using keeps it (a click into another window never moves an agent
    /// mid-task to another Mac); otherwise the focused one, else the newest.
    public static func agentTarget(current: Int?, focused: Int?, entries: [Entry]) -> Int? {
        if let current, entries.contains(where: { $0.id == current && $0.agentActive }) { return current }
        if let focused, entries.contains(where: { $0.id == focused }) { return focused }
        return entries.last?.id
    }

    /// Window ▸ Next / Previous Session: the session window after (or
    /// before) `current`, in the order they opened, wrapping around.
    public static func cycle(from current: Int?, in entries: [Entry], forward: Bool) -> Int? {
        let windows = entries.filter(\.hasWindow)
        guard !windows.isEmpty else { return nil }
        guard let current, let index = windows.firstIndex(where: { $0.id == current }) else {
            return (forward ? windows.first : windows.last)?.id
        }
        let next = (index + (forward ? 1 : windows.count - 1)) % windows.count
        return windows[next].id
    }

    /// The sessions whose names collide (two Macs both called "Mac mini"):
    /// their titles add the address so the windows can be told apart.
    public static func needsAddressInTitle(_ entries: [Entry]) -> Set<Int> {
        var byName: [String: [Int]] = [:]
        for entry in entries { byName[entry.name.lowercased(), default: []].append(entry.id) }
        return Set(byName.values.filter { $0.count > 1 }.joined())
    }

    /// "Mac mini — 10.0.1.5" for a name that collides, else the name.
    public static func title(name: String, host: String, port: UInt16, disambiguate: Bool) -> String {
        guard disambiguate else { return name }
        return name + " — " + (port == HostEndpoint.defaultPort ? host : "\(host):\(port)")
    }
}

/// Window ▸ Next Session (⌃⌘]) and Previous Session (⌃⌘[): the only key
/// equivalents a session window keeps from its host, so the keyboard can
/// always get from one session to another. (⌃⌘ with a bracket does
/// nothing in macOS itself; a host app that uses it loses it.)
public enum SessionShortcuts {
    public static let next = "]"
    public static let previous = "["
    /// ⌃⌘, as `NSEvent.ModifierFlags` raw values (device-independent bits).
    public static let modifiers: UInt = (1 << 18) | (1 << 20)

    /// Whether a key press is one of them: exactly ⌃⌘ and a bracket.
    public static func isLocal(characters: String?, modifierFlags: UInt) -> Bool {
        let relevant = modifierFlags & ((1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)) // ⇧ ⌃ ⌥ ⌘
        return relevant == modifiers && (characters == next || characters == previous)
    }

    /// Whether the Viewer keeps the press for itself: one of them, with more than one session
    /// window to switch between. With one window the Next/Previous Session items are disabled,
    /// so the press goes to the Host like any other ⌘ combination: as a press and a release
    /// (left to AppKit, the release of a ⌘ combination never arrives, and the Host would keep
    /// the bracket held).
    public static func isLocal(characters: String?, modifierFlags: UInt, sessionWindows: Int) -> Bool {
        sessionWindows > 1 && isLocal(characters: characters, modifierFlags: modifierFlags)
    }
}

/// The session log is one file per launch; with several sessions, each
/// session's lines carry ` sid=<n>` (events) or start `text="[<n>] ` (status
/// lines). Sending one host its logs keeps only its own lines, so another
/// host's address, key and session details stay off it.
public enum SessionLogFilter {
    /// `text` without the lines tagged for another session (untagged lines
    /// — the header, app-wide events — stay).
    public static func onlySession(_ sid: Int, in text: String) -> String {
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let tagged = sessionID(of: line), tagged != sid { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    /// Which session a log line belongs to, if it's tagged.
    public static func sessionID(of line: Substring) -> Int? {
        if let range = line.range(of: " sid=") {
            let digits = line[range.upperBound...].prefix { $0.isNumber }
            if let id = Int(digits) { return id }
        }
        if let range = line.range(of: "text=\"[") {
            let digits = line[range.upperBound...].prefix { $0.isNumber }
            let rest = line[range.upperBound...].dropFirst(digits.count)
            if rest.hasPrefix("]"), let id = Int(digits) { return id }
        }
        return nil
    }
}

/// Who last wrote the device's clipboard from a host, shared by every
/// session's `FocusGatedPasteboard`. Main thread.
public final class ClipboardLedger {
    /// The pasteboard change count right after a host's text was written,
    /// and which session wrote it.
    public private(set) var lastHostWrite: (changeCount: Int, session: Int)?

    public init() {}

    public func noteHostWrite(changeCount: Int, session: Int) {
        lastHostWrite = (changeCount, session)
    }
}

/// A device has one clipboard; with several sessions open, only the focused
/// one syncs it, or each host would overwrite the others (main thread, like
/// the pasteboard it wraps).
///
/// While unfocused, the change count a session sees stands still, so a
/// local copy made meanwhile goes to its host as soon as it has the focus
/// again. Unless `shareBetweenHosts`, text that came from another host is
/// never passed on (copying on one Mac doesn't put it on another by
/// switching windows), and a host's copies while its session is unfocused
/// are dropped. With it, the clipboard is one for all: any host's copy
/// lands here, and the next focused session gets it.
public final class FocusGatedPasteboard: ViewerPasteboard {
    private let base: any ViewerPasteboard
    private let session: Int
    private let ledger: ClipboardLedger
    private let isFocused: () -> Bool
    private let shareBetweenHosts: () -> Bool
    private var seenChangeCount: Int

    public init(_ base: any ViewerPasteboard, session: Int, ledger: ClipboardLedger,
                isFocused: @escaping () -> Bool, shareBetweenHosts: @escaping () -> Bool) {
        self.base = base
        self.session = session
        self.ledger = ledger
        self.isFocused = isFocused
        self.shareBetweenHosts = shareBetweenHosts
        seenChangeCount = base.changeCount
    }

    public var changeCount: Int {
        if isFocused() { seenChangeCount = base.changeCount }
        return seenChangeCount
    }

    public func shareableText() -> String? {
        guard isFocused() else { return nil }
        if !shareBetweenHosts(), let write = ledger.lastHostWrite,
           write.session != session, write.changeCount == base.changeCount {
            return nil // another host's copy, still on the clipboard
        }
        return base.shareableText()
    }

    public func setText(_ text: String) {
        guard isFocused() || shareBetweenHosts() else { return }
        base.setText(text)
        ledger.noteHostWrite(changeCount: base.changeCount, session: session)
        if isFocused() { seenChangeCount = base.changeCount }
    }
}

extension AgentDriver {
    /// The argument that names which of the Viewer's sessions a command is
    /// for (`glassact --session viewer:<n>`); without it, the Viewer's
    /// default session (`MultiSession.agentTarget`) gets the command.
    public static let viewerSessionKey = "viewer_session"

    /// The session a command names, if it names one (a number, or its
    /// digits as text from a JSON client that quotes everything).
    public static func viewerSessionArgument(_ args: [String: Any]) -> Int? {
        switch args[viewerSessionKey] {
        case let n as Int: n
        case let n as Double where n == n.rounded(): Int(n)
        case let s as String: Int(s.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }
}
