// Why: the two ends of a shared buffer are in different tasks, on different
// devices, and either goes first, so what they agree on belongs to neither.
//
// What: SharedWord: New, Clone, Ref and Free.
//
// How: a counted box in the process heap, as sync.Shared is. A sync.Shared
// carries the loan of the heap it came from, which would tie the reader's
// device to the writer's heap; a SharedWord carries none and moves freely.

import std.core
import std.raw
import std.rt

/// One handle on a 64-bit word that any number of tasks change. Linear: end
/// each handle with Free.
export linear struct SharedWord {
    box: *WordBox
}

struct WordBox {
    handles: raw.Atomic[i64]
    word: raw.Atomic[u64]
}

unsafe impl Send for SharedWord {}
unsafe impl Share for SharedWord {}

/// The first handle on a new word of value x.
export SharedWord.New(x: u64): OutOfMemory!SharedWord {
    a := rt.ProcessHeap().Alloc()
    q := core.AllocBytes(a, core.SizeOfT[WordBox](), core.AlignOfT[WordBox]())
    if raw.IsNull(q) {
        fail OutOfMemory
    }
    unsafe "q is a fresh allocation of one WordBox" {
        box := raw.PtrCast[u8, WordBox](q)
        raw.Write(
            box,
            WordBox(handles: raw.Atomic[i64].New(1), word: raw.Atomic[u64].New(x)),
        )
        return SharedWord(box)
    }
}

/// One more handle on the same word.
export SharedWord.Clone(&self): SharedWord {
    unsafe "the box lives as long as this handle" {
        _ = (*self.box).handles.Add(1)
    }
    return SharedWord(box: self.box)
}

/// The word.
export SharedWord.Ref(&self): &raw.Atomic[u64] from self {
    unsafe "the box lives as long as this handle, and only atomics change it" {
        return &(*self.box).word
    }
}

/// Ends this handle; the last one frees the word.
export SharedWord.Free(self) {
    SharedWord(box) := self
    unsafe "the last handle to go frees the box, after every other is done with it" {
        if (*box).handles.Add(-1) != 1 {
            return
        }
        core.FreeBytes(
            rt.ProcessHeap().Alloc(),
            raw.PtrCast[WordBox, u8](box),
            core.SizeOfT[WordBox](),
            core.AlignOfT[WordBox](),
        )
    }
}
