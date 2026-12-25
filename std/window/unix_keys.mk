// Why: GLFW key codes identify physical positions and carry separate layout names.
// What: conversion of GLFW key codes and printable names to Key.
// How: contiguous GLFW ranges map into the shared compact key table; the
// current layout maps named ASCII keys into the same public set.

import std.raw

UnixKeyCode(code: i32): Key {
    if code >= 65 && code <= 90 { return KeyFromCode(int(code - 65) + 1) }
    if code >= 48 && code <= 57 { return KeyFromCode(int(code - 48) + 27) }
    if code >= 290 && code <= 301 { return KeyFromCode(int(code - 290) + 54) }
    if code >= 320 && code <= 329 { return KeyFromCode(int(code - 320) + 86) }
    match code {
        32 { return .Space }
        39 { return .Quote }
        44 { return .Comma }
        45 { return .Minus }
        46 { return .Period }
        47 { return .Slash }
        59 { return .Semicolon }
        61 { return .Equal }
        91 { return .BracketLeft }
        92 { return .Backslash }
        93 { return .BracketRight }
        96 { return .Backquote }
        161 { return .IntlBackslash }
        162 { return .IntlBackslash }
        256 { return .Escape }
        257 { return .Enter }
        258 { return .Tab }
        259 { return .Backspace }
        260 { return .Insert }
        261 { return .Delete }
        262 { return .ArrowRight }
        263 { return .ArrowLeft }
        264 { return .ArrowDown }
        265 { return .ArrowUp }
        266 { return .PageUp }
        267 { return .PageDown }
        268 { return .Home }
        269 { return .End }
        280 { return .CapsLock }
        281 { return .ScrollLock }
        282 { return .NumLock }
        283 { return .PrintScreen }
        284 { return .Pause }
        330 { return .NumpadDecimal }
        331 { return .NumpadDivide }
        332 { return .NumpadMultiply }
        333 { return .NumpadSubtract }
        334 { return .NumpadAdd }
        335 { return .NumpadEnter }
        340 { return .ShiftLeft }
        341 { return .ControlLeft }
        342 { return .AltLeft }
        343 { return .MetaLeft }
        344 { return .ShiftRight }
        345 { return .ControlRight }
        346 { return .AltRight }
        347 { return .MetaRight }
        348 { return .ContextMenu }
        _ { return .Unknown }
    }
}

UnixKeyLayout(key: Key, code: i32, scancode: i32): Key {
    if code >= 256 || (code == -1 && scancode < 0) { return key }
    unsafe "glfwGetKeyName returns a NUL-terminated name valid on the owner until the next event poll" {
        p := (*Glfw()).get_key_name(code, scancode)
        if raw.IsNull(p) { return key }
        c := raw.Read(p)
        if c >= 0x80 || raw.Read(raw.Offset(p, 1)) != 0 { return .Unknown }
        upper := if c >= b'a' && c <= b'z' { c - 32 } else { c }
        return UnixKeyCode(i32(upper))
    }
}
