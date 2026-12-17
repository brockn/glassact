import GlassActCore

/// What a Viewer has pressed on the Host and not yet released: key codes and mouse buttons, and the
/// last canvas position it sent. The Host's input is the system's: a key the Viewer pressed and
/// never released stays held there. The Viewer misses a release whenever another app, menu, or
/// system overlay takes the release (⌘-Tab away or canceled, Spotlight, Mission Control, local
/// menu tracking, or an async system-shortcut tap event draining after ⌘ went up), and then every
/// remote click is a ⌘-click (a Dock icon reveals in Finder). So the Viewer releases what it holds
/// whenever the canvas stops taking input, reconciles stale chord modifiers against live
/// `modifierFlags` on every mouse/scroll/key event and captured shortcut release, and always sends
/// a mouse button's release at the last position even after the pointer leaves the picture. Main
/// thread.
public struct HeldInput: Sendable, Equatable {
    /// An input to send (`ViewerController.sendInput`'s arguments).
    public struct Event: Sendable, Equatable {
        public var kind: UInt8, x: Int, y: Int, a: Int, b: Int
        public init(kind: UInt8, x: Int, y: Int, a: Int, b: Int) { (self.kind, self.x, self.y, self.a, self.b) = (kind, x, y, a, b) }
    }

    public private(set) var keys: Set<Int> = []
    /// 🌐 / fn is down here but not yet sent: it goes to the Host only with the next key it
    /// modifies (`outgoing`), so a lone 🌐 tap never reaches the Host, where it opens Emoji &
    /// Symbols (or dictation, or the input source switcher).
    public private(set) var globePending = false
    /// Mouse buttons down, one bit each (0 left, 1 right, 2 other).
    public private(set) var buttons = 0
    /// The last canvas position sent with a mouse event.
    public private(set) var position: (x: Int, y: Int)?

    public init() {}

    public static func == (l: HeldInput, r: HeldInput) -> Bool {
        l.keys == r.keys && l.globePending == r.globePending && l.buttons == r.buttons && l.position?.x == r.position?.x && l.position?.y == r.position?.y
    }

    /// An input was sent (kinds as the wire's: 1 move, 2/3 button down/up, 5/6 key down/up).
    public mutating func sent(kind: UInt8, x: Int, y: Int, b: Int) {
        switch kind {
        case 1: position = (x, y)
        case 2: position = (x, y); if (0...2).contains(b) { buttons |= 1 << b }
        case 3: position = (x, y); if (0...2).contains(b) { buttons &= ~(1 << b) }
        case 5: keys.insert(x)
        case 6: keys.remove(x)
        default: break
        }
    }

    /// The 🌐 / fn key's virtual key code.
    public static let globeKey = 63

    /// The events to send for an input the person made, recording them as sent (`sent`). 🌐 /
    /// fn is held back: its press is sent just before the next key that isn't a modifier, and
    /// its release only if its press was sent. So 🌐F, 🌐← and 🌐E reach the Host as a keyboard
    /// would send them, and a lone 🌐 tap doesn't reach it at all.
    public mutating func outgoing(kind: UInt8, x: Int, y: Int, a: Int, b: Int) -> [Event] {
        switch (kind, x) {
        case (5, Self.globeKey):
            if !keys.contains(Self.globeKey) { globePending = true }
            return []
        case (6, Self.globeKey):
            globePending = false
            guard keys.contains(Self.globeKey) else { return [] }
        case (5, _) where globePending && !Self.isModifierKey(x):
            globePending = false
            let globe = Event(kind: 5, x: Self.globeKey, y: 0, a: globeFlags(a), b: 0)
            let key = Event(kind: kind, x: x, y: y, a: a, b: b)
            sent(kind: globe.kind, x: globe.x, y: globe.y, b: globe.b)
            sent(kind: key.kind, x: key.x, y: key.y, b: key.b)
            return [globe, key]
        default: break
        }
        sent(kind: kind, x: x, y: y, b: b)
        return [Event(kind: kind, x: x, y: y, a: a, b: b)]
    }

    /// ⌃ ⇧ ⌥ ⌘, Caps Lock and 🌐 (54–63).
    static func isModifierKey(_ code: Int) -> Bool { (54...63).contains(code) }

    /// The flags of a 🌐 press sent ahead of a key with flags `keyFlags`: the chord modifiers
    /// already held and Caps Lock, plus 🌐's own, but not the flags the key carries itself.
    private func globeFlags(_ keyFlags: Int) -> Int {
        var bits = UInt(UInt32(bitPattern: Int32(truncatingIfNeeded: keyFlags))) & (1 << 16) // Caps Lock
        for c in keys where KeyModifiers.isChordModifier(UInt16(truncatingIfNeeded: c)) {
            bits |= KeyModifiers.sideLessBit(forChordModifier: c)
        }
        bits |= 1 << 23 // function
        return Int(Int32(bitPattern: KeyModifiers.forwarded(bits)))
    }

    /// Release any held chord modifier key (⌘, ⇧, ⌥, ⌃) that is no longer down in
    /// `modifierFlags` (NSEvent / CGEventFlags raw layout, with or without left/right
    /// device bits), and 🌐 / fn likewise (a pending 🌐 is dropped). Never synthesizes presses
    /// and leaves other keys untouched.
    public mutating func releaseStaleModifiers(modifierFlags: UInt) -> [Event] {
        let globeUp = modifierFlags & (1 << 23) == 0
        if globeUp { globePending = false }
        var out = globeUp && keys.contains(Self.globeKey) ? releaseStaleGlobe(modifierFlags: modifierFlags) : []
        out += releaseStaleChordModifiers(modifierFlags: modifierFlags)
        return out
    }

    private mutating func releaseStaleGlobe(modifierFlags: UInt) -> [Event] {
        keys.remove(Self.globeKey)
        var bits = modifierFlags & (1 << 16)
        for c in keys where KeyModifiers.isChordModifier(UInt16(truncatingIfNeeded: c)) {
            bits |= KeyModifiers.sideLessBit(forChordModifier: c)
        }
        return [Event(kind: 6, x: Self.globeKey, y: 0, a: Int(Int32(bitPattern: KeyModifiers.forwarded(bits))), b: 0)]
    }

    private mutating func releaseStaleChordModifiers(modifierFlags: UInt) -> [Event] {
        guard !keys.isEmpty else { return [] }
        var heldChord: Set<Int> = []
        for code in keys where code >= 0 && code <= Int(UInt16.max) && KeyModifiers.isChordModifier(UInt16(code)) {
            heldChord.insert(code)
        }
        guard !heldChord.isEmpty else { return [] }
        let active = KeyModifiers.heldChordModifiers(in: modifierFlags, existing: keys)
        let stale = heldChord.subtracting(active).sorted()
        guard !stale.isEmpty else { return [] }

        let capsBit: UInt = modifierFlags & (1 << 16)
        var current = heldChord
        var out: [Event] = []
        out.reserveCapacity(stale.count)
        for code in stale {
            keys.remove(code)
            current.remove(code)
            var bits = capsBit
            for c in current { bits |= KeyModifiers.sideLessBit(forChordModifier: c) }
            let flags = Int(Int32(bitPattern: KeyModifiers.forwarded(bits)))
            out.append(Event(kind: 6, x: code, y: 0, a: flags, b: 0))
        }
        return out
    }

    /// The releases of everything held (keys first, in code order, with no modifier flags; then
    /// the buttons at the last position), and nothing held after.
    public mutating func releaseAll() -> [Event] {
        var out = keys.sorted().map { Event(kind: 6, x: $0, y: 0, a: 0, b: 0) }
        if let p = position {
            for b in 0...2 where buttons & (1 << b) != 0 { out.append(Event(kind: 3, x: p.x, y: p.y, a: 1, b: b)) }
        }
        (keys, buttons, globePending) = ([], 0, false)
        return out
    }
}
