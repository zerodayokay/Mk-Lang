// Why: a container, its launch and its supervision share a handful of
// Windows conventions, and each of them is easy to get subtly wrong.
//
// What: Handle, and the private helpers that fetch the last error, make
// terminated UTF-16 and look up a function by name.
//
// How: c.windows declares what windows.h does. The few functions in other
// headers are looked up in their system DLL and called by address.

import c.windows
import src.confine.record
import std.dl
import std.raw
import std.text

const ErrorModNotFound: i64 = 126
const ErrorProcNotFound: i64 = 127

// Handle closes its kernel handle once, on every path that does not Take it.
linear struct Handle {
    value: uint
}

Handle.Close(self) {
    Handle(value) := self
    CloseRaw(value)
}

Handle.Take(self): uint {
    Handle(value) := self
    return value
}

CloseRaw(h: uint) {
    if h != 0 {
        unsafe "kernel32; the caller owns h and does not use it again" {
            _ = windows.CloseHandle(raw.FromAddr[void](h))
        }
    }
}

Address(h: uint): *void {
    unsafe "a kernel handle travels as an opaque address and is never dereferenced" {
        return raw.FromAddr[void](h)
    }
}

LastError(): i64 {
    unsafe "kernel32; reads the calling thread's own error slot" {
        return i64(windows.GetLastError())
    }
}

// HresultCode is the Win32 error an HRESULT wraps (FACILITY_WIN32, 7), else
// the HRESULT's 32 bits.
HresultCode(hr: i32): i64 {
    bits := Trunc[u32](hr)
    return i64(if bits >> 16 == 0x8007 { bits & 0xFFFF } else { bits })
}

// Wide is s as NUL-terminated UTF-16 in a. Callers refuse an embedded NUL
// first: one would only shorten the name Windows sees.
Wide(a: &Arena, s: str): OutOfMemory![]u16 from a {
    units := try text.ToUtf16(a, s)
    out := try a.Slice[u16](units.Len() + 1)
    (mut out[0..units.Len()]).CopyFrom(units)
    out[units.Len()] = 0
    return out[..]
}

// SystemLibrary opens a DLL of System32.
SystemLibrary(io: Io, name: str): record.Failed!dl.Library {
    return dl.Open(io, name, dl.Search.System) else {
        fail record.Failed(code: ErrorModNotFound, op: "LoadLibraryExW")
    }
}

// Function is the address of an export, or none.
Function(lib: &dl.Library, name: str): ?uint {
    symbol := lib.Symbol(name) else return none
    unsafe "the address is only passed on; each caller states its signature" {
        return some(raw.Addr(symbol))
    }
}
