// Why: the owner and reader must be free to close their views separately.
// What: a second view of a section in this process.
// How: duplicate our own handle and transfer only the copy to the view.

import std.net
import std.vm

extern CloseHandle(h: uint): i32

export Mirror(sys: &System, backend: str, region: &vm.SharedRegion): vm.Error!vm.SharedRegion {
    if backend != "mirror" {
        return try Transfer(sys, region, backend == "push")
    }
    pid := net.WinCurrentPid() else fail vm.Unsupported
    duplicate := net.DuplicateHandle(region.Handle(), pid) else fail OutOfMemory
    return try Adopt(duplicate)
}

Adopt(duplicate: uint): vm.Error!vm.SharedRegion {
    unsafe "the duplicate refers to the live local section and transfers exactly once, on a successful adoption" {
        result := vm.SharedRegion.FromHandle(duplicate) else e {
            _ = CloseHandle(duplicate)
            fail e
        }
        return result
    }
}
