// Why: a script that pastes text must replay the same way on every
// desktop. An interactive user can explicitly copy or paste a caption.
// What: a bounded, single-line caption clipboard and an IME anchor.
// How: in headless mode use the local buffer directly. Windowed scripts
// use simulated I/O, for which the native clipboard reports Unsupported.
// Only keyboard shortcuts in draw get the process's native I/O.

import src.doc
import src.script
import std.mem
import std.window

enum Edit {
    Copy
    Paste
}

struct Clipboard {
    bytes: [doc.MaxCaption]u8
    n: int
}

Clipboard.New(): Clipboard {
    return mem.Zeroed[Clipboard]()
}

Clipboard.Local(mut self, d: mut doc.Doc, action: Edit): OutOfMemory!void {
    if action == Edit.Copy {
        self.n = d.caption.Len()
        (mut self.bytes[..self.n]).CopyFrom(d.caption[..])
        return
    }
    try PasteText(d, str.From(self.bytes[..self.n]).Must())
}

// Never paste control characters into a one-line document field.
// Doc.Type enforces the byte limit without splitting a scalar.
PasteText(d: mut doc.Doc, text: str): OutOfMemory!void {
    for ch in text.Scalars() {
        if ch == '\n' || ch == '\r' { break }
        if ch >= ' ' && ch != '\u{7f}' { try d.Type(ch) }
        if d.caption.Len() == doc.MaxCaption { break }
    }
}

// Keep clipboard RPC failures local to the edit. When a desktop is
// temporarily busy the user can retry without losing the drawing.
Clipboard.Apply(
    mut self,
    heap: &Heap,
    io: Io,
    w: &window.Window,
    d: mut doc.Doc,
    action: Edit,
): OutOfMemory!bool {
    if action == Edit.Copy {
        w.SetClipboard(io, d.CaptionText()) else e {
            match e {
                window.Unsupported { try self.Local(d, action) }
                _ { return false }
            }
        }
        return true
    }
    var tmp := try Arena.New(heap)
    defer tmp.Free()
    text := w.GetClipboard(tmp.Alloc(), io) else e {
        match e {
            window.Unsupported {
                try self.Local(d, action)
                return true
            }
            _ { return false }
        }
    }
    try PasteText(d, text)
    return true
}

Shortcut(kind: &window.EventKind): ?Edit {
    match *kind {
        .Key(key, layout: _, scancode: _, down, repeat, mods) {
            if !down || repeat || !mods.ctrl || mods.alt { return none }
            if key == window.Key.KeyC { return some(Edit.Copy) }
            if key == window.Key.KeyV { return some(Edit.Paste) }
        }
        _ {}
    }
    return none
}

ScriptEdit(st: &script.Step): ?Edit {
    match st.kind {
        .Copy { return some(Edit.Copy) }
        .Paste { return some(Edit.Paste) }
        _ { return none }
    }
}

// Captions appear in the title bar. Place the IME candidate list just
// below it, at the left edge of the client area. Re-read the scale on
// each entry into caption mode in case the window changed monitors.
ImeHeight(m: &window.MonitorInfo): int {
    if m.dpi < 48 || m.dpi > 960 { return 18 }
    return (18 * m.dpi + 48) / 96
}

Anchor(w: &window.Window, io: Io) {
    m := w.MonitorInfo(io) else return
    w.SetImeRect(0, 0, 1, ImeHeight(&m)) else {}
}

// SetTitle copies at most 255 bytes. Stop on a UTF-8 boundary and avoid
// growing the document arena with each keystroke.
CaptionTitle(w: &window.Window, d: &doc.Doc, line: int): StepFailed!void {
    prefix := "sketch - ".AsBytes()
    var bytes: [255]u8 = Zero()
    (mut bytes[..prefix.Len()]).CopyFrom(prefix)
    var n := d.caption.Len()
    if n > bytes.Len() - prefix.Len() {
        n = bytes.Len() - prefix.Len()
        for n > 0 && (d.caption[n] & 0xC0) == 0x80 { n -= 1 }
    }
    (mut bytes[prefix.Len()..prefix.Len() + n]).CopyFrom(d.caption[..n])
    text := str.From(bytes[..prefix.Len() + n]).Must()
    w.SetTitle(text) else fail StepFailed(line, msg: "SetTitle failed")
}
