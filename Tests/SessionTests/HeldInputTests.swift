import GlassActCore
import GlassActSession
import Testing

/// `HeldInput`: what a Viewer holds on the Host, so that it can let go when it loses the keyboard
/// or when incoming event flags prove a modifier was released while the Viewer wasn't looking
/// (⌘-Tab away or canceled, Spotlight, menu tracking, or an async system-shortcut event draining
/// after ⌘ went up).
struct HeldInputTests {
    static let capsLock: UInt = 1 << 16
    static let shift: UInt = 1 << 17
    static let command: UInt = 1 << 20
    static let lCmd: UInt = command | 0x08
    static let rCmd: UInt = command | 0x10
    static let lShift: UInt = shift | 0x02

    @Test func aCommandTabAwayReleasesTheCommandKey() {
        var held = HeldInput()
        held.sent(kind: 5, x: 55, y: 0, b: 0)  // ⌘ down (flagsChanged)
        // (the Tab and the ⌘'s release go to the app switcher)
        #expect(held.keys == [55])
        #expect(held.releaseAll() == [HeldInput.Event(kind: 6, x: 55, y: 0, a: 0, b: 0)])
        #expect(held.keys.isEmpty && held.releaseAll().isEmpty)
    }

    @Test func releasedKeysAndButtonsAreNotReleasedAgain() {
        var held = HeldInput()
        held.sent(kind: 5, x: 56, y: 0, b: 0)
        held.sent(kind: 5, x: 0, y: 0, b: 0)
        held.sent(kind: 6, x: 0, y: 0, b: 0)
        held.sent(kind: 2, x: 10, y: 20, b: 0)
        held.sent(kind: 3, x: 11, y: 21, b: 0)
        #expect(held.releaseAll() == [HeldInput.Event(kind: 6, x: 56, y: 0, a: 0, b: 0)])
    }

    @Test func aHeldButtonIsReleasedWhereThePointerLastWas() {
        var held = HeldInput()
        held.sent(kind: 2, x: 100, y: 200, b: 1)
        held.sent(kind: 1, x: 140, y: 230, b: 0)  // dragged
        held.sent(kind: 5, x: 58, y: 0, b: 0)     // ⌥
        #expect(held.position?.x == 140 && held.position?.y == 230)
        #expect(held.releaseAll() == [HeldInput.Event(kind: 6, x: 58, y: 0, a: 0, b: 0),
                                      HeldInput.Event(kind: 3, x: 140, y: 230, a: 1, b: 1)])
        #expect(held.buttons == 0)
    }

    @Test func staleCommandReleasedWhenMouseOrLiveFlagsShowItUp() {
        var held = HeldInput()
        held.sent(kind: 5, x: 55, y: 0, b: 0)  // Left ⌘ down
        // While physically still held (either with device bit or device-independent NSEvent.modifierFlags), keep it down.
        #expect(held.releaseStaleModifiers(modifierFlags: Self.lCmd).isEmpty)
        #expect(held.releaseStaleModifiers(modifierFlags: Self.command).isEmpty)
        #expect(held.keys == [55])

        // Next event (e.g. mouseMoved / mouseDown / shortcut keyUp) reports no ⌘ held: release Left ⌘ immediately.
        #expect(held.releaseStaleModifiers(modifierFlags: 0) == [HeldInput.Event(kind: 6, x: 55, y: 0, a: 0, b: 0)])
        #expect(held.keys.isEmpty)
        #expect(held.releaseStaleModifiers(modifierFlags: 0).isEmpty)
    }

    @Test func staleModifierReleaseKeepsOtherActiveModifiersAndNonChordKeys() {
        var held = HeldInput()
        held.sent(kind: 5, x: 54, y: 0, b: 0)  // Right ⌘
        held.sent(kind: 5, x: 55, y: 0, b: 0)  // Left ⌘
        held.sent(kind: 5, x: 56, y: 0, b: 0)  // Left ⇧
        held.sent(kind: 5, x: 57, y: 0, b: 0)  // Caps Lock (non-chord)
        held.sent(kind: 5, x: 63, y: 0, b: 0)  // Fn (non-chord; still down below)
        held.sent(kind: 5, x: 49, y: 0, b: 0)  // Space (non-chord)

        // Only Right ⌘ + Caps Lock (and fn) remain active: Left ⌘ (55) and Left ⇧ (56) release progressively.
        let cmdShiftCaps = Int(Int32(bitPattern: KeyModifiers.forwarded(Self.command | Self.shift | Self.capsLock)))
        let cmdCaps = Int(Int32(bitPattern: KeyModifiers.forwarded(Self.command | Self.capsLock)))
        #expect(held.releaseStaleModifiers(modifierFlags: Self.rCmd | Self.capsLock | Self.fn) == [
            HeldInput.Event(kind: 6, x: 55, y: 0, a: cmdShiftCaps, b: 0),
            HeldInput.Event(kind: 6, x: 56, y: 0, a: cmdCaps, b: 0),
        ])
        #expect(held.keys == [49, 54, 57, 63])
    }

    @Test func staleModifierReleaseNeverSynthesizesPresses() {
        var held = HeldInput()
        // ⌘ is physically down locally, but was never pressed on the Host: must not press 55.
        #expect(held.releaseStaleModifiers(modifierFlags: Self.lCmd).isEmpty)
        #expect(held.keys.isEmpty)
    }

    @Test func fastSystemShortcutRaceReleasesSynthesizedCommandOnKeyUp() {
        // Reproduce the SystemShortcutTap async race:
        // 1. User tapped ⌘Space quickly; AppKit already delivered ⌘ down + ⌘ up before the tap's
        //    queued keyDown ran, so held.keys is empty.
        var held = HeldInput()
        // 2. Queued keyDown reconciles stale tap flags (lCmd) and synthesizes Left ⌘ down + Space down.
        for e in SystemShortcuts.reconcileModifiers(modifierFlags: Self.lCmd, heldKeys: held.keys) {
            held.sent(kind: e.kind, x: e.x, y: e.y, b: e.b)
        }
        held.sent(kind: 5, x: 0x31, y: 0, b: 0)
        #expect(held.keys == [55, 0x31])
        // 3. Queued keyUp releases Space, then reconciles against live NSEvent.modifierFlags (0: ⌘ is already up).
        held.sent(kind: 6, x: 0x31, y: 0, b: 0)
        let releases = held.releaseStaleModifiers(modifierFlags: 0)
        #expect(releases == [HeldInput.Event(kind: 6, x: 55, y: 0, a: 0, b: 0)])
        #expect(held.keys.isEmpty)
    }

    // MARK: 🌐 / fn

    static let fn: UInt = 1 << 23
    static let fnFlags = Int(1 << 23)

    @Test func aLoneGlobeTapNeverReachesTheHost() {
        var held = HeldInput()
        #expect(held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0).isEmpty)
        #expect(held.globePending)
        #expect(held.outgoing(kind: 6, x: 63, y: 0, a: 0, b: 0).isEmpty)
        #expect(!held.globePending && held.keys.isEmpty)
    }

    @Test func globeGoesWithTheKeyItModifies() {
        var held = HeldInput()
        #expect(held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0).isEmpty)
        // F with 🌐 held: 🌐's press first, then F's.
        #expect(held.outgoing(kind: 5, x: 3, y: 0, a: Self.fnFlags, b: 0) ==
                [HeldInput.Event(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0),
                 HeldInput.Event(kind: 5, x: 3, y: 0, a: Self.fnFlags, b: 0)])
        #expect(held.outgoing(kind: 6, x: 3, y: 0, a: Self.fnFlags, b: 0) ==
                [HeldInput.Event(kind: 6, x: 3, y: 0, a: Self.fnFlags, b: 0)])
        // A second key under the same 🌐 doesn't press it again.
        #expect(held.outgoing(kind: 5, x: 123, y: 0, a: Self.fnFlags, b: 0).count == 1)
        _ = held.outgoing(kind: 6, x: 123, y: 0, a: Self.fnFlags, b: 0)
        // A repeated 🌐 down (another flags-changed) is not sent again either.
        #expect(held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0).isEmpty)
        #expect(held.outgoing(kind: 6, x: 63, y: 0, a: 0, b: 0) ==
                [HeldInput.Event(kind: 6, x: 63, y: 0, a: 0, b: 0)])
        #expect(held.keys.isEmpty && !held.globePending)
    }

    @Test func aModifierAloneDoesNotSendGlobe() {
        var held = HeldInput()
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0)
        let ctrl = Int(1 << 18)
        // ⌃ goes as usual; 🌐 still waits for a key it modifies.
        #expect(held.outgoing(kind: 5, x: 59, y: 0, a: Self.fnFlags | ctrl, b: 0) ==
                [HeldInput.Event(kind: 5, x: 59, y: 0, a: Self.fnFlags | ctrl, b: 0)])
        #expect(held.globePending)
        // 🌐⌃F: 🌐's press carries ⌃ (held) and 🌐, not F's own flags.
        let keypad = Int(1 << 21)
        #expect(held.outgoing(kind: 5, x: 3, y: 0, a: Self.fnFlags | ctrl | keypad, b: 0) ==
                [HeldInput.Event(kind: 5, x: 63, y: 0, a: Self.fnFlags | ctrl, b: 0),
                 HeldInput.Event(kind: 5, x: 3, y: 0, a: Self.fnFlags | ctrl | keypad, b: 0)])
    }

    @Test func aMouseClickDoesNotSendGlobe() {
        var held = HeldInput()
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0)
        #expect(held.outgoing(kind: 2, x: 10, y: 10, a: 1, b: 0).count == 1)
        #expect(held.globePending && !held.keys.contains(63))
    }

    @Test func aStuckGlobeIsReleasedOnTheNextEventWithoutIt() {
        var held = HeldInput()
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0)
        _ = held.outgoing(kind: 5, x: 3, y: 0, a: Self.fnFlags, b: 0)
        _ = held.outgoing(kind: 6, x: 3, y: 0, a: Self.fnFlags, b: 0)
        // (🌐's release went elsewhere)
        #expect(held.releaseStaleModifiers(modifierFlags: Self.fn).isEmpty)
        #expect(held.keys == [63])
        #expect(held.releaseStaleModifiers(modifierFlags: 0) ==
                [HeldInput.Event(kind: 6, x: 63, y: 0, a: 0, b: 0)])
        #expect(held.keys.isEmpty)
        // ⌘ held stays held, and the 🌐 release carries it.
        _ = held.outgoing(kind: 5, x: 55, y: 0, a: Int(Self.command), b: 0)
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Int(Self.command) | Self.fnFlags, b: 0)
        _ = held.outgoing(kind: 5, x: 3, y: 0, a: Int(Self.command) | Self.fnFlags, b: 0)
        #expect(held.releaseStaleModifiers(modifierFlags: Self.lCmd) ==
                [HeldInput.Event(kind: 6, x: 63, y: 0, a: Int(Self.command), b: 0)])
        #expect(held.keys == [55, 3])
    }

    @Test func aPendingGlobeIsDroppedWhenEventsShowItUp() {
        var held = HeldInput()
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0)
        #expect(held.releaseStaleModifiers(modifierFlags: 0).isEmpty)
        #expect(!held.globePending)
        // F now goes alone.
        #expect(held.outgoing(kind: 5, x: 3, y: 0, a: 0, b: 0) == [HeldInput.Event(kind: 5, x: 3, y: 0, a: 0, b: 0)])
    }

    @Test func releaseAllDropsAPendingGlobe() {
        var held = HeldInput()
        _ = held.outgoing(kind: 5, x: 63, y: 0, a: Self.fnFlags, b: 0)
        #expect(held.releaseAll().isEmpty)
        #expect(!held.globePending)
    }
}
