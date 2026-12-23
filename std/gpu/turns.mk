// Why: a writer and a reader on two tasks pass a fixed set of buffers to and
// fro. Neither may ever wait for the other, and no buffer may be written by one
// while the other reads it.
//
// What: Turns, one atomic word with who has which buffer, and its steps:
// Target, Publish, Return, Latest, Open, Shut, EndWriter, WriterEnded.
//
// How: three buffers are enough. The writer has at most one and the reader at
// most two, the one it uses and the one its GPU has not finished with, and it
// takes a second only by giving up the use of the first. So when the writer
// needs a buffer, either one is free or the newest content is still unread,
// and then the writer takes that one back: its next content replaces it.
// Every step is one compare-exchange, so a step sees all of the last one's
// memory.

import std.gpu.vk

/// How many buffers of a shared buffer take turns: their indices are 0 to
/// SharedTurns - 1.
export const SharedTurns: int = 3

// Who has a buffer: two bits for each at the bottom of the word.
const TurnFree: u64 = 0
const TurnWriter: u64 = 1
const TurnNewest: u64 = 2
const TurnReader: u64 = 3

// Then the index of the last content published, as long as its buffer still
// holds it, or NoTurn.
const LastShift: u64 = 6
const NoTurn: u64 = 3

const TurnReaderOpen: u64 = 1 << 8
const TurnWriterEnded: u64 = 1 << 9

// The number of contents published takes the rest: more than any run has.
const CountShift: u64 = 10

// One handle on the word. Each end has one, and so has the key.
linear struct Turns {
    word: vk.SharedWord
}

Turns.New(): OutOfMemory!Turns {
    return Turns(word: try vk.SharedWord.New(NoTurn << LastShift))
}

Turns.Clone(&self): Turns {
    return Turns(word: self.word.Clone())
}

Turns.Free(self) {
    Turns(word) := self
    word.Free()
}

OwnerOf(w: u64, i: int): u64 {
    return (w >> Cast[u64](2 * i)) & 3
}

WithOwner(w: u64, i: int, owner: u64): u64 {
    at := Cast[u64](2 * i)
    return (w & ~(u64(3) << at)) | (owner << at)
}

LastOf(w: u64): u64 {
    return (w >> LastShift) & 3
}

WithLast(w: u64, last: u64): u64 {
    return (w & ~(u64(3) << LastShift)) | (last << LastShift)
}

FindOwner(w: u64, owner: u64): ?int {
    for i in 0..SharedTurns {
        if OwnerOf(w, i) == owner {
            return some(i)
        }
    }
    return none
}

// A buffer for the writer, which must have none.
Turns.Target(&self): int {
    for {
        w := self.word.Ref().Load()
        (i, next) := match FindOwner(w, TurnFree) {
            some(i) { (i, next: WithOwner(w, i, TurnWriter)) }
            none {
                i := FindOwner(w, TurnNewest).Must()
                (i, next: WithLast(WithOwner(w, i, TurnWriter), NoTurn))
            }
        }
        if self.word.Ref().Cas(w, next) {
            return i
        }
    }
}

// Makes the writer's buffer i the newest content and returns its number,
// counted from 1.
Turns.Publish(&self, i: int): u64 {
    for {
        w := self.word.Ref().Load()
        var next := match FindOwner(w, TurnNewest) {
            some(old) { WithOwner(w, old, TurnFree) }
            none { w }
        }
        next = WithLast(WithOwner(next, i, TurnNewest), Cast[u64](i)) + (1 << CountShift)
        if self.word.Ref().Cas(w, next) {
            return next >> CountShift
        }
    }
}

// The newest content for the reader, which must have at most one buffer.
Turns.Latest(&self): ?(index: int, number: u64) {
    for {
        w := self.word.Ref().Load()
        i := FindOwner(w, TurnNewest) else return none
        if self.word.Ref().Cas(w, WithOwner(w, i, TurnReader)) {
            return some((index: i, number: w >> CountShift))
        }
    }
}

// Gives the reader's buffer i back. The last content stays the newest.
Turns.Return(&self, i: int) {
    for {
        w := self.word.Ref().Load()
        owner := if LastOf(w) == Cast[u64](i) { TurnNewest } else { TurnFree }
        if self.word.Ref().Cas(w, WithOwner(w, i, owner)) {
            return
        }
    }
}

// Whether the caller is the reader now: there is one at a time.
Turns.Open(&self): bool {
    for {
        w := self.word.Ref().Load()
        if (w & TurnReaderOpen) != 0 {
            return false
        }
        if self.word.Ref().Cas(w, w | TurnReaderOpen) {
            return true
        }
    }
}

// Ends the reader, which has given everything back.
Turns.Shut(&self) {
    for {
        w := self.word.Ref().Load()
        if self.word.Ref().Cas(w, w & ~TurnReaderOpen) {
            return
        }
    }
}

Turns.EndWriter(&self) {
    for {
        w := self.word.Ref().Load()
        if self.word.Ref().Cas(w, w | TurnWriterEnded) {
            return
        }
    }
}

Turns.WriterEnded(&self): bool {
    return (self.word.Ref().Load() & TurnWriterEnded) != 0
}
