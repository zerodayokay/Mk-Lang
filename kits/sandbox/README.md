# sandbox

Cross-target OS sandboxing kit for Mk (`x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `x86_64-macos`, `aarch64-macos`). Provides pure-Mk policy builders, serializers, and validators that compile on every host, backed by target-selected OS enforcement modules (`src/plat/{windows,linux,macos}` and `src/confine/windows`) for Linux `seccomp-bpf` and Landlock, Windows Job Objects, Restricted Tokens, Process Mitigation Policies and AppContainers, and macOS Seatbelt.

## Install

Add `sandbox` offline from the toolchain's `kits/` directory:

```sh
mk install --kit sandbox
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "worker",
    mk: "0.14",
    bins: [pkg.Bin(name: "worker", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "sandbox", kit: "sandbox")],
)
```

Then `import sandbox` in any module of your package. First-party kits require no `unsafe_deps` grant in your manifest. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Preview a policy

`sandbox.Current` describes the target of the compiled program. Use
`Current.Supports(feature)` for a boolean or `try Current.Require(feature)`
for `UnsupportedTarget`. Both are constant-time and allocate nothing.
A compiled backend can still fail because the OS lacks a feature,
a resource is unavailable or the process lacks permission. Check the
result of the native operation.

| Target | Compiled facilities |
| --- | --- |
| x86-64 Windows | `Job`, `Token`, `Mitigation`, `AppContainer` |
| x86-64 or Arm64 Linux | `Landlock`, `Seccomp` |
| x86-64 or Arm64 macOS | `Seatbelt` |

Other OS and architecture pairs report no facilities. The
[procman example](../../Dogfoods/procman) prints this inventory with
`procman backends`. To plan for a different machine, pass the OS and CPU
explicitly. None of the previews opens a handle, inspects a system path,
queries the kernel or installs a policy.

```mk
import sandbox

test "Sandbox client previews a policy before choosing a backend" (sys: &System) {
    linux := sandbox.Platform(os: Os.Linux, arch: Arch.Arm64)
    rights := sandbox.LandlockFsReadFile | sandbox.LandlockFsTruncate
    var rules := sandbox.NewLandlockRuleset(sys.arena, rights, 0)
    try rules.AllowPath("/srv/receipts", sandbox.LandlockFsReadFile)
    older := try linux.PreviewLandlock(&rules, 1)
    Assert(older.dropped_fs == sandbox.LandlockFsTruncate)
    recent := try linux.PreviewLandlock(&rules, 5)
    try recent.RequireExact()
    Assert(recent.paths == 1 && recent.skipped_paths == 0)
    Assert(sandbox.Current.Supports(sandbox.Facility.Landlock) == (Target.os == Os.Linux))
}
```

- `PreviewLandlock(&rules, abi)` visits the path and port requests once,
  without allocating. It counts represented and skipped rules and reports
  the union of dropped bits, including losses within individual rules.
  The Kit models filesystem and TCP rights through ABI 5. Additional bits
  remain unsupported even if the supplied ABI is newer. A preview with
  no effective rights is possible. `RequireExact()` rejects it, skipped
  rules and any loss. `ApplyLandlockExact` performs this check on the
  running kernel before creating a ruleset. Existing `ApplyLandlock`
  keeps its ABI clamping behavior. Both check that paths are nonempty
  and contain no NUL. See the [kernel ABI guide](https://docs.kernel.org/userspace-api/landlock.html).
- `PreviewSeccomp(a, &filter, pid)` builds the bytes for a specified positive
  process ID. It checks the filter architecture against the selected CPU.
  `InstallSeccomp` makes the same check before changing process state.
  The existing `Build` and `BuildFor` remain available for portable assembly.
- `PreviewJob(a, name, limits)` returns the 144-byte
  [extended limits](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_extended_limit_information)
  plus separate UI flags and CPU rate. An empty name requests a private job.
  Both preview and creation reject embedded NUL and CPU rates above 10,000.
- `PreviewConfined(a, &command, limits)` checks everything that
  `AppContainer.Run` would refuse and returns the quoted command line, the job
  limits and the two process policies it would use.
- `PreviewSeatbelt(a, &profile)` returns the same text as `RenderSbpl` after
  checking that the target has the backend.

Returned bytes and text borrow `a`. Keep them only until the arena resets
or is freed. Filter compilation and profile rendering use scratch in the
same arena. Use a subarena for repeated previews, including after a failed
allocation. A preview cannot guarantee that a later native request succeeds.

## Quick start

### Linux (`seccomp-bpf` + Landlock)

```mk
import sandbox

LockDownLinux(a: &Arena): sandbox.Error!void {
    // 1. Restrict filesystem access via Landlock (must run while single-threaded)
    var ll := sandbox.NewLandlockRuleset(a, sandbox.LandlockFsReadWrite, 0)
    try ll.AllowPath("/tmp/worker-data", sandbox.LandlockFsReadOnly)
    try sandbox.ApplyLandlock(a, &ll)

    // 2. Install a minimal compute seccomp-bpf filter across all threads (TSYNC)
    //    EPERM = 1; requires MK_IO=epoll so io_uring cannot bypass seccomp
    f := try sandbox.MinimalComputeSeccomp(a, 1)
    try sandbox.InstallSeccomp(a, &f)
}
```

### Windows (Job Objects, Restricted Tokens, Mitigation Policies)

```mk
import sandbox

LockDownWindows(a: &Arena, io: Io): sandbox.Error!void {
    // WinJob is linear: Close consumes the handle exactly once
    job := try sandbox.CreateJob(a, io, "", sandbox.DefaultWorkerJobLimits())
    defer { _ = job.Close(io) }
    try job.AssignCurrentProcess(io)

    // Derive a low-integrity restricted token (also linear)
    tok := try sandbox.CreateRestrictedToken(
        io,
        sandbox.TokenDisableMaxPrivilege | sandbox.TokenLua,
        sandbox.IntegrityLow,
        true,
    )
    defer { _ = tok.Close(io) }

    // Harden extension points and remote/low-label DLL loading
    try sandbox.ApplyHardenedImageAndExtensionMitigations(io)
}
```

### macOS (Seatbelt SBPL)

```mk
import sandbox

LockDownMacos(a: &Arena, io: Io): sandbox.Error!void {
    var prof := sandbox.NewSeatbeltProfile(a)
    try prof.AllowReadPath(a, "/tmp/worker-data")
    try prof.AllowWritePath(a, "/tmp/worker-out")
    try sandbox.ApplySeatbelt(a, io, &prof)
}
```

## Run an untrusted program (Windows)

An AppContainer is an identity of its own that Windows gives a program. The
program can open the files that name that identity and, by default, none of the
user's other files. What it can still reach is listed
[below](#what-it-does-not-stop). `AppContainer.Run` starts a program in one,
supervises it and returns its output. The program does not have to be written
for it.

```mk
import sandbox
import std.fs
import std.time

const Name: str = "Example.Converter"

type Trouble = sandbox.Error | sandbox.NotConfined | fs.Error

/// Runs a copy of tool over input and returns what it wrote, or none when it
/// failed or passed a bound. dir must not exist yet.
Convert(
    a: &Arena,
    io: Io,
    local_app_data: str,
    tool: str,
    dir: str,
    input: []u8,
): Trouble!?[]u8 from a {
    // After an error both are still removed, and that error is returned.
    container := try sandbox.RegisterAppContainer(a, io, Name)
    onerr sandbox.RemoveAppContainer(a, io, Name) else {}
    try container.CreateDirectory(a, io, dir, sandbox.Grant.Read)
    onerr sandbox.RemoveContainerDirectory(a, io, dir) else {}
    program := try a.Fmt("{dir}\\tool.exe", (dir))
    _ = try fs.Copy(io, tool, program)

    args: [1]str = ["--stdin"]
    env: [1]str = [try a.Fmt("LOCALAPPDATA={local_app_data}", (local_app_data))]
    command := sandbox.NewConfinedCommand(program, &args, &env, dir)
    var limits := sandbox.DefaultConfinedLimits()
    limits.wall = time.Seconds(2)
    r := try container.Run(a, io, &command, limits, input)
    // Otherwise what cannot be removed is an error of its own.
    try sandbox.RemoveContainerDirectory(a, io, dir)
    try sandbox.RemoveAppContainer(a, io, Name)
    return match r.end {
        .Exited(code) { if code == 0 { some(r.output) } else { none } }
        _ { none }
    }
}
```

1. `RegisterAppContainer` registers a profile under a name of yours for the
   current user, without elevation. It clears an old one of that name first,
   which is also how a program recovers from a run that was killed. Names that
   differ only in case are one name, so registering `Job-A` removes `job-a`.
   `RemoveAppContainer` removes a profile. It outlives your process, so remove
   it on every path.
2. `CreateDirectory` makes a directory that only the user, the system and the
   container can open, with `Grant.Read` or `Grant.Modify`. Copy files into
   it: a file that is moved keeps its old access list. An existing path is
   refused and never changed. `RemoveContainerDirectory` removes it. Do not
   use `fs.RemoveAll` on a `Modify` directory: a program can lock what it
   creates there or nest it too deeply, and `fs.RemoveAll` then fails.

   Both take a path that starts with a drive and passes no link. Give the path
   that `fs.RealPath` finds where a parent can be one. The removal fails with
   `InvalidRule`, and changes nothing, unless the directory still has the
   access list that `CreateDirectory` gave it. The program in the container
   cannot change that list. It can turn an empty `Modify` directory into a
   link, and `fs.Remove` then removes the link alone.
3. `Run` returns a `ConfinedResult`: why the run ended, standard output,
   standard error, peak memory, [written bytes](#written-bytes), [processor
   time](#processor-time) and elapsed time. A bound that was passed is a
   `ConfinedEnd`, not an error.

The program gets three streams and the handles you list. It has no console, no
capability, no privilege and no variable that you did not set. Windows wants
`LOCALAPPDATA` in the environment and gives the program its own value for it
and for `TEMP` and `TMP`. The container, the capabilities, the integrity level,
the privileges, the job with its limits and the two process policies are read
back from Windows while the program is suspended. If one differs, `Run` ends
it unrun and fails with `NotConfined(rule)`.

| `ConfinedLimits` | Default | When it is passed |
| --- | --- | --- |
| `input_bytes` | 1 MiB | `InvalidRule`, nothing starts |
| `output_bytes` | 1 MiB | `OutputLimit` |
| `error_bytes` | 64 KiB | `ErrorLimit` |
| `wall` | 5 s | `Deadline` |
| `processor` | `none`, no bound | `ProcessorLimit`, some milliseconds late |
| `memory_bytes` | 512 MiB of private memory, all processes together | `Memory` |
| `written_bytes` | `none`, no bound | `WriteLimit`, some milliseconds late |
| `processes` | 1 | Windows refuses the program another process |

**`memory_bytes` counts private memory only.** Shared memory without a file,
which a program gets from `CreateFileMapping` on the paging file, is bounded by
`wall` alone: until then a program can take as much of it as the whole PC has.

A run can pass two limits before `Run` looks. It asks the clock first, then the
counts, written bytes before processor time. The first limit found stands.

A run ends when every process of it has ended. The death of your process ends
it too, because the job closes with it.

A program that links `user32.dll`, directly or through another library, does
not start unless you set `allow_win32k`: the run is `Crashed` with code
`0xC0000142`. **Setting it opens the user's screen and keyboard.** The program
can then read everything the screen shows, windows of other programs included,
and install a hook for the keys the user presses. A desktop of its own would
not stop that, because Windows lets every container open the user's desktop.
Leave the flag off for a program that you do not trust with both, and use a
build of it that does not need the window manager.

### Processor time

`ConfinedResult.processor` is the user and kernel time of all processes of the
run, ended ones included. Waiting is not in it: for a file, for a pause that the
program makes, or for a processor that other programs keep busy. What Windows or
another program does on its behalf, such as scanning its files, is not in it
either.

`ConfinedLimits.processor` ends the run when that time is higher. It says how
much a program may work and means the same on an idle and on a busy machine,
where a sound program can take many times as long as usual. Set `wall` as well,
far above it, because a program that only waits never reaches this limit.

The time is counted in two ways, and the greater one counts:

- **By the tick, for all processes.** Windows charges a whole tick of the system
  clock, usually 15.6 ms, to a thread that runs when the tick comes. A program
  that finds out when that is and pauses then is charged for almost nothing.
- **By cycles, for the program itself.** Windows also keeps the cycles that each
  process used, and no pause hides those. `Run` turns them into time with the
  rate of the processor's time stamp counter, which it measures over the run.

Two gaps stay, and in both only `wall` ends a program that pauses at the tick:

- **A second process.** With `processes` above 1 a program can let another one
  work, and that one is counted by the tick alone.
- **A processor whose counter changes its rate with its speed.** Microsoft
  advises against turning cycles into time for this reason. `Run` asks the
  processor, and where it does not state a constant rate, as in some virtual
  machines, the tick alone counts.

A program gets past the limit by little. `Run` looks at the count after every
piece of input or output and otherwise every 10 ms, which the usual system timer
makes about 16 ms and a busy machine more. What passes is what the threads of
the program use until that look has ended them, so more with more of them: one
or two ticks for each one that is running. `Run` compares the final count as
well, so a program that passes the limit and ends before a look is a
`ProcessorLimit` too. Windows has a limit of its own for the time of a job. It
acts much later than these looks, so `Run` does not use it.

### Written bytes

`ConfinedResult.written_bytes` is what Windows counts for the job: the bytes of
every write call that has finished, in all processes of the run, ended ones
included. It shows writes that nothing outside can see, such as those to a file
that the program has deleted and holds open.

| Counted | Not counted |
| --- | --- |
| Writes to files, with or without a name, also through an I/O ring | Changes through a mapped file |
| Writes to pipes, standard output and standard error included | A length given to a file without writing to it |
| Each write to the same place again | The names of files and directories |
| Copies made with `CopyFile` on NTFS | Datagrams sent through a socket |
| | A write that was refused, or still under way when the run was ended |

`ConfinedLimits.written_bytes` ends the run when the count is higher. **It is
not a bound on what is written.** Windows refuses no write for it, and its own
notice about such a limit comes late or never. `Run` therefore looks at the
count after every piece of input or output and otherwise every 10 ms, which the
usual system timer makes about 16 ms and a busy machine more. The program gets
past the limit by what it writes between two looks, which is tens of megabytes
on a fast disk, and by a write that is under way: one call can hold up to 4 GiB
and counts only when it has finished. `Run` compares the final count as well, so
a program that passes the limit and ends before a look is a `WriteLimit` too.

A program that only maps its files, or only makes them longer, never reaches the
limit. If it has deleted them first, a look at its folder and its `Modify`
directories does not show them either. Then only the free space of the volume
tells, until the run ends and Windows gives the space back. The Kit has no bound
that keeps a program from filling a disk.

### What it does not stop

- **Files open to all application packages.** `C:\Windows` and
  `C:\Program Files` are, so the program can learn what is installed. So is
  any other file or folder whose access list names that group.
- **The user's registry.** The program can read most of `HKEY_LOCAL_MACHINE`
  and `HKEY_CURRENT_USER`: the settings of other programs under `Software`,
  and the user's own environment variables under `Environment`. It cannot
  change them. A secret that is kept there is not safe from it.
- **The screen and the keyboard, with `allow_win32k`.** See above.
- **Its own profile folder.** The program can write to the folder that Windows
  keeps for its container, where its `TEMP` lies, without a limit on size.
  `AppContainer.Folder` asks Windows for the path, so you can watch or measure
  it. A file that the program deletes and holds open takes space and is not
  seen there. What the program leaves there is still there in the next run. Register
  the name again to clear it.
- **A directory that shuts out even its owner.** The program can make one in
  its folder or in a `Modify` directory, and only an elevated process that
  takes ownership can remove it. `RemoveAppContainer` and
  `RemoveContainerDirectory` then fail with code 5 after they have removed
  everything else. The name can be registered again, and `HasResidue` says
  that something stayed, but use another name. A later program in the same
  container cannot list what stayed, yet it can open a file there whose number
  it knows.
- **A slow removal.** What a program wrote for a minute can take half a minute
  to remove, and cancelling does not stop that. Registering the name again
  removes too. Do neither where a user waits.
- **Other runs in the same container.** Two runs under one name have one
  identity, so either can take the other over completely, its memory included.
  They also share the folder and every granted directory. Give programs that
  must not meet a name each.
- **Its own output.** What it writes to a stream or to a `Modify` directory
  comes from the program, links included, and it can open its files to
  everyone. Check them before use.
- **Shared memory.** No limit counts it when it has no file, as said under the
  table of limits. Keep `wall` short for a program that you do not trust.
- **Flaws in Windows, a second process's work and disk space.** The kernel is the
  boundary. A program that may start another can hide work there from the bound
  for [processor time](#processor-time). No bound counts bytes read or the space
  that files take, and the one for [written bytes](#written-bytes) is late and
  misses mapped files.

Connections and datagrams to this machine's loopback address do not arrive,
with the network capabilities either. Windows does not tell the program: a
connection attempt runs into its time-out and a datagram looks sent.

## Core API

Import `sandbox` alone. Its other modules, such as `sandbox.plat` and
`sandbox.confine`, are the implementation. They can change in any release, and
a launch through them skips the comparison that `Run` makes.

| Platform | Symbols | Purpose |
|---|---|---|
| **Errors** | `Error` (`UnsupportedTarget \| InvalidRule(reason) \| OsFailed(code, op) \| OutOfMemory`) | Uniform error set across all backends and builders |
| **Linux `seccomp-bpf`** | `SeccompFilter`, `NewSeccompFilter`, `Allow`, `DenyErrno`, `Kill`, `Trap`, `Log`, `AddArgRule` (`ArgCmpOp`), `AddSelfArgRule`, `AllowRuntimeBase`, `MinimalComputeSeccomp`, `Build`, `BuildFor`, `SerializeBpf`, `InstallSeccomp`, `HostAuditArch`, `RetErrno`, `RetTrace` | Classic BPF syscall filter assembly (`x86_64` and `aarch64`), 64-bit argument predicates, and `SECCOMP_FILTER_FLAG_TSYNC` installation |
| **Linux Landlock** | `LandlockRuleset`, `NewLandlockRuleset`, `AllowPath`, `AllowNetPort`, `LandlockFs*`, `LandlockNet*`, `ClampFsAccessForAbi`, `ClampNetAccessForAbi`, `SerializeRulesetAttr`, `LandlockAbi`, `ProcessThreadCount`, `ApplyLandlock` | Filesystem and TCP port containment with automatic ABI v1–v5 clamping |
| **Windows** | `WinJob` (`linear`), `WinJobLimits`, `DefaultWorkerJobLimits`, `CreateJob`, `AssignCurrentProcess`, `AssignProcess`, `QueryLimits`, `PeakMemory`, `Terminate`, `Close`; `WinRestrictedToken` (`linear`), `CreateRestrictedToken`, `Close`; `ApplyMitigationPolicy`, `QueryMitigationPolicy`, `ApplyHardenedImageAndExtensionMitigations` | Job Object CPU/memory/UI caps, restricted tokens with Mandatory Integrity Labels (`Untrusted`, `Low`, `Medium`), and Win32 process mitigations |
| **Windows AppContainers** | `AppContainer` (`Name`, `Sid`, `Folder`, `HasResidue`), `RegisterAppContainer`, `DeriveAppContainer`, `RemoveAppContainer`, `CreateDirectory`, `RemoveContainerDirectory`, `Grant` (`Read`, `Modify`), `ConfinedCommand`, `NewConfinedCommand`, `ConfinedLimits`, `DefaultConfinedLimits`, `PreviewConfined` (`ConfinedPreview`), `Run`, `ConfinedResult`, `ConfinedEnd`, `NotConfined(rule)` | Per-user identities, directories granted to one of them, and supervised runs of untrusted programs |
| **macOS Seatbelt** | `SeatbeltProfile`, `NewSeatbeltProfile`, `AllowReadPath`, `AllowWritePath`, `SetAllowProc`, `SetNetConnectAnyPort`, `AllowNetConnectPort`, `AllowNetBindPort`, `RenderSbpl`, `ApplySeatbelt` | Self-contained deny-default `(version 1)` SBPL policy generator and `sandbox_init` enforcement |

## Testing & platform notes

- **Linux `seccomp-bpf` (`MK_IO=epoll`)**: `AllowRuntimeBase` allows only the syscalls the Mk runtime needs once started (memory, `clone` restricted to `CLONE_THREAD`, scheduling, time, signals, `tgkill` restricted to the process's own PID via `AddSelfArgRule`, and `epoll` waits) and denies `clone3` with `ENOSYS` so libc falls back to `clone`. Always run filtered Linux processes with `MK_IO=epoll`: operations submitted through `io_uring` never pass through seccomp, so `io_uring_*` calls are excluded from the base. On `x86_64`, calls with `X32SyscallBit` (`0x40000000`) are killed before any rule runs.
- **Linux Landlock (`MK_CARRIERS=1` and `MK_IO=epoll`)**: `landlock_restrict_self` confines only the calling thread, while Mk tasks migrate across carriers. `ApplyLandlock` checks `/proc/self/stat` and fails with `InvalidRule` if `ProcessThreadCount() != 1`. Start the process with `MK_CARRIERS=1 MK_IO=epoll` and call `ApplyLandlock` **before** spawning `runtime.Thread`, `Dedicated` threads, or any blocking-pool `Io` read (including `sys.Stdin()`).
- **Windows handle linearity**: `WinJob` and `WinRestrictedToken` are `linear` structs. Calling `Close(io)` consumes the value so every handle is closed exactly once (double close is `E0401`, forgotten close is `E0402`).
- **Windows AppContainers**: the live tests register profiles named `mk-sandbox-test-*` for the current user and remove them, also after a failure and after a hang. A test that is killed from outside leaves its profile until that test runs again. An empty lock file of each name stays in the temporary directory. `tests/programs/sandboxwindows` in the Mk repository runs each attempt to break out beside the same attempt outside.
- **macOS Seatbelt**: `SeatbeltProfile.RenderSbpl` automatically emits `/private` aliases for `/tmp`, `/var`, and `/etc` symlinks. `ApplySeatbelt` invokes `libSystem.B.dylib` `sandbox_init` and is irreversible for the lifetime of the process.
- **Cross-target builds**: All policy builders, serializers, and validators work on every target; OS enforcement functions fail with `UnsupportedTarget` when invoked on another OS.
- Run the test suite from `kits/sandbox` (on Linux, set `MK_IO=epoll MK_CARRIERS=1` for live kernel tests):

```sh
# Windows / macOS
mk test

# Linux
MK_IO=epoll MK_CARRIERS=1 mk test
```
