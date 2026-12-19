# Counting work in Mk programs

Use `stdprofile` to answer “how many times did this build enter this function?” and “did that count grow for the same input?” It reads the first counter of each instrumented symbol using the compiler's `.mkprof` reader. Counts include library internals, independent generic instances, startup and profile writing. Inlining and instrumentation decisions affect what has a counter. An entry count says nothing about time per call, bytes copied or peak memory.

## Collect two comparable runs

From the repository root on Windows, build `mk.exe` with `go build -o mk.exe ./cmd/mk`. These commands use a fresh directory outside the checkout. Run from the same directory with the same environment each time. For a change in embedded std, rebuild `mk.exe` and the workload for the second run. Save the commit, host OS and build number, CPU model, target, compiler version, flags, input identity and output alongside each profile. Record the carrier count and any other runtime settings that can change scheduling. The profile file itself cannot verify those facts.

```powershell
$work = Join-Path $env:TEMP ("mk-profile-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
go build -o "$work\stdprofile.exe" ./tools/stdprofile
.\mk.exe build --release --pgo-gen --bin textkit -o "$work\textkit.exe" Dogfoods/textkit
[IO.File]::WriteAllText("$work\input.txt", ("elm`n" * 256))
$prior = $env:MK_PROFILE_DIR
try {
    foreach ($run in 'base','current') {
        $env:MK_PROFILE_DIR = (New-Item -ItemType Directory -Path "$work\$run").FullName
        $out = & "$work\textkit.exe" uniq --global "$work\input.txt"
        if ($LASTEXITCODE -ne 0 -or ($out -join "|") -cne 'elm') { throw "unexpected output" }
    }
} finally {
    $env:MK_PROFILE_DIR = $prior
}
$base = (Get-ChildItem "$work\base" -Filter '*.mkprof').FullName
$current = (Get-ChildItem "$work\current" -Filter '*.mkprof').FullName
& "$work\stdprofile.exe" -prefix 'mk.std.core.Arena:Dup' -base $base -strict -max-extra 0 $current
```

Repeat the same build and input before setting a budget. Compare the full reports with `-prefix mk.std. -base $base -json $current` and check that the selected operation has a stable count. Scheduler and system calls can vary across otherwise identical runs. Narrow the prefix to the repeatable work, as the example does for `Arena:Dup`.

Change the repeat count for one run to investigate scaling. Treat that comparison as an experiment with different inputs. A regression check uses equal inputs and the same number of repetitions. For a multi-process workload merge the same set of successful cases per build with `mk profile merge`. Keep different builds separate.

## Read the report

| Option | Effect |
|---|---|
| `-prefix mk.std.` | Select symbols by literal prefix. Narrow to `mk.std.time.`, or use `mk.` to find the actual prefixes of application and Kit code. |
| `-base before.mkprof` | Match symbol, control-flow checksum and counter count. Report added, removed and changed records separately. |
| `-max-extra N` | Exit 1 if **any matched symbol** gains more than N entries. Requires `-base`. Omitting the option gives an informational comparison. |
| `-strict` | Require every selected symbol to have a comparable record in both inputs. Requires `-base`. |
| `-markdown` | Emit a Markdown summary for a review. Use either this or `-json`. |
| `-top N` | Print up to N rows, plus any remaining over-budget rows. Default 20. Zero prints all rows. |
| `-json` | Emit the complete report. Read `state` before interpreting numeric fields. Unavailable counts are encoded as zero. |

`extra` is the positive part of current minus baseline. The table sorts by extra entries, then current entries, then symbol. Exit 0 means a successful report within any specified budget. Exit 2 indicates a usage, profile or output error, no comparable symbols, or an incomplete match under `-strict`. If the prefix selects symbols on only one side, the report lists the additions or removals and exits 2. An empty selection in both inputs or in a single-profile report exits 2 without a table. Without `-strict`, inspect `incomparable` before accepting a partial match. For an individual operation narrow the prefix to its expected instance and check its presence. A single input with multiple control-flow checksums for a selected symbol is ambiguous and refused.

## Investigate a change

Compare the outputs first. If an entry count rises, use `mk inspect "*" --release --json` on the workload to find reachable instances, allocator sites and optimization records. A missing remark leaves the optimization decision unknown. See [inspecting builds](../../doc/tools.md#5-query-api).

For allocation budgets, wrap `mem.Counting` with `mem.Failing.New(counting.Alloc(), -1)`. Check `Requests()` for allocations and growing resizes, `Peak()` for peak requested bytes and `Live()` and `Bytes()` after cleanup. An arena exposes its backing allocations to this wrapper. Count individual copies separately. Use [tools/bench](../../tests/bench/README.md) under the repository's [timing rules](../../CONTRIBUTING.md#timing-tests-and-benchmarks) to measure speed.

A lookup can make the same number of calls on every run while retaining more data. For `uniq --global`, count the distinct keys and measure the backing storage of the long-lived arena separately from the per-line scratch arena. The `Arena:Dup` entry count alone combines both.
