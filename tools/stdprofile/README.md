# Profiling Mk library workloads

Use [resource checks](#check-resources-without-a-clock) for allocation and operation limits, [history](#compare-saved-runs) for previous runs, [CPU sampling](#sample-cpu-on-linux) for Linux profiles and [tools/bench](../../tests/bench/README.md#timing-mk-library-workloads) to measure elapsed time.

## Counting work in Mk programs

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

For allocation budgets, check `mem.Counting.Totals()` for allocation and growing resize attempts, `Peak()` for peak requested bytes and `Live()` and `Bytes()` after cleanup. An arena exposes its backing allocations to this wrapper. Count individual copies separately. Use [tools/bench](../../tests/bench/README.md) under the repository's [timing rules](../../CONTRIBUTING.md#timing-tests-and-benchmarks) to measure speed.

A lookup can make the same number of calls on every run while retaining more data. For `uniq --global`, count the distinct keys and measure the backing storage of the long-lived arena separately from the per-line scratch arena. The `Arena:Dup` entry count alone combines both.

## Check resources without a clock

Build from the repository root. Use a new directory for each run. The tool selects this checkout's `std` and `kits` for the builds and sets one carrier for the programs. Its [input package](workload) runs without a database, network access or a timer. It works with the bundled full locale data. One process runs all the fixtures once.

```powershell
$work = Join-Path $env:TEMP ("mk-resources-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
go build -o "$work\mk.exe" ./cmd/mk
go build -o "$work\stdprofile.exe" ./tools/stdprofile
$hostInfo = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
& "$work\stdprofile.exe" resources -mk "$work\mk.exe" -out "$work\before" -machine $hostInfo
```

Run the commands again after a change with a freshly built compiler and `-out "$work\after"`. Keep the first directory. The report identifies the Git revision and local changes, compiler digest, workload digest, release and instrumentation flags, host, target and CPU. The compiler's complete version and LLVM paths are in `version.txt`.

### Reading one run

Start with `report.md` or `report.json`. The ordinary release build disables profile feedback. The second build uses `--pgo-gen`. Both must produce the same rows and values. `release.txt` and `instrumented.txt` retain their output. The release program and its digest let [tools/bench](../../tests/bench/README.md#timing-mk-library-workloads) repeat just one case. The instrumented executable supplies `entries.mkprof` and the standard library counts in `entries.json`. Pass the profile to the ordinary command to select another prefix. `inspect.json` comes from a third build with LTO disabled, using `mk inspect "*"`. A direct allocator site is a compiler observation. It can run many times or never.

The [limits](limits.txt) identify each workload by name, item count, output checksum and any fixed fields (`keys`, `kept`, `input`, `fills`). The [independent checks](workload_test.go) derive the expected results. Other columns set upper bounds. To try a stricter bound, copy the file outside the tree, lower a limit and pass `-limits path`. Use the same workload and all the same columns. Exit 0 means every limit held. Exit 1 retains the report and lists every exceeded limit. Exit 2 indicates unusable evidence, including a missing or repeated value, a changed result or a failed build.

| Quantity | Boundary |
|---|---|
| `alloc`, `grow` | Allocation attempts and attempts to grow a block after the starting snapshot, including refusals. |
| `granted` | Requested bytes successfully granted over that interval. A growing resize contributes its increase. Freeing or shrinking does not subtract from this total. |
| `start`, `held`, `peak` | Live requested bytes at the start and end of the operation, and the high point since creating the wrapper, including setup. An arena shows its backing chunks. |
| `live`, `bytes` | Outstanding blocks and bytes after cleanup. A dash in Markdown means the workload has no such observation. |
| `copied` | The lengths passed to the caller's explicit retention copies. Internal moves, I/O buffers and output formatting are outside this count. |
| `hashes`, `equal`, `comparisons` | Calls to user-defined hash, equality or ordering functions. Bucket visits can differ from equality calls. |
| `growth`, `capacity` | Increases in element capacity during updates or pushes, and the final list capacity. Reservation precedes the pushes. |

Only the storage routed through the workload's counting allocator contributes. Input preparation, formatted output, the runtime, program stack, locale provider, pattern compilation and memory used internally by another allocator are outside that boundary. The fixed buffers make resize behavior reproducible. Neither peak requested bytes nor the executable's file size describes process memory.

| Workload | Input and measured work |
|---|---|
| `append`, `reserved` | Push the same 2,049 integers into a heap list over a fixed allocator, with or without one reservation. Both include setup. |
| `hits`, `churn` | Update existing entries after reserving and filling a map. Separately remove the oldest of 64 keys, insert the next and keep the size constant in a reserved index map. |
| `unique` | Use the case-sensitive global path from Textkit. Copy only the first occurrence of eight distinct lines. |
| `prices` | Keep 17 of 4,097 prices with volume ties, checking the result against a full Go sort. The application also checks its own bounded window. |
| `ordered` | Issue 32 tickets, finish them in reverse and deliver in order. `pending_peak` counts finished tickets before draining. This deterministic ring test complements Mgrep's concurrent tests. |
| `records` | Read variable-size CSV records through `text.Source` in 1, 3, 17 and 5 byte pieces. Retain one field per record and reset its arena before advancing. |
| `matches` | Iterate a dense WTF-8 search after preparing the input, reusing the work arena and resetting the result arena. The checksum uses byte offsets. |
| `collation`, `keys` | Compare every pair of eight names 32 times, including accents, ties and numeric runs. One path prepares reusable keys before the counter snapshot. The whole-process timing includes key preparation. |

### Compare saved runs

```powershell
& "$work\stdprofile.exe" history "$work\before" "$work\after"
& "$work\stdprofile.exe" history -json "$work\before" "$work\after" > "$work\history.json"
```

Supply two or more directories in order. Keep at least `report.json` and `entries.mkprof` from each. The command checks every workload, profile digest and recorded verdict. It requires equal workload digests, target, CPU, flags and carriers. The Markdown table shows changes across all runs. The function tables compare neighbors, following the matching rules above. Use `-prefix` to focus on one family. Use the JSON rows to see unchanged readings and incomparable symbols. An over-budget run can be useful in a history. The history command reports it, while the original `resources` exit code enforces its budget.

### Sample CPU on Linux

Use a quiet Linux machine with permission to record user-space events for the workload. The following native Linux example uses `perf`. From Windows follow the [WSL rules](../../CONTRIBUTING.md#linux-tests-and-wsl) and hold the host machine lock too. Run only binaries built from the workload you intend to measure.

```sh
work=$(mktemp -d)
go build -o "$work/mk" ./cmd/mk
go build -o "$work/stdprofile" ./tools/stdprofile
MK_STD="$PWD/std" MK_KITS="$PWD/kits" "$work/mk" build --release --pgo off --debug -j 2 -o "$work/program" tools/stdprofile/workload
"$work/stdprofile" sample -bin "$work/program" -out "$work/cpu" -runs 512 -machine "$(uname -srmo)"
```

The sampler takes the machine lock, records `cpu-clock:u` with user-space DWARF call chains and checks every repetition. `--debug` keeps the symbols. It can change the compiled program, so keep the binary whose digest is in `samples.json`. `samples.md` lists self samples for that executable. Inspect `perf-report.txt` and `perf.data` for other objects, lost samples and stacks. The sample includes setup and printing. It is useful for choosing what to investigate. Measure elapsed time separately with `tools/bench`. Missing permissions, unusable profiles and a lack of named Mk samples all give exit 2.
