// Why: a caller embedding a synchronous worker may supply its own Io
// implementation. In that case TryThread completes inline.
// What: the no-I/O series backend. Keep the context and dispatch table
// local to this invocation.
// How: the table supplies no OS operations. Confirm that it still refers
// to this invocation, that a library heap was never acquired, and that
// the caller retains its task identity after the inline worker.

import std.runtime
import std.raw

export Inline(const body: fn(Io)): bool {
    var tag: u8 = 1
    table := runtime.InertTable
    unsafe "the table and tag live until release, no borrow escapes and the callback joins before release" {
        host := runtime.ForeignIo(raw.OfMut(mut tag), &table)
        defer host.Release()
        io := host.Io()
        if raw.Addr(runtime.ForeignContext(io)) != raw.Addr(raw.OfMut(mut tag)) {
            return false
        }
        if runtime.LibraryHeap().IsSome() || runtime.TaskIo().IsNone() {
            return false
        }
        before := runtime.ThreadId()
        body(io)
        if before != runtime.ThreadId() || runtime.TaskIo().IsNone() {
            return false
        }
        return true
    }
}
