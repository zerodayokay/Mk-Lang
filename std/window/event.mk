// Why: input arrives as timestamped events in order, with motion coalesced
// and key, button, touch-edge and IME events preserved.
// What: Event, EventKind, TouchPhase, MonitorInfo, Mods, Button and compact
// ring encoding helpers.
// How: plain/view value types matching the public API, with small integer
// mapping helpers for the 32-byte ring representation.

import std.time

/// Phase of a touch contact lifecycle.
export enum TouchPhase {
    Begin
    Move
    End
    Cancel
}

/// Display metrics for the monitor containing a window.
export struct MonitorInfo {
    export dpi: int
    export scale: f32
    export refresh_hz: int
    export width: int
    export height: int
}

/// One event, stamped when the window thread received it.
export view struct Event {
    /// The monotonic clock time.Now reads under the native Io.
    export at: time.Instant
    export kind: EventKind
}

/// What happened.
export enum EventKind {
    CloseRequested
    Resized(width: int, height: int)
    Moved(x: int, y: int)
    ScaleChanged(scale: f32)
    Minimized
    Restored
    Focus(on: bool)
    /// key: by position (the US-layout key at the scancode); layout: the key
    /// the current layout puts there.
    Key(key: Key, layout: Key, scancode: u32, down: bool, repeat: bool, mods: Mods)
    /// One character of text input; never a control character.
    Text(ch: char)
    /// Pointer motion in client physical pixels; id is 0 for the core mouse.
    Pointer(x: f32, y: f32, id: u32)
    /// Button press or release in client physical pixels; id is 0 for the core mouse.
    Button(button: Button, down: bool, x: f32, y: f32, mods: Mods, id: u32)
    /// Touch contact lifecycle update in client physical pixels.
    Touch(phase: TouchPhase, x: f32, y: f32, id: u32)
    /// Active IME preedit text with UTF-8 byte cursor/selection offsets.
    ImePreedit(text: str, cursor_start: int, cursor_end: int)
    /// Committed IME text.
    ImeCommit(text: str)
    /// Wheel notches; fractional from precise touchpads.
    Wheel(dx: f32, dy: f32)
    Hover(inside: bool)
    /// count events were lost because the ring was full: motion, wheel and
    /// hover first; key and button events only once the reserve is full.
    /// Window.Held then gives the held state.
    Dropped(count: int)
}

/// Modifier keys held.
export struct Mods {
    export shift: bool
    export ctrl: bool
    export alt: bool
    export meta: bool
}

/// A mouse button.
export open enum Button {
    Left
    Right
    Middle
    Back
    Forward
}

// TouchPhaseCode maps p to 0..3.
TouchPhaseCode(p: TouchPhase): u8 {
    match p {
        TouchPhase.Begin { return 0 }
        TouchPhase.Move { return 1 }
        TouchPhase.End { return 2 }
        TouchPhase.Cancel { return 3 }
    }
}

// TouchPhaseFromCode maps 0..3 back to TouchPhase (defaults to Cancel on out-of-range).
TouchPhaseFromCode(c: u8): TouchPhase {
    if c == 0 { return .Begin }
    if c == 1 { return .Move }
    if c == 2 { return .End }
    return .Cancel
}

// ButtonCode maps b to 0..4, or 255 for an unknown variant.
ButtonCode(b: Button): int {
    match b {
        Button.Left { return 0 }
        Button.Right { return 1 }
        Button.Middle { return 2 }
        Button.Back { return 3 }
        Button.Forward { return 4 }
        _ { return 255 }
    }
}

// ButtonFromCode maps 0..4 back to Button (defaults to Left).
ButtonFromCode(c: int): Button {
    if c == 1 { return .Right }
    if c == 2 { return .Middle }
    if c == 3 { return .Back }
    if c == 4 { return .Forward }
    return .Left
}
