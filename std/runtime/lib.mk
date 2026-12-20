// Why: a Mk function called from C runs as a new task and needs a way to
// get its Io and, in a library, the process heap.
// What: runtime.TaskIo and LibraryHeap.
// How: ask std.task for the caller's capabilities without starting a runtime.

import std.task

/// The running task's Io, or none off a task. A function called from C
/// runs as a new task of its runtime, so TaskIo gives it the native Io,
/// with which it may wait, sleep and do I/O. O(1); allocates nothing.
export TaskIo(): ?Io {
    return task.CurrentIo()
}

/// Borrows the process heap on a running library task, including a task
/// spawned by an export. Returns none before start, after stop, off a task
/// and in an executable. Asking never starts the runtime.
///
/// The heap is static, as Main's sys.heap is. The borrow keeps no task or
/// runtime alive. Finish scoped work and join every Thread before stopping
/// the library. O(1) and allocation-free.
export LibraryHeap(): ?&Heap {
    return task.LibraryHeap()
}
