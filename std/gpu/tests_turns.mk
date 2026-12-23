// Why: a wrong step in the turns hands a buffer to both ends, which shows as
// a torn picture once in a long while, if at all.
//
// What: every state that the two ends can bring Turns into, checked step by
// step, and two tasks that pass words to and fro as fast as they can.
//
// How: the walk keeps, beside the word, what each end holds and which content
// lies in each buffer, and takes every step that the ends' rules allow from
// every state it reaches.

import std.raw

struct TurnState {
    word: u64
    // What each end holds, or -1.
    target: int
    current: int
    previous: int
    // The number of the content in each buffer; 0 once the writer may have
    // written over it.
    content: [3]u64
    // The numbers the reader was told for what it holds.
    current_number: u64
    previous_number: u64
}

// Which state this is, whatever the numbers are.
TurnState.Key(&self): int {
    var key := self.word & ((1 << CountShift) - 1)
    for i in [self.target, self.current, self.previous] {
        key = (key << 2) | Cast[u64](i + 1)
    }
    for i in 0..SharedTurns {
        key = (key << 1) | if self.content[i] != 0 { u64(1) } else { 0 }
    }
    return Cast[int](key)
}

TurnState.Check(&self) {
    w := self.word
    var newest := 0
    for i in 0..SharedTurns {
        owner := OwnerOf(w, i)
        Assert((owner == TurnWriter) == (self.target == i))
        Assert((owner == TurnReader) == (self.current == i || self.previous == i))
        if owner == TurnNewest {
            newest += 1
            Assert(self.content[i] == w >> CountShift)
        }
    }
    Assert(newest <= 1)
    if self.current >= 0 {
        Assert(self.content[self.current] == self.current_number)
    }
    if self.previous >= 0 {
        Assert(self.content[self.previous] == self.previous_number)
    }
    last := LastOf(w)
    if last != NoTurn {
        Assert(self.content[Cast[int](last)] == w >> CountShift)
    }
}

const TurnSteps: int = 8

// Takes one step in t, or returns false where the ends' rules do not allow it.
TurnState.Step(mut self, t: &Turns, step: int): bool {
    t.word.Ref().Store(self.word)
    open := (self.word & TurnReaderOpen) != 0
    ended := t.WriterEnded()
    match step {
        0 {
            if self.target >= 0 || ended {
                return false
            }
            self.target = t.Target()
            self.content[self.target] = 0
        }
        1 {
            if self.target < 0 || ended {
                return false
            }
            n := t.Publish(self.target)
            Assert(n == (self.word >> CountShift) + 1)
            self.content[self.target] = n
            self.target = -1
        }
        2 {
            if !open || self.previous >= 0 {
                return false
            }
            got := t.Latest()
            // One published and not taken back is always found.
            Assert(got.IsNone() == FindOwner(self.word, TurnNewest).IsNone())
            if (index, number) := got {
                self.previous = self.current
                self.previous_number = self.current_number
                self.current = index
                self.current_number = number
                Assert(number == self.word >> CountShift)
            }
        }
        3 {
            if self.previous < 0 {
                return false
            }
            t.Return(self.previous)
            self.previous = -1
        }
        4 { Assert(t.Open() != open) }
        5 {
            // A closed reader gives back all it has, in this order.
            if !open {
                return false
            }
            if self.current >= 0 {
                t.Return(self.current)
            }
            if self.previous >= 0 {
                t.Return(self.previous)
            }
            self.current = -1
            self.previous = -1
            t.Shut()
        }
        6 {
            // A target it had then stays its own.
            t.EndWriter()
        }
        _ {
            if !open || self.current >= 0 || self.previous >= 0 {
                return false
            }
            t.Shut()
        }
    }
    self.word = t.word.Ref().Load()
    return true
}

test "turns: in every state each end finds a buffer that the other does not have" (sys: &System) {
    t := try Turns.New()
    defer t.Free()
    seen := try sys.arena.Slice[bool](1 << 19)
    var queue := List[TurnState].New(sys.arena)
    try queue.Push(TurnState(
        word: t.word.Ref().Load(),
        target: -1,
        current: -1,
        previous: -1,
        ..zero
    ))
    var at := 0
    var steps := 0
    for at < queue.Len() {
        for step in 0..TurnSteps {
            var s := queue[at]
            if !s.Step(&t, step) {
                continue
            }
            steps += 1
            s.Check()
            if !seen[s.Key()] {
                seen[s.Key()] = true
                try queue.Push(s)
            }
        }
        at += 1
    }
    // The reader may hold two, and the writer one beside them.
    var all_three := 0
    for i in 0..queue.Len() {
        s := &queue[i]
        if s.target >= 0 && s.current >= 0 && s.previous >= 0 {
            all_three += 1
        }
    }
    Assert(all_three > 0)
    _ = sys.Print("{s} states, {n} steps\n", (s: queue.Len(), n: steps)) else {}
}

const TurnWords: int = 16
const TurnRounds: u64 = 100_000

struct TurnBoard {
    words: [SharedTurns][TurnWords]raw.Atomic[u64]
}

WriteTurns(turns: &Turns, b: &TurnBoard) {
    for n in 1..TurnRounds + 1 {
        i := turns.Target()
        for k in 0..TurnWords {
            b.words[i][k].Store(n)
        }
        Assert(turns.Publish(i) == n)
    }
}

ReadTurns(turns: &Turns, b: &TurnBoard) {
    var held := -1
    var seen: u64 = 0
    var taken := 0
    for seen < TurnRounds {
        if (index, number) := turns.Latest() {
            Assert(number > seen)
            for k in 0..TurnWords {
                Assert(b.words[index][k].Load() == number)
            }
            if held >= 0 {
                // The writer has not touched it as long as it was held.
                Assert(b.words[held][0].Load() == seen)
                turns.Return(held)
            }
            held = index
            seen = number
            taken += 1
        }
    }
    Assert(taken > 0)
}

test "turns: two tasks never meet in one buffer, and the last content arrives" (sys: &System) {
    turns := try Turns.New()
    defer turns.Free()
    board := Zero[TurnBoard]()
    scope s := sys.io.Scope() {
        s.go WriteTurns(&turns, &board)
        s.go ReadTurns(&turns, &board)
    }
}
