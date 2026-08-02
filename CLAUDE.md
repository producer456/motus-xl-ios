# CLAUDE.md — resume notes

Pickup notes for continuing Motus XL. Read this first.

## ▶ Ableton Move control surface — IN PROGRESS (2026-08-01)

`Sources/MIDI/MoveDriver.swift`. Put the Move into **Ableton Live control mode on the
device itself**, plug USB-C into the iPad, done. There is **no handshake** (unlike the
Novation units) and **nothing is installed on the Move** — it stays 100% stock. The
protocol and the pad palette came from the Aram driver (`auseq-4.0` /
`aram-workstation`, `Sources/MIDI/MoveDriver.swift`); fixes worth carrying back there
are noted below.

The Move is the instrument this app is modelled on, so the map is 1:1 everywhere
except the grid.

| Move | Motus XL |
|---|---|
| Pads, notes 68–99 (68 = **bottom-left**) | the 8×8 grid, four rows at a time — see *Pad bank* |
| Step row, notes 16–31 | the step row, incl. every Shift+Step function |
| Encoders, CC 71–78 | encoders 1–8 · CC **79** = volume |
| Encoder touch, notes 0–8 · wheel touch, note 9 | `encoderTouch` / `wheelTouch` |
| Wheel, CC 14 | the wheel |
| ▲ 55 / ▼ 54 | the XL's **+ / −** · **Shift = pad bank** |
| ◀ 62 / ▶ 63 | left / right |
| ≡ Menu 50 | `note` (mode) · **Shift = `back`** |
| 85 Play · 86 Rec · 58 Loop · 88 Mute · 60 Copy · 119 Delete · 56 Undo · 52 Capture · 118 Sampling · 49 Shift | the XL's same-named buttons |

**Pad bank.** The Move is 4×8 and the XL is 8×8, so the Move shows four of the eight
rows and Shift+▲▼ pages between them. In **drum** mode the bank **locks to the bottom
four rows** — that is the XL's entire drum layout (the top four are inert), so there
the two instruments are pad-for-pad identical. The bank sits under Shift deliberately:
a control that is 1:1 can mirror its LED from the panel, one that isn't cannot.

### Traps already hit (do not reintroduce)

- **Claim ONE port, by FIRST SPEAKER.** The Move exposes four ports and Live + User
  carry **byte-identical** traffic — claiming both double-drives every control. Never
  match on the port *name*: iOS and macOS name USB MIDI ports differently, and on iPad
  the pads arrive on the *Live* port. See `claims(source:)`.
- **The Move blanks its own LEDs after a few seconds of host silence.** It expects the
  host to keep painting the surface (Live does). We didn't: `refresh()` is driven off
  the Brain's state changes, which don't fire while the app idles, and the per-LED diff
  cache suppressed everything unchanged on top of that. Symptom: correct on connect,
  then dark, with only whatever changed coming back briefly. Fixed with a 2 Hz timer
  that **drops the diff cache and re-asserts the whole frame** — the cache's premise
  ("the device still shows what we last sent") is false across the gap.
  **⚠️ Aram has the same diffed-and-silent design and almost certainly the same bug.**
- **Normalise brightness away before matching a colour.** The XL encodes meaning in
  brightness (an unselected track is its colour at 0.35); the Move's palette is
  **hue-only with no dim variants**. Matching dimmed RGB against a full-brightness
  table is a category error — everything dim sits near black where the distances
  between hues collapse, so it lands on an arbitrary entry. Both sides are scaled so
  their peak channel is 255 first. **⚠️ Aram's `colorIndex` still has this bug.**
- **Buttons must not go dark while they still do something.** The XL's resting levels
  (8–24) are a faint on-screen hint but read as OFF on hardware. `buttonLevel` lifts
  the floor and quantises to three steps: 26 resting / 70 available / 127 in use.
- **The four vertical track buttons are RGB, not brightness.** They carry the track's
  colour, so they take a palette **hue index** like a pad; sending a brightness left
  them dark. Selected track = white (41).
- **The OLED is not reachable from a USB host.** Disassembly of the Move's
  `MoveControlModeHandler` shows it parses exactly two SysEx commands and neither
  carries pixel data. The XL's screen stays on the iPad. Driving the Move's screen
  would mean a component running *on* the Move (Schwung shims the `/dev/ablspi0.0` SPI
  mailbox) — out of scope.
- The Move streams **Active Sensing (0xFE)** continuously when idle. Harmless — the
  UMP parser ignores it. Do **not** start sending 0xFE *to* the device unless faster
  than every 300 ms, or its watchdog will reset the surface.

### Open — pick up here

1. **Confirm CC 3 and CC 40–43 on hardware.** Bound on assumption: 40–43 = the four
   vertical track buttons (Shift = tracks 5–8), 3 = the wheel press. Any button not in
   the map announces `UNMAPPED CC n` on the XL's screen, so one pass over the panel
   labels everything. **Test: do the vertical track buttons select tracks?** If yes the
   CCs are right and only the LED encoding was ever wrong.
2. **Finish the pad palette.** It was decoded by sampling every 4th velocity, so
   **96 of the 128 indices have never been looked at** — and the unsampled 33–61 band
   is where the pastels live, which is exactly what the XL's track colours are. So a
   pastel's nearest match is currently a saturated hue or white. **Setup → MOVE PAL**
   (Shift+Step 2, 5th row) lights the 32 pads with 32 consecutive indices, wheel steps
   0/32/64/96, reading order with index 0 at top-left — photograph the four pages and
   fill in `MoveDriver.palette`.
3. **Nothing here is hardware-verified beyond "the lights look right".** Pads, step
   row, encoders, wheel, transport, bank paging, drum-mode lock all need a real pass.
4. Unassigned on the Move: `quantize`, `auview`, `power` (no button spare — quantize is
   reachable as Shift+Step 16 anyway). Pad **aftertouch** and **encoder touch** arrive
   but the XL does nothing with pressure yet.

### Wiring

`Brain` gained `move`, `@Published moveOn`, `drumPadLayout`, `movePaletteSweep`, and
`showOverlay` is now internal. The phone dock engages on `padSurfaceOn` /
`encoderSurfaceOn` (any pad/encoder surface) rather than the Novation flags directly —
the Move counts as both. `-hwsim3` fakes a connected Move for sim layout tests.
Manual: `../motus-xl-manual/index.html`, section `#move`.
