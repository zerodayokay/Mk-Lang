// Why: keyboard events must identify physical key positions independently
// of layout, and map OS scancodes and virtual keys consistently.
// What: Key (W3C UI Events physical key codes), KeyCode, KeyFromCode,
// KeyFromScancode (IBM set 1 + E0 extended) and KeyFromVk (Win32 VK).
// How: pure lookup functions over constant code indices and set 1/VK tables.

/// Keys by position, named as W3C UI Events code values are.
export open enum Key {
    Unknown
    KeyA
    KeyB
    KeyC
    KeyD
    KeyE
    KeyF
    KeyG
    KeyH
    KeyI
    KeyJ
    KeyK
    KeyL
    KeyM
    KeyN
    KeyO
    KeyP
    KeyQ
    KeyR
    KeyS
    KeyT
    KeyU
    KeyV
    KeyW
    KeyX
    KeyY
    KeyZ
    Digit0
    Digit1
    Digit2
    Digit3
    Digit4
    Digit5
    Digit6
    Digit7
    Digit8
    Digit9
    Escape
    Enter
    Tab
    Backspace
    Space
    Minus
    Equal
    BracketLeft
    BracketRight
    Backslash
    Semicolon
    Quote
    Backquote
    Comma
    Period
    Slash
    CapsLock
    F1
    F2
    F3
    F4
    F5
    F6
    F7
    F8
    F9
    F10
    F11
    F12
    PrintScreen
    ScrollLock
    Pause
    Insert
    Home
    PageUp
    Delete
    End
    PageDown
    ArrowRight
    ArrowLeft
    ArrowDown
    ArrowUp
    NumLock
    NumpadDivide
    NumpadMultiply
    NumpadSubtract
    NumpadAdd
    NumpadEnter
    NumpadDecimal
    Numpad0
    Numpad1
    Numpad2
    Numpad3
    Numpad4
    Numpad5
    Numpad6
    Numpad7
    Numpad8
    Numpad9
    IntlBackslash
    ContextMenu
    ShiftLeft
    ShiftRight
    ControlLeft
    ControlRight
    AltLeft
    AltRight
    MetaLeft
    MetaRight
}

// KeyCount is the number of named Key variants (0..106).
const KeyCount = 107

// KeyCode maps k to its compact index (0..106), or 0 for an unknown variant.
KeyCode(k: Key): int {
    match k {
        Key.Unknown { return 0 }
        Key.KeyA { return 1 }
        Key.KeyB { return 2 }
        Key.KeyC { return 3 }
        Key.KeyD { return 4 }
        Key.KeyE { return 5 }
        Key.KeyF { return 6 }
        Key.KeyG { return 7 }
        Key.KeyH { return 8 }
        Key.KeyI { return 9 }
        Key.KeyJ { return 10 }
        Key.KeyK { return 11 }
        Key.KeyL { return 12 }
        Key.KeyM { return 13 }
        Key.KeyN { return 14 }
        Key.KeyO { return 15 }
        Key.KeyP { return 16 }
        Key.KeyQ { return 17 }
        Key.KeyR { return 18 }
        Key.KeyS { return 19 }
        Key.KeyT { return 20 }
        Key.KeyU { return 21 }
        Key.KeyV { return 22 }
        Key.KeyW { return 23 }
        Key.KeyX { return 24 }
        Key.KeyY { return 25 }
        Key.KeyZ { return 26 }
        Key.Digit0 { return 27 }
        Key.Digit1 { return 28 }
        Key.Digit2 { return 29 }
        Key.Digit3 { return 30 }
        Key.Digit4 { return 31 }
        Key.Digit5 { return 32 }
        Key.Digit6 { return 33 }
        Key.Digit7 { return 34 }
        Key.Digit8 { return 35 }
        Key.Digit9 { return 36 }
        Key.Escape { return 37 }
        Key.Enter { return 38 }
        Key.Tab { return 39 }
        Key.Backspace { return 40 }
        Key.Space { return 41 }
        Key.Minus { return 42 }
        Key.Equal { return 43 }
        Key.BracketLeft { return 44 }
        Key.BracketRight { return 45 }
        Key.Backslash { return 46 }
        Key.Semicolon { return 47 }
        Key.Quote { return 48 }
        Key.Backquote { return 49 }
        Key.Comma { return 50 }
        Key.Period { return 51 }
        Key.Slash { return 52 }
        Key.CapsLock { return 53 }
        Key.F1 { return 54 }
        Key.F2 { return 55 }
        Key.F3 { return 56 }
        Key.F4 { return 57 }
        Key.F5 { return 58 }
        Key.F6 { return 59 }
        Key.F7 { return 60 }
        Key.F8 { return 61 }
        Key.F9 { return 62 }
        Key.F10 { return 63 }
        Key.F11 { return 64 }
        Key.F12 { return 65 }
        Key.PrintScreen { return 66 }
        Key.ScrollLock { return 67 }
        Key.Pause { return 68 }
        Key.Insert { return 69 }
        Key.Home { return 70 }
        Key.PageUp { return 71 }
        Key.Delete { return 72 }
        Key.End { return 73 }
        Key.PageDown { return 74 }
        Key.ArrowRight { return 75 }
        Key.ArrowLeft { return 76 }
        Key.ArrowDown { return 77 }
        Key.ArrowUp { return 78 }
        Key.NumLock { return 79 }
        Key.NumpadDivide { return 80 }
        Key.NumpadMultiply { return 81 }
        Key.NumpadSubtract { return 82 }
        Key.NumpadAdd { return 83 }
        Key.NumpadEnter { return 84 }
        Key.NumpadDecimal { return 85 }
        Key.Numpad0 { return 86 }
        Key.Numpad1 { return 87 }
        Key.Numpad2 { return 88 }
        Key.Numpad3 { return 89 }
        Key.Numpad4 { return 90 }
        Key.Numpad5 { return 91 }
        Key.Numpad6 { return 92 }
        Key.Numpad7 { return 93 }
        Key.Numpad8 { return 94 }
        Key.Numpad9 { return 95 }
        Key.IntlBackslash { return 96 }
        Key.ContextMenu { return 97 }
        Key.ShiftLeft { return 98 }
        Key.ShiftRight { return 99 }
        Key.ControlLeft { return 100 }
        Key.ControlRight { return 101 }
        Key.AltLeft { return 102 }
        Key.AltRight { return 103 }
        Key.MetaLeft { return 104 }
        Key.MetaRight { return 105 }
        _ { return 0 }
    }
}

const KeyList: [106]Key = [
    .Unknown,
    .KeyA, .KeyB, .KeyC, .KeyD, .KeyE, .KeyF, .KeyG,
    .KeyH, .KeyI, .KeyJ, .KeyK, .KeyL, .KeyM, .KeyN,
    .KeyO, .KeyP, .KeyQ, .KeyR, .KeyS, .KeyT, .KeyU,
    .KeyV, .KeyW, .KeyX, .KeyY, .KeyZ,
    .Digit0, .Digit1, .Digit2, .Digit3, .Digit4,
    .Digit5, .Digit6, .Digit7, .Digit8, .Digit9,
    .Escape, .Enter, .Tab, .Backspace, .Space,
    .Minus, .Equal, .BracketLeft, .BracketRight, .Backslash,
    .Semicolon, .Quote, .Backquote, .Comma, .Period, .Slash,
    .CapsLock,
    .F1, .F2, .F3, .F4, .F5, .F6,
    .F7, .F8, .F9, .F10, .F11, .F12,
    .PrintScreen, .ScrollLock, .Pause,
    .Insert, .Home, .PageUp, .Delete, .End, .PageDown,
    .ArrowRight, .ArrowLeft, .ArrowDown, .ArrowUp,
    .NumLock, .NumpadDivide, .NumpadMultiply, .NumpadSubtract,
    .NumpadAdd, .NumpadEnter, .NumpadDecimal,
    .Numpad0, .Numpad1, .Numpad2, .Numpad3, .Numpad4,
    .Numpad5, .Numpad6, .Numpad7, .Numpad8, .Numpad9,
    .IntlBackslash, .ContextMenu,
    .ShiftLeft, .ShiftRight, .ControlLeft, .ControlRight,
    .AltLeft, .AltRight, .MetaLeft, .MetaRight,
]

// KeyFromCode returns the Key for compact index code, or Key.Unknown.
KeyFromCode(code: int): Key {
    if code <= 0 || code >= 106 { return .Unknown }
    return KeyList[code]
}

// KeyFromScancode maps an IBM PC set 1 scancode (0..255) and extended flag
// (bit 24 of Win32 lParam, 0xE0 prefix) to a physical Key.
KeyFromScancode(scancode: u32, extended: bool): Key {
    sc := int(scancode & 0xFF)
    if extended {
        if sc == 0x1C { return .NumpadEnter }
        if sc == 0x1D { return .ControlRight }
        if sc == 0x35 { return .NumpadDivide }
        if sc == 0x37 { return .PrintScreen }
        if sc == 0x38 { return .AltRight }
        if sc == 0x45 { return .NumLock }
        if sc == 0x46 { return .Pause }
        if sc == 0x47 { return .Home }
        if sc == 0x48 { return .ArrowUp }
        if sc == 0x49 { return .PageUp }
        if sc == 0x4B { return .ArrowLeft }
        if sc == 0x4D { return .ArrowRight }
        if sc == 0x4F { return .End }
        if sc == 0x50 { return .ArrowDown }
        if sc == 0x51 { return .PageDown }
        if sc == 0x52 { return .Insert }
        if sc == 0x53 { return .Delete }
        if sc == 0x5B { return .MetaLeft }
        if sc == 0x5C { return .MetaRight }
        if sc == 0x5D { return .ContextMenu }
        return .Unknown
    }
    if sc == 0x01 { return .Escape }
    if sc == 0x02 { return .Digit1 }
    if sc == 0x03 { return .Digit2 }
    if sc == 0x04 { return .Digit3 }
    if sc == 0x05 { return .Digit4 }
    if sc == 0x06 { return .Digit5 }
    if sc == 0x07 { return .Digit6 }
    if sc == 0x08 { return .Digit7 }
    if sc == 0x09 { return .Digit8 }
    if sc == 0x0A { return .Digit9 }
    if sc == 0x0B { return .Digit0 }
    if sc == 0x0C { return .Minus }
    if sc == 0x0D { return .Equal }
    if sc == 0x0E { return .Backspace }
    if sc == 0x0F { return .Tab }
    if sc == 0x10 { return .KeyQ }
    if sc == 0x11 { return .KeyW }
    if sc == 0x12 { return .KeyE }
    if sc == 0x13 { return .KeyR }
    if sc == 0x14 { return .KeyT }
    if sc == 0x15 { return .KeyY }
    if sc == 0x16 { return .KeyU }
    if sc == 0x17 { return .KeyI }
    if sc == 0x18 { return .KeyO }
    if sc == 0x19 { return .KeyP }
    if sc == 0x1A { return .BracketLeft }
    if sc == 0x1B { return .BracketRight }
    if sc == 0x1C { return .Enter }
    if sc == 0x1D { return .ControlLeft }
    if sc == 0x1E { return .KeyA }
    if sc == 0x1F { return .KeyS }
    if sc == 0x20 { return .KeyD }
    if sc == 0x21 { return .KeyF }
    if sc == 0x22 { return .KeyG }
    if sc == 0x23 { return .KeyH }
    if sc == 0x24 { return .KeyJ }
    if sc == 0x25 { return .KeyK }
    if sc == 0x26 { return .KeyL }
    if sc == 0x27 { return .Semicolon }
    if sc == 0x28 { return .Quote }
    if sc == 0x29 { return .Backquote }
    if sc == 0x2A { return .ShiftLeft }
    if sc == 0x2B { return .Backslash }
    if sc == 0x2C { return .KeyZ }
    if sc == 0x2D { return .KeyX }
    if sc == 0x2E { return .KeyC }
    if sc == 0x2F { return .KeyV }
    if sc == 0x30 { return .KeyB }
    if sc == 0x31 { return .KeyN }
    if sc == 0x32 { return .KeyM }
    if sc == 0x33 { return .Comma }
    if sc == 0x34 { return .Period }
    if sc == 0x35 { return .Slash }
    if sc == 0x36 { return .ShiftRight }
    if sc == 0x37 { return .NumpadMultiply }
    if sc == 0x38 { return .AltLeft }
    if sc == 0x39 { return .Space }
    if sc == 0x3A { return .CapsLock }
    if sc == 0x3B { return .F1 }
    if sc == 0x3C { return .F2 }
    if sc == 0x3D { return .F3 }
    if sc == 0x3E { return .F4 }
    if sc == 0x3F { return .F5 }
    if sc == 0x40 { return .F6 }
    if sc == 0x41 { return .F7 }
    if sc == 0x42 { return .F8 }
    if sc == 0x43 { return .F9 }
    if sc == 0x44 { return .F10 }
    if sc == 0x45 { return .Pause }
    if sc == 0x46 { return .ScrollLock }
    if sc == 0x47 { return .Numpad7 }
    if sc == 0x48 { return .Numpad8 }
    if sc == 0x49 { return .Numpad9 }
    if sc == 0x4A { return .NumpadSubtract }
    if sc == 0x4B { return .Numpad4 }
    if sc == 0x4C { return .Numpad5 }
    if sc == 0x4D { return .Numpad6 }
    if sc == 0x4E { return .NumpadAdd }
    if sc == 0x4F { return .Numpad1 }
    if sc == 0x50 { return .Numpad2 }
    if sc == 0x51 { return .Numpad3 }
    if sc == 0x52 { return .Numpad0 }
    if sc == 0x53 { return .NumpadDecimal }
    if sc == 0x56 { return .IntlBackslash }
    if sc == 0x57 { return .F11 }
    if sc == 0x58 { return .F12 }
    return .Unknown
}

// KeyFromVk maps a Win32 virtual-key code (VK_*) to Key for layout-mapped keys.
KeyFromVk(vk: u32): Key {
    if vk >= 0x41 && vk <= 0x5A { return KeyFromCode(1 + int(vk - 0x41)) }
    if vk >= 0x30 && vk <= 0x39 { return KeyFromCode(27 + int(vk - 0x30)) }
    if vk >= 0x60 && vk <= 0x69 { return KeyFromCode(86 + int(vk - 0x60)) }
    if vk >= 0x70 && vk <= 0x7B { return KeyFromCode(54 + int(vk - 0x70)) }
    if vk == 0x08 { return .Backspace }
    if vk == 0x09 { return .Tab }
    if vk == 0x0D { return .Enter }
    if vk == 0x13 { return .Pause }
    if vk == 0x14 { return .CapsLock }
    if vk == 0x1B { return .Escape }
    if vk == 0x20 { return .Space }
    if vk == 0x21 { return .PageUp }
    if vk == 0x22 { return .PageDown }
    if vk == 0x23 { return .End }
    if vk == 0x24 { return .Home }
    if vk == 0x25 { return .ArrowLeft }
    if vk == 0x26 { return .ArrowUp }
    if vk == 0x27 { return .ArrowRight }
    if vk == 0x28 { return .ArrowDown }
    if vk == 0x2C { return .PrintScreen }
    if vk == 0x2D { return .Insert }
    if vk == 0x2E { return .Delete }
    if vk == 0x5B { return .MetaLeft }
    if vk == 0x5C { return .MetaRight }
    if vk == 0x5D { return .ContextMenu }
    if vk == 0x6A { return .NumpadMultiply }
    if vk == 0x6B { return .NumpadAdd }
    if vk == 0x6D { return .NumpadSubtract }
    if vk == 0x6E { return .NumpadDecimal }
    if vk == 0x6F { return .NumpadDivide }
    if vk == 0x90 { return .NumLock }
    if vk == 0x91 { return .ScrollLock }
    if vk == 0xA0 { return .ShiftLeft }
    if vk == 0xA1 { return .ShiftRight }
    if vk == 0xA2 { return .ControlLeft }
    if vk == 0xA3 { return .ControlRight }
    if vk == 0xA4 { return .AltLeft }
    if vk == 0xA5 { return .AltRight }
    if vk == 0xBA { return .Semicolon }
    if vk == 0xBB { return .Equal }
    if vk == 0xBC { return .Comma }
    if vk == 0xBD { return .Minus }
    if vk == 0xBE { return .Period }
    if vk == 0xBF { return .Slash }
    if vk == 0xC0 { return .Backquote }
    if vk == 0xDB { return .BracketLeft }
    if vk == 0xDC { return .Backslash }
    if vk == 0xDD { return .BracketRight }
    if vk == 0xDE { return .Quote }
    if vk == 0xE2 { return .IntlBackslash }
    return .Unknown
}
