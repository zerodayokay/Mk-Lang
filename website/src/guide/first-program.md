---
description: Build wordfreq, a small command-line tool that reads a file and prints its most common words, one step at a time.
---

# Your first program

Build `wordfreq`, a command-line tool that reads a file and prints its three most common words. For ties, the program compares words by their UTF-8 bytes. Each step gives you a complete program to save and run.

With [Mk installed](./installation), make a new directory and save this text as `poem.txt`.

```text poem.txt
the cat and the dog
saw the bird in the tree
```

## Read the arguments

Save the first program as `step1.mk`. A valid invocation needs one file name. Since `sys.args[0]` is the program's own path, one argument makes the length 2.

```mk
// verdict: ok
export Main(sys: &System): int {
    if sys.args.Len() != 2 {
        sys.PrintErr("usage: wordfreq FILE\n") else {}
        return 2
    }
    path := sys.args[1]
    sys.Print("counting words in {path}\n") else {}
    return 0
}
```

```text
$ mk run step1.mk
usage: wordfreq FILE
$ echo $?
2
$ mk run step1.mk -- poem.txt
counting words in poem.txt
```

- `Main` returns `int` here, and the value is the process's exit status. Status 2 is the usual signal for a usage error.
- `Print` and `PrintErr` can fail, because writing can fail. `else {}` handles a failure by doing nothing. In a `Main` that returns `int` there is no error to pass up, so the failure has to be handled here.
- `{path}` in the format string is a *hole*. It names a value in scope, here the local `path`. An expression goes into a record after the string, as in `sys.Print("{n}\n", (n: xs.Len()))`. The compiler checks that every hole names something and that every field of the record has a hole.

## Read the file

Save this as `step2.mk`. [`std.fs`](/reference/std/fs) reads files. `fs.ReadText` needs storage for the file contents, so give it `sys.arena`, an [arena](./memory#arenas) that lives for the whole program.

```mk
// verdict: ok
import std.fs

export Main(sys: &System): fs.Error|OutOfMemory|WriteError!void {
    if sys.args.Len() != 2 {
        try sys.PrintErr("usage: wordfreq FILE\n")
        return
    }
    text := try fs.ReadText(sys.arena, sys.io, sys.args[1])
    var lines := 0
    var words := 0
    for line in text.Lines() {
        lines += 1
        for _ in line.Words() {
            words += 1
        }
    }
    try sys.Print("{lines} lines, {words} words\n")
}
```

```text
$ mk run step2.mk -- poem.txt
2 lines, 11 words
```

- `fs.Error|OutOfMemory|WriteError!void` is the list of everything `Main` can fail with. Reading can fail with a file-system error or run out of memory, and printing can fail to write. The compiler checks that the list covers every `try` in the body.
- `try` passes an error up. Out of `Main`, an error is printed with the path it took, and the process exits with status 1.
- `fs.ReadText` takes the arena `sys.arena` and the I/O handle `sys.io`. A function can allocate or do I/O only through what its parameters give it.
- `Lines()` and `Words()` return views into `text` without copying its bytes.
- `lines` and `words` change, so they are `var`. `for _ in` ignores each word, because every local must be used.

Try opening a file that does not exist. The error reaches `Main` and the process exits with status 1.

```text
$ mk run step2.mk -- missing.txt
error: fs.NotFound
    at std/fs/fs.mk:18:21
    at std/fs/fs.mk:44:10
    at std/fs/fs.mk:69:10
    at std/fs/fs.mk:96:10
    at step2.mk:9:13
$ echo $?
1
```

The trace is the path of `try`s the error took, which a development build records. A release build prints only the error.

## Count and rank the words

Save the final program as `wordfreq.mk`. Store counts in a `Map`, then sort them in a `List` so the largest counts come first. The test at the end checks the tie breaker.

```mk
// verdict: ok
import std.fs

struct Entry {
    word: str
    count: int
}

/// ByCount orders entries by count, highest first, then by word.
ByCount(a: &Entry, b: &Entry): bool {
    if a.count != b.count { return a.count > b.count }
    return a.word < b.word
}

/// Count returns each distinct word of text with its count, most common first.
Count(a: &Arena, text: str into a): OutOfMemory!List[Entry] from a, text {
    var counts := Map[str, int].New(a)
    for word in text.Words() {
        n := try counts.Ensure(word, 0)
        *n += 1
    }
    var out := List[Entry].New(a)
    for (key, value) in counts.Iter() {
        try out.Push(Entry(word: *key, count: *value))
    }
    out.Sort(ByCount)
    return out
}

export Main(sys: &System): OutOfMemory|WriteError!int {
    if sys.args.Len() != 2 {
        try sys.PrintErr("usage: wordfreq FILE\n")
        return 2
    }
    path := sys.args[1]
    text := fs.ReadText(sys.arena, sys.io, path) else e {
        try sys.PrintErr("wordfreq: cannot read {path}: {e}\n")
        return 1
    }
    entries := try Count(sys.arena, text)
    for i, entry in entries {
        if i == 3 { break }
        try sys.Print("{entry.count:>3} {entry.word}\n")
    }
    return 0
}

test "word counts and ties" (sys: &System) {
    entries := try Count(sys.arena, "pear plum pear apple")
    Assert(entries.Len() == 3)
    Assert(entries[0].word == "pear" && entries[0].count == 2)
    Assert(entries[1].word == "apple")
    Assert(entries[2].word == "plum")
}
```

```text
$ mk run wordfreq.mk -- poem.txt
  4 the
  1 and
  1 bird
$ mk run wordfreq.mk -- missing.txt
wordfreq: cannot read missing.txt: NotFound
$ echo $?
1
```

### How counting works

- **A struct.** `Entry` groups a word and its count. `Entry(word: ..., count: ...)` builds one, naming every field.
- **A map.** `Map[str, int].New(a)` makes a hash map in the arena. `Ensure` returns a reference to the count for a word, inserting 0 first if the word is new. `*n += 1` changes the count through that reference.
- **Destructuring by name.** `counts.Iter()` yields records `(key: &str, value: &int)`. The loop `for (key, value) in` matches those field names. Writing `(word, count)` gives [E0309](/reference/errors#e0309) because neither field exists.
- **Sorting.** `out.Sort(ByCount)` takes a function that says whether `a` goes before `b`. Breaking ties by word makes the order the same on every run, since a map has no fixed order.
- **Signatures that say where data lives.** The words in the result are views into `text`, stored in lists in the arena. `text: str into a` says `Count` stores parts of `text` in something made from `a`. `from a, text` says the result borrows from both. The compiler checks the body against these clauses, and checks each caller against the signature alone.
- **Handling an error where it happens.** `fs.ReadText(...) else e { ... }` runs the block when the call fails, with `e` bound to the error. The block returns from `Main`, so `fs.Error` no longer appears in `Main`'s error list.
- **A format spec.** `{count:>3}` right-aligns the count in three columns ([formatting](./strings#formatting)).

## Test the ordering

The sample poem has several words that appear just once. A map can yield those words in any order, so check that `ByCount` breaks ties consistently. The test puts `plum` before `apple` in the input and expects `apple` ahead of `plum` in the result.

```sh
mk test --run "word counts" wordfreq.mk
```

```text
PASS main "word counts and ties"
1 passed, 0 failed
```

To inspect where the result gets its data, run `mk query sig Count --root wordfreq.mk`. Look for `from a, text` in the signature. The [agent workflow](./agent-workflow) shows how a tool can read the same information.

## Build it

```sh
mk build --release wordfreq.mk
```

Run `./wordfreq poem.txt` on Linux or macOS, or `.\wordfreq.exe poem.txt` in PowerShell. The output should match the three lines you saw with `mk run`.

To split the code into [modules](./modules), create a package with `mk new words` and replace `words/src/main.mk` with the contents of `wordfreq.mk`. Run `mk test` in `words` to check that the [test](./testing) still passes.

## Where to go from here

- The fundamentals, starting with [syntax and structure](./syntax).
- The [cookbook](/examples/cookbook): short programs for files, maps, tasks, HTTP and more. Its [count words recipe](/examples/cookbook#count-words-and-print-the-ten-most-common) is a close cousin of this program.
- [Memory and ownership](./memory), to understand `from` and `into`.
