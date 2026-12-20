// Why: the owner and its reader need independent view lifetimes.
// What: an additional mapping of the shared object.
// How: borrow the descriptor using the host's portable file interface.

import src.host
import std.vm

export Mirror(sys: &System, backend: str, region: &vm.SharedRegion): vm.Error!vm.SharedRegion {
    _ = sys
    if backend != "mirror" { fail vm.Unsupported }
    return try host.FileReader(region)
}
