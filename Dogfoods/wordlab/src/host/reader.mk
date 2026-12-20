// Why: a file passed to a second reader may outlive the first mapping.
// What: acquire a new view through a borrowed file, where supported.
// How: FromFile duplicates the descriptor before this function closes it.
// A Windows section can only be duplicated as a native handle.

import std.vm

export FileReader(region: &vm.SharedRegion): vm.Error!vm.SharedRegion {
    file := try region.AsFile()
    defer file.Abandon()
    unsafe "the file comes from the live anonymous region and this process never truncates its backing storage" {
        return try vm.SharedRegion.FromFile(&file)
    }
}
