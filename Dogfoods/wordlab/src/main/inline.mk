// Why: inline hosts have no independent dispatch queue.
// What: run the same partitioning algorithm with a synchronous Io.
// How: keep the computation inside the host callback, retaining only
// the two integer results after it returns.

import src.host

Inline(w: Work): Problem!Total {
    var result := Zero[Total]()
    ok := host.Inline(fn(io: Io) {
        result = ThreadSum(io, w, false)
    })
    if !ok {
        fail Disagree
    }
    return result
}
