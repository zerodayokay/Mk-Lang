// Why: the owner and its reader need independent view lifetimes.
// What: an additional mapping of the shared object.
// How: borrow the descriptor using the host's portable file interface.

import src.host
import std.vm

export Mirror(region: &vm.SharedRegion): vm.Error!vm.SharedRegion {
    return try host.FileReader(region)
}
