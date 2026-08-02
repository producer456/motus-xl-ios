import Foundation

/// **Ableton Move as Motus XL's control surface.**
///
/// The Move is the instrument Motus XL is modelled on, so this is the closest
/// thing to a native hardware panel the app will ever get: step row, encoders,
/// wheel and every transport/modifier button line up one-for-one. The only
/// mismatch is the grid — the Move is 4×8, the XL is 8×8 — which the pad BANK
/// resolves (see below).
///
/// **Setup: none.** Put the Move into *Ableton Live control mode on the device
/// itself* and plug USB-C into the iPad. It then enumerates as a class-compliant
/// MIDI device and — unlike the Novation units — needs **no handshake**: pads and
/// LEDs answer a cold third-party host immediately. The Move stays 100% stock;
/// nothing is installed on it.
///
/// ⚠️ **Port trap.** The Move exposes FOUR bidirectional ports (`Live Port` /
/// `User Port` / `External Port` / `Standalone Port`) and **Live + User carry
/// byte-identical traffic** — claiming both double-drives every control. Claim
/// exactly one, and claim it by **first speaker**, never by port name: macOS and
/// iOS name USB MIDI ports differently, and on iPad the pads arrive on the *Live*
/// port. See `claims(source:)`.
///
/// **Wire protocol, all ch 1** (captured on the hardware, cross-checked against
/// the `charlesvestal/extending-move` wiki page "Addressing Move's UI over MIDI"):
///   * Pads       — notes **68…99**, 4×8, **note 68 = BOTTOM-left**, row-major.
///                  Velocity 1–127, plus poly aftertouch (unused here).
///   * Step row   — notes **16…31**, the 16 buttons under the display.
///   * Encoders   — CC **71…79** (9), relative two's-complement (1 = +1, 127 = −1).
///   * Enc touch  — notes **0…8**; wheel touch = note **9**.
///   * Wheel      — CC **14** relative.
///   * Buttons    — momentary 127/0, see `B`.
///
/// **Feedback:** pads take a **palette HUE INDEX** in the note velocity (NOT
/// brightness — there are no dim variants, so a faint colour must be sent as OFF);
/// the step row and the buttons are UI elements whose CC/velocity value is
/// **BRIGHTNESS on each button's own fixed hue**.
///
/// **The OLED is not reachable from the host.** Disassembly of the Move's
/// `MoveControlModeHandler` shows it parses exactly two SysEx commands and neither
/// carries pixel data — so unlike the Launchkey there is no screen mirror, and the
/// Move keeps showing Ableton's own control-mode UI. The XL's screen stays on the
/// iPad.
@MainActor
final class MoveDriver {
    weak var brain: Brain?
    let midi: MIDIManager
    private(set) var connected = false

    init(midi: MIDIManager) { self.midi = midi }

    /// Every Move port carries "move"; the four siblings are told apart by
    /// `claims(source:)`, not by name.
    static func matches(_ name: String) -> Bool {
        name.lowercased().contains("move")
    }

    private func send(_ bytes: [UInt8]) {
        // Prefer the User port for output, fall back to whichever Move port
        // enumerates first (the fallback is MIDIManager's, and uncached).
        midi.send(bytes, toPortMatchingAll: ["move", "user"])
    }

    // MARK: - Layout

    private static let padLow: UInt8 = 68, padHigh: UInt8 = 99
    private static var padRange: ClosedRange<UInt8> { padLow...padHigh }
    private static let seqRow: ClosedRange<UInt8> = 16...31
    /// Encoder touch (0…8) + wheel touch (9). Consumed, or a finger resting on
    /// an encoder sounds a bass note on the selected track.
    private static let touchNotes: ClosedRange<UInt8> = 0...9
    private static let encoderCCs: ClosedRange<UInt8> = 71...79
    private static let wheelCC: UInt8 = 14

    private enum B {
        static let shift: UInt8 = 49, menu: UInt8 = 50, capture: UInt8 = 52
        static let down: UInt8 = 54, up: UInt8 = 55, undo: UInt8 = 56
        static let loop: UInt8 = 58, copy: UInt8 = 60
        static let left: UInt8 = 62, right: UInt8 = 63
        static let play: UInt8 = 85, rec: UInt8 = 86, mute: UInt8 = 88
        static let sampling: UInt8 = 118, delete: UInt8 = 119
        /// Seen live but unlabelled in the wiki. 40–43 are almost certainly the
        /// four track buttons and 3 the wheel press — bound on that assumption
        /// and flagged in `unknownCC` until confirmed on hardware.
        static let wheelPress: UInt8 = 3
        static let trackFirst: UInt8 = 40, trackLast: UInt8 = 43
    }

    private var shiftHeld = false

    // MARK: - Pad bank
    //
    // The XL's grid is 8×8 and the Move's is 4×8, so the Move shows FOUR of the
    // XL's eight rows and **Shift + Up/Down** pages between them. (The bank sits
    // under Shift so the bare arrows can stay the XL's +/− — a control that is
    // 1:1 can mirror its LED from the panel, and one that isn't cannot.) Which
    // half is showing is not cosmetic — it changes what every pad means:
    //
    //   * SESSION — tracks 1–4 (upper) or 5–8 (lower). Columns are the 8 scenes.
    //   * NOTE    — the melodic grid's upper or lower two octaves.
    //   * DRUM    — locked to the LOWER bank, because the XL's drum layout only
    //               ever uses the bottom 4 rows (the top 4 are inert). That makes
    //               the Move's 32 pads an EXACT match for the drum surface, which
    //               is the one place the two instruments are identical.
    //
    // Row 0 is the TOP row in the XL's pad indexing; Move note 68 is the BOTTOM
    // -left pad, so the row order inverts on the way across.
    private static let rows = 4, cols = 8

    /// Index of the XL row shown on the Move's TOP row: 0 = upper half, 4 = lower.
    private var bankTop = 4
    private var effectiveBankTop: Int { (brain?.drumPadLayout ?? false) ? 4 : bankTop }

    private func setBank(_ top: Int) {
        let clamped = max(0, min(4, top))
        guard clamped != bankTop else { return }
        bankTop = clamped
        lastPad.removeAll()      // every pad's meaning changed — force a repaint
        brain?.showOverlay("PAD BANK", clamped == 0 ? 1 : 0.5,
                           clamped == 0 ? "ROWS 1-4" : "ROWS 5-8")
        refresh()
    }

    /// Move pad note → the XL's 0…63 pad index, or nil if it isn't a pad.
    private func padIndex(_ note: UInt8) -> Int? {
        guard Self.padRange.contains(note) else { return nil }
        let offset = Int(note - Self.padLow)
        let rowFromBottom = offset / Self.cols, col = offset % Self.cols
        let xlRow = effectiveBankTop + (Self.rows - 1 - rowFromBottom)
        return xlRow * 8 + col
    }

    /// Inverse of `padIndex` — nil when that XL row isn't in the showing bank.
    private func note(forPad index: Int) -> UInt8? {
        let xlRow = index / 8, col = index % 8
        let rowInBank = xlRow - effectiveBankTop
        guard (0..<Self.rows).contains(rowInBank) else { return nil }
        let rowFromBottom = Self.rows - 1 - rowInBank
        return Self.padLow + UInt8(rowFromBottom * Self.cols + col)
    }

    // MARK: - Port claiming
    //
    // Live + User emit identical traffic, so exactly one port may drive the app.
    // Matching on the NAME is not portable (iOS and macOS name USB MIDI ports
    // differently), so the first Move port to actually say something wins.
    private var claimedSource: String?

    func claims(source: String) -> Bool {
        if let claimed = claimedSource { return claimed == source }
        claimedSource = source
        return true
    }

    // MARK: - Connect

    func connectIfPresent() {
        let present = midi.sourceNames.contains { Self.matches($0) }
        if present {
            if !connected {
                connected = true
                claimedSource = nil          // replug may enumerate ports in a new order
                lastPad.removeAll(); lastCC.removeAll()
                brain?.surfaceChanged("MOVE", connected: true)
                bootSplash()
                startKeepAlive()
            }
            refresh()
        } else if connected {
            brain?.releaseModifiers()        // unplug mid-hold must not strand state
            connected = false
            claimedSource = nil
            shiftHeld = false
            stopKeepAlive()
            lastPad.removeAll(); lastCC.removeAll()
            brain?.surfaceChanged("MOVE", connected: false)
        }
    }

    // MARK: - Keep-alive
    //
    // **The Move clears its own LEDs after a few seconds of host silence** — in
    // Live control mode it expects the host to keep painting the surface, and
    // Live does. We do not: `refresh()` is driven off the Brain's state changes
    // (`refreshLeds`), which don't fire at all while the app sits idle, and even
    // when they do the per-LED diff cache suppresses anything that hasn't
    // changed. So the surface lit up correctly on connect and then went dark,
    // and only whatever the next state change touched came back — briefly,
    // until that timed out too.
    //
    // The fix is to re-assert the whole frame on a timer. The diff cache is
    // dropped first, because its entire premise — "the device still shows what
    // we last sent" — is what turned out to be false.
    private var keepAlive: DispatchSourceTimer?

    private func startKeepAlive() {
        stopKeepAlive()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.connected else { return }
            self.lastPad.removeAll(); self.lastCC.removeAll()
            self.refresh()
        }
        timer.resume()
        keepAlive = timer
    }

    private func stopKeepAlive() {
        keepAlive?.cancel()
        keepAlive = nil
    }

    /// Sweep the grid once so a successful connection is visible rather than
    /// inferred (the Move gives no other connect feedback — there is no
    /// handshake and its screen is not ours to write).
    private func bootSplash() {
        for i in 0..<32 { send([0x90, Self.padLow + UInt8(i), 41]) }   // 41 = white
        lastPad.removeAll()
    }

    func powerDark() {
        guard connected else { return }
        stopKeepAlive()          // a dark panel must STAY dark, not get repainted
        for n in Self.padLow...Self.padHigh { send([0x90, n, 0]) }
        for n in Self.seqRow { send([0x90, n, 0]) }
        for cc in Self.buttonCCs { send([0xB0, cc, 0]) }
        lastPad.removeAll(); lastCC.removeAll()
    }

    // MARK: - Input

    func handle(_ message: MIDIMessage, source: String) {
        guard connected, claims(source: source), let brain, brain.poweredOn else { return }
        switch message {
        case let .noteOn(note, velocity, ch) where ch == 0:
            if Self.touchNotes.contains(note) {
                if note == 9 { brain.wheelTouch(down: velocity > 0) }
                else { brain.encoderTouch(Int(note), down: velocity > 0) }
                return
            }
            if Self.seqRow.contains(note) { brain.step(Int(note - Self.seqRow.lowerBound), down: true); return }
            if let idx = padIndex(note) { brain.pad(idx, down: true, velocity: max(1, Int(velocity))) }
        case let .noteOff(note, ch) where ch == 0:
            if Self.touchNotes.contains(note) {
                if note == 9 { brain.wheelTouch(down: false) }
                else { brain.encoderTouch(Int(note), down: false) }
                return
            }
            if Self.seqRow.contains(note) { brain.step(Int(note - Self.seqRow.lowerBound), down: false); return }
            if let idx = padIndex(note) { brain.pad(idx, down: false) }
        case let .controlChange(cc, value, ch) where ch == 0:
            handleCC(cc, value)
        default:
            break
        }
    }

    private func handleCC(_ cc: UInt8, _ value: UInt8) {
        guard let brain else { return }

        // Relative controls first — their value is a delta, not a button state.
        if cc == Self.wheelCC {
            let d = Self.decodeRelative(value)
            if d != 0 { brain.wheel(delta: d) }
            return
        }
        if Self.encoderCCs.contains(cc) {
            let d = Self.decodeRelative(value)
            guard d != 0 else { return }
            let index = Int(cc - Self.encoderCCs.lowerBound)
            // 9 encoders, and the XL's deck is 8 params + volume — the ninth
            // (the Move's own volume knob position) drives the volume encoder.
            if index == 8 { brain.volume(delta: d) } else { brain.encoder(index, delta: d) }
            return
        }

        let down = value > 0

        // Track buttons: the Move has four, the XL has eight tracks — Shift
        // reaches the upper half.
        if (B.trackFirst...B.trackLast).contains(cc) {
            guard down else { return }
            let t = Int(cc - B.trackFirst) + (shiftHeld ? 4 : 0)
            brain.button("track\(t + 1)", down: true)
            brain.button("track\(t + 1)", down: false)
            return
        }

        switch cc {
        case B.shift:
            shiftHeld = down
            brain.button("shift", down: down)
        case B.play:     brain.button("play", down: down)
        case B.rec:      brain.button("record", down: down)
        case B.loop:     brain.button("loop", down: down)
        case B.mute:     brain.button("mute", down: down)
        case B.copy:     brain.button("copy", down: down)
        case B.delete:   brain.button("delete", down: down)
        case B.undo:     brain.button("undo", down: down)
        case B.capture:  brain.button("capture", down: down)
        case B.sampling: brain.button("sample", down: down)
        case B.left:     brain.button("left", down: down)
        case B.right:    brain.button("right", down: down)
        // Up/Down ARE the XL's +/− — a straight 1:1 map, so their LEDs can mirror
        // the panel's. The pad bank lives on Shift+them (see setBank).
        case B.up:
            if shiftHeld { if down { setBank(0) } } else { brain.button("plus", down: down) }
        case B.down:
            if shiftHeld { if down { setBank(4) } } else { brain.button("minus", down: down) }
        // Menu is the mode key: tap cycles session/note (and HOLD previews the
        // other mode, which the Brain handles off the same press); Shift+Menu is
        // Back, since the Move has no separate Back in the published table.
        case B.menu:
            brain.button(shiftHeld ? "back" : "note", down: down)
        case B.wheelPress:
            if down { brain.button("wheelPress", down: true); brain.button("wheelPress", down: false) }
        default:
            unknownCC(cc, value)
        }
    }

    /// Surface any button that isn't in the published table, so an unlabelled
    /// control can be identified in one hardware session instead of a guess.
    /// (CC 3 and 40–43 are already bound on assumption; anything else lands here.)
    private var lastUnknown: (cc: UInt8, at: Date)?
    private func unknownCC(_ cc: UInt8, _ value: UInt8) {
        guard value > 0 else { return }
        if let last = lastUnknown, last.cc == cc, Date().timeIntervalSince(last.at) < 1.5 { return }
        lastUnknown = (cc, Date())
        brain?.showOverlay("MOVE", 0, "UNMAPPED CC \(cc)")
    }

    /// Relative two's-complement: 1…63 clockwise, 127…65 counter-clockwise.
    static func decodeRelative(_ value: UInt8) -> Int {
        if value == 0 || value == 64 { return 0 }
        return value < 64 ? Int(value) : Int(value) - 128
    }

    // MARK: - Feedback

    private var lastPad: [UInt8: UInt8] = [:]
    private var lastCC: [UInt8: UInt8] = [:]

    /// Move button CC → the XL button whose lit state it mirrors. Every entry is
    /// a 1:1 control map, so the LED can be taken verbatim; Up/Down carry the
    /// XL's +/− here, and the pad bank rides Shift on them precisely so these
    /// stay honest.
    private static let ledMirror: [(UInt8, String)] = [
        (B.play, "play"), (B.rec, "record"), (B.loop, "loop"), (B.mute, "mute"),
        (B.copy, "copy"), (B.delete, "delete"), (B.undo, "undo"),
        (B.capture, "capture"), (B.sampling, "sample"), (B.shift, "shift"),
        (B.left, "left"), (B.right, "right"),
        (B.up, "plus"), (B.down, "minus"), (B.menu, "note"),
    ]

    private static let buttonCCs: [UInt8] = [
        B.shift, B.menu, B.capture, B.down, B.up, B.undo, B.loop, B.copy,
        B.left, B.right, B.play, B.rec, B.mute, B.sampling, B.delete,
        B.trackFirst, B.trackFirst + 1, B.trackFirst + 2, B.trackLast,
    ]

    private var wasSweeping = false

    func refresh() {
        guard connected, let brain, brain.poweredOn else { return }
        // Powering back on restarts the repaint timer that powerDark stopped.
        if keepAlive == nil { startKeepAlive() }

        // Setup → MOVE PAL hands the grid to the palette probe (see below).
        let sweep = brain.movePaletteSweep
        if wasSweeping != (sweep != nil) {
            wasSweeping = sweep != nil
            lastPad.removeAll()          // the grid's meaning changed entirely
        }
        if let base = sweep {
            paletteSweep(base: base)
        } else {
            // Pads — hue index from the XL's own frame.
            for i in 0..<64 {
                guard let n = note(forPad: i) else { continue }
                let rgb = brain.noteColors[Brain.padNote(i)] ?? .zero
                light(n, Self.colorIndex(for: rgb))
            }
        }
        // Step row — a UI element, so BRIGHTNESS on its own fixed hue. This
        // reads correctly without the pad palette: bright = playhead/selected,
        // mid = a note, dark = empty.
        for i in 0..<16 {
            let rgb = brain.noteColors[Brain.stepNote(i)] ?? .zero
            light(Self.seqRow.lowerBound + UInt8(i), Self.brightness(rgb))
        }
        // Buttons — every one of these is a straight mirror of the level the
        // Brain publishes for its OWN panel, so a button on the Move and the
        // same button on screen are always lit the same. `ccLeds` is the single
        // source of truth for both (the on-screen FunctionButton reads it too),
        // which is what keeps them from drifting apart.
        for (cc, id) in Self.ledMirror {
            setCC(cc, Self.buttonLevel(brain.ccLeds[Brain.buttonCC[id] ?? -1] ?? 0))
        }
        // Track buttons follow the bank, so the four lit buttons are always the
        // four tracks whose clips are on the grid.
        // Track buttons — the four vertical buttons left of the grid. Unlike the
        // transport row these are RGB on the real instrument (they carry the
        // track's colour), so they take a palette HUE INDEX like a pad, not a
        // brightness. Sending a brightness here left them dark.
        //
        // Hue can't also encode selection, so the selected track goes WHITE —
        // the XL's own convention for "this is the one you're editing".
        for i in 0..<4 {
            let t = effectiveBankTop + i
            let selected = t == brain.songInfo.selectedTrack
            let rgb = Brain.trackColors[t]
            setCC(B.trackFirst + UInt8(i), selected ? 41 : Self.colorIndex(for: rgb))
        }
    }

    /// Panel LED level → Move button brightness.
    ///
    /// A button on the Move should **never go dark while it does something** —
    /// an unlit button reads as "this control is dead", and on a surface with no
    /// screen of its own that is the only thing telling you the panel is live.
    /// The XL's own levels bottom out around 8–24, which is a barely-visible
    /// hint on screen but reads as OFF on the hardware, so the floor is lifted
    /// and the range quantised to three steps that are unmistakable at a glance:
    /// resting glow → available → in use.
    private static func buttonLevel(_ panel: Int) -> UInt8 {
        switch panel {
        case ..<30: return 26     // lit, at rest
        case ..<80: return 70     // this would do something right now
        default:    return 127    // held / playing / armed / active
        }
    }

    // MARK: - Palette probe
    //
    // The pad palette above was decoded by sampling only every 4th velocity
    // (1, 5, 9 … 125), which leaves **96 of the 128 indices never looked at** —
    // and the unsampled 33–61 band is where the pastels live, which is exactly
    // what the XL's track colours are. So the nearest match for a pastel is
    // currently a saturated hue or white, and the grid reads wrong.
    //
    // Setup → MOVE PAL lights the 32 pads with 32 CONSECUTIVE indices (the wheel
    // steps the base through 0/32/64/96, covering all 128) so the real colours
    // can be read off the hardware and the table filled in properly. Pads run in
    // reading order — base+0 at TOP-left — so a photograph maps straight onto
    // the numbers.

    private func paletteSweep(base: Int) {
        for i in 0..<32 {
            let rowFromTop = i / Self.cols, col = i % Self.cols
            let n = Self.padLow + UInt8((Self.rows - 1 - rowFromTop) * Self.cols + col)
            let idx = base + i
            light(n, idx <= 127 ? UInt8(idx) : 0)
        }
    }

    private func light(_ note: UInt8, _ velocity: UInt8) {
        if lastPad[note] != velocity { send([0x90, note, velocity]); lastPad[note] = velocity }
    }

    private func setCC(_ cc: UInt8, _ value: UInt8) {
        if lastCC[cc] != value { send([0xB0, cc, value]); lastCC[cc] = value }
    }

    /// Perceived luminance → a 0…127 brightness for the UI-element LEDs.
    private static func brightness(_ c: SIMD3<Double>) -> UInt8 {
        let l = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        return UInt8(max(0, min(127, l * 127)))
    }

    /// The Move's pad palette. The velocity byte is a **hue index, not a
    /// brightness** — Ableton publish no table, so these were measured on the
    /// hardware by lighting all 32 pads with velocities 1, 5, 9 … 125 and reading
    /// the result off. The 33–61 band is mostly whites/pastels, 97–125 blues and
    /// purples. Eyeballed sRGB approximations: good for nearest-match, not
    /// authoritative.
    private static let palette: [(idx: UInt8, r: Double, g: Double, b: Double)] = [
        (1,   255,  40,  60),   // crimson
        (5,   255, 130, 100),   // salmon
        (9,   200, 220,  60),   // yellow-green
        (13,  140, 235, 160),   // mint
        (17,   60, 120, 255),   // blue
        (21,   70, 170, 255),   // azure
        (25,  255,  40, 140),   // magenta
        (29,  255, 170,  30),   // amber
        (41,  245, 240, 230),   // white (warm — reads cream on the pads)
        (69,  240, 110,  30),   // orange
        (85,   90, 210, 110),   // green
        (93,   60, 220, 210),   // teal
        (109, 170,  90, 230),   // purple
        (125,  40,  90, 255),   // vivid blue
    ]

    /// The palette normalised to full brightness — see `colorIndex`.
    private static let normalizedPalette: [(idx: UInt8, r: Double, g: Double, b: Double)] =
        palette.map { p in
            let s = 255.0 / max(p.r, max(p.g, p.b))
            return (p.idx, p.r * s, p.g * s, p.b * s)
        }

    /// Nearest palette hue for one of the XL's 0…1 RGB pad colours.
    ///
    /// **Brightness is normalised away before matching, and that is the whole
    /// trick.** The XL encodes a great deal of meaning in brightness — an
    /// unselected track is its colour at 0.35, a soft step at 0.55, a pre-loop
    /// bar dimmer still — but the Move's palette is hue-only with no dim
    /// variants. Matching the dimmed RGB *directly* against a table of full
    /// -brightness colours is a category error: every dimmed colour sits near
    /// black, where the distances between candidate hues collapse, so it lands
    /// on an essentially arbitrary entry. Scaling both sides up so their peak
    /// channel is 255 compares the ratio between the channels — the hue and
    /// saturation, which is exactly what the palette can express.
    ///
    /// Near-black still maps to OFF: a colour the XL draws as a faint hint would
    /// otherwise light at full intensity and swamp the real content.
    static func colorIndex(for c: SIMD3<Double>) -> UInt8 {
        let peak = max(c.x, max(c.y, c.z))
        guard peak >= 0.05 else { return 0 }
        let s = 255.0 / peak
        let (r, g, b) = (c.x * s, c.y * s, c.z * s)
        var best: UInt8 = 41, bestD = Double.greatestFiniteMagnitude
        for p in normalizedPalette {
            // Luminance-weighted so greys land on white instead of a random hue.
            let d = 2 * (p.r - r) * (p.r - r) + 4 * (p.g - g) * (p.g - g) + 3 * (p.b - b) * (p.b - b)
            if d < bestD { bestD = d; best = p.idx }
        }
        return best
    }
}
