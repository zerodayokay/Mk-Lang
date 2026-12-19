# ecmaregex

Pure-Mk ECMA-262 backtracking bytecode regular expression engine over [`std.text.wtf8`](../../doc/std/text.md) (`Wtf8`) and `[]u16` code units. It contains zero `unsafe` blocks, enforces configurable backtracking step budgets to prevent catastrophic hangs, and runs identically on all Mk targets.

## Install

Add `ecmaregex` offline from the toolchain's `kits/` directory:

```sh
mk install --kit ecmaregex
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "parser",
    mk: "0.14",
    bins: [pkg.Bin(name: "parser", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "ecmaregex", kit: "ecmaregex")],
)
```

Then `import ecmaregex` in any module of your package. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

```mk
import ecmaregex
import std.text.wtf8

export Main(sys: &System): ecmaregex.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    // ES2024 `v` (unicodeSets) + ES2025 branch-scoped duplicate named captures
    re := try ecmaregex.Compile(
        &arena,
        "(?<year>\\d{4})-(?<month>\\d{2})|(?<month>\\d{2})/(?<year>\\d{4})",
        "v",
    )

    input := wtf8.Wtf8.FromStr("released 2026-12 and 03/2025")
    units := try wtf8.ToUtf16(&arena, input)
    matches := try re.ExecAllWtf8(&arena, input, ecmaregex.DefaultStepBudget)

    for m in matches {
        full_w := try m.SliceWtf8(&arena, input)
        year_w := (try m.NamedWtf8(&arena, units, "year")) else continue
        month_w := (try m.NamedWtf8(&arena, units, "month")) else continue
        full := full_w.Str() else continue
        year := year_w.Str() else continue
        month := month_w.Str() else continue
        try sys.Print("{full} => year={year}, month={month}\n", (full, year, month))
    }
}
```

## Core API

| Symbol | Signature / Fields | Purpose |
|---|---|---|
| `Compile` | `Compile(a: &Arena, pattern: str, flags: str): Error!RegExp from a` | Compiles a UTF-8 pattern and ECMA-262 flag string (`"dgimsuvy"`) |
| `CompileWtf8` | `CompileWtf8(a: &Arena, pattern: wtf8.Wtf8, flags: str): Error!RegExp from a` | Compiles a WTF-8 pattern (may contain unpaired surrogates) |
| `CompileUnits` | `CompileUnits(a: &Arena, pattern: []u16, flags: str): Error!RegExp from a` | Compiles raw UTF-16 code units |
| `RegExp.Exec` / `ExecWithBudget` | `(&self, a, input: str, start_index: int[, budget]): Error!?Match from a` | Matches UTF-8 text from UTF-16 code unit index `start_index` |
| `RegExp.ExecWtf8` / `ExecWtf8WithBudget` | `(&self, a, input: wtf8.Wtf8, start_index: int[, budget]): Error!?Match from a` | Matches WTF-8 text and populates `byte_start` / `byte_end` |
| `RegExp.ExecUtf16` / `ExecUtf16WithBudget` | `(&self, a, units: []u16, start_index: int[, budget]): Error!?Match from a` | Matches raw `[]u16` code units |
| `RegExp.ExecAllWtf8` | `(&self, a, input: wtf8.Wtf8, budget_per_match: int): Error![]Match from a` | Collects all non-overlapping matches using ECMA-262 `AdvanceStringIndex` |
| `RegExp.Test` / `TestWtf8` / `TestUtf16` | Returns `Error!bool` | Boolean match check |
| `RegExp.Flags` / `CaptureCount` | Returns `Flags` / `int` | Inspects parsed flags and numbered capturing group count (excluding group 0) |
| `ParseFlags` / `Flags` | `global`, `ignore_case`, `multiline`, `dot_all`, `unicode`, `unicode_sets`, `sticky`, `has_indices`, `IsUnicode()` | Validates flags and rejects unknown, duplicate, or conflicting `u`+`v` combinations |
| `Match` | `start`, `end`, `byte_start`, `byte_end`, `next_index`, `steps_used`, `captures: []Span`, `groups: []NamedSpan` | UTF-16 match spans and capture metadata (`Group`, `Named`, `CaptureUtf16`, `CaptureWtf8`, `NamedWtf8`, `SliceWtf8`) |
| `Error` | `InvalidPattern(reason: str, at: int) \| StepBudgetExceeded \| OutOfMemory` | Compilation and execution errors (`DefaultStepBudget = 1_000_000`) |

## Language & Unicode features

- **Flags**: `g` (global), `i` (ignoreCase: Unicode simple fold under `u`/`v`, legacy BMP otherwise), `m` (multiline), `s` (dotAll), `u` (unicode), `v` (unicodeSets), `y` (sticky), `d` (indices).
- **ES2024 `v` (`unicodeSets`)**: nested character classes, `&&` set intersection, `--` set subtraction, `\q{...}` string disjunctions, and Unicode string properties (`Basic_Emoji`, `Emoji_Keycap_Sequence`, `RGI_Emoji_*`, `RGI_Emoji`).
- **Captures & assertions**: numbered and named captures (`(?<name>...)`, including ES2025 duplicate group names across distinct alternatives), inline modifiers (`(?ims-ims:...)`), numbered and named backreferences (`\1`, `\k<name>`), lookahead (`(?=...)`, `(?!...)`), and full right-to-left lookbehind (`(?<=...)`, `(?<!...)`).
- **Quantifiers**: `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}` and lazy forms with exact empty-iteration termination and per-iteration capture clearing.

## Reading matches in bounded space

Use `MatchesUtf16(work, units, budget)` to search borrowed units directly. `MatchesWtf8` converts its input once and keeps the original bytes for offset mapping. Both iterators borrow the pattern, input and work arena. Each reuses its capture registers and backtracking lists. Work storage follows the largest search, including any growth allocations. Stop by leaving the loop.

```mk
import ecmaregex
import std.text.wtf8

export CountIds(work: &Arena, scratch: mut Arena, text: str): ecmaregex.Error!int {
    re := try ecmaregex.Compile(work, "(?<id>[0-9]+)", "g")
    var it := try re.MatchesWtf8(work, wtf8.Wtf8.FromStr(text), 10000)
    var n := 0
    for m := try it.Next(&scratch) {
        if m.Named("id").IsSome() {
            n += 1
        }
        scratch.Reset()
    }
    return n
}
```

`Next` copies spans and group names into the arena passed to that call. Keep that arena alive as long as you need the match. Use a separate arena for the input and the iterator. If copying a match fails, its position stays unchanged for retry. Allocations before the failure can remain in the result arena. Recreate the iterator if the work arena needs to be reset.

To keep the entire list under a count limit, call `re.ExecAllWtf8Bounded(a, input, budget, max_matches)`. The collector searches once more after filling the last slot. A further match returns `MatchLimitExceeded` without copying its captures. A negative maximum fails before decoding. A zero maximum succeeds only if the input has no matches. The step budget applies to each search, including the final probe. A nonpositive step budget selects `DefaultStepBudget`. A count limit bounds the number of records, while the number of capture groups and the lengths of their names determine the size of a record. On error, reset the collection arena when its previous contents are no longer needed.

The existing `ExecAllWtf8` keeps its unbounded result count. The iterator follows the same progression even without the `g` flag. An empty match advances by one UTF-16 unit or a complete pair under `u` or `v`. At the largest representable integer, the public `AdvanceStringIndex` helper saturates.

## UTF-16 / WTF-8 semantics & testing

- `Match.start`, `Match.end`, and every `Span` are authoritative **UTF-16 code unit** indices.
- For WTF-8 and `str` input, `byte_start` and `byte_end` round a position inside a surrogate pair up to the byte after the four-byte scalar. For example, `/./g` on `😀` gives UTF-16 spans `[0, 1)` and `[1, 2)` with byte offsets `[0, 4)` and `[4, 4)`. Use `SliceWtf8` to recover the exact units.
- `ExecAllWtf8` converts full-match endpoints in one forward pass. For *b* input bytes and *m* matches, conversion takes O(*b* + *m*) time and O(1) extra space. The arena holds the UTF-16 input, VM storage and all results. `budget_per_match` limits each VM search separately.
- `Match.SliceWtf8(a, input)` returns a zero-copy view of `input` when both ends align on Unicode scalar boundaries, and allocates in `a` with lone surrogates when a non-unicode match starts or ends inside a surrogate pair.
- Under `u` or `v`, starting on the second unit of a surrogate pair backs up to the pair's leading unit per ECMA-262.
- Run the kit's tests (including golden Node.js parity tests) from `kits/ecmaregex`:

```sh
mk test
```
### Counting Node comparisons

Run `mk test --strict --show-output --run fuzz_ecmaregex_node kits/ecmaregex` from the repository root to see each saved input and its outcome. Set `MK_ECMAREGEX_REPORT` to a fresh file path to append one line per completed callback during replay or mutation. Use a separate path per run. Reporting adds a file open, append and close to each callback. An unwritable report fails the test.

| Record | Meaning |
|---|---|
| `compared` | Both engines produced the same matches or absence of a match. |
| `syntax` | Both rejected the pattern. |
| `short` | The input had fewer than two control bytes. |
| `missing`, `unsupported`, `process`, `exit` | Node could not start, process execution was unavailable, the call failed or Node exited unsuccessfully. |
| `timeout`, `budget` | Node hit its execution timeout or Mk exhausted its VM steps. |

Count complete lines only. The fuzz runner counts a call before it starts. A stopped child may leave the last call without a record. A mismatch fails the target and the driver saves the input for replay. The checked-in golden test runs independently of Node.
