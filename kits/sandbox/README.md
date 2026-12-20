# sandbox

Cross-target OS sandboxing kit for Mk (`x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `x86_64-macos`, `aarch64-macos`). Provides pure-Mk policy builders, serializers, and validators that compile on every host, backed by target-selected OS enforcement modules (`src/plat/{windows,linux,macos}`) for Linux `seccomp-bpf` and Landlock, Windows Job Objects, Restricted Tokens, and Process Mitigation Policies, and macOS Seatbelt.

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
| x86-64 Windows | `Job`, `Token`, `Mitigation` |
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

## Core API

| Platform | Symbols | Purpose |
|---|---|---|
| **Errors** | `Error` (`UnsupportedTarget \| InvalidRule(reason) \| OsFailed(code, op) \| OutOfMemory`) | Uniform error set across all backends and builders |
| **Linux `seccomp-bpf`** | `SeccompFilter`, `NewSeccompFilter`, `Allow`, `DenyErrno`, `Kill`, `Trap`, `Log`, `AddArgRule` (`ArgCmpOp`), `AddSelfArgRule`, `AllowRuntimeBase`, `MinimalComputeSeccomp`, `Build`, `BuildFor`, `SerializeBpf`, `InstallSeccomp`, `HostAuditArch`, `RetErrno`, `RetTrace` | Classic BPF syscall filter assembly (`x86_64` and `aarch64`), 64-bit argument predicates, and `SECCOMP_FILTER_FLAG_TSYNC` installation |
| **Linux Landlock** | `LandlockRuleset`, `NewLandlockRuleset`, `AllowPath`, `AllowNetPort`, `LandlockFs*`, `LandlockNet*`, `ClampFsAccessForAbi`, `ClampNetAccessForAbi`, `SerializeRulesetAttr`, `LandlockAbi`, `ProcessThreadCount`, `ApplyLandlock` | Filesystem and TCP port containment with automatic ABI v1–v5 clamping |
| **Windows** | `WinJob` (`linear`), `WinJobLimits`, `DefaultWorkerJobLimits`, `CreateJob`, `AssignCurrentProcess`, `AssignProcess`, `QueryLimits`, `Terminate`, `Close`; `WinRestrictedToken` (`linear`), `CreateRestrictedToken`, `Close`; `ApplyMitigationPolicy`, `QueryMitigationPolicy`, `ApplyHardenedImageAndExtensionMitigations` | Job Object CPU/memory/UI caps, restricted tokens with Mandatory Integrity Labels (`Untrusted`, `Low`, `Medium`), and Win32 process mitigations |
| **macOS Seatbelt** | `SeatbeltProfile`, `NewSeatbeltProfile`, `AllowReadPath`, `AllowWritePath`, `SetAllowProc`, `SetNetConnectAnyPort`, `AllowNetConnectPort`, `AllowNetBindPort`, `RenderSbpl`, `ApplySeatbelt` | Self-contained deny-default `(version 1)` SBPL policy generator and `sandbox_init` enforcement |

## Testing & platform notes

- **Linux `seccomp-bpf` (`MK_IO=epoll`)**: `AllowRuntimeBase` allows only the syscalls the Mk runtime needs once started (memory, `clone` restricted to `CLONE_THREAD`, scheduling, time, signals, `tgkill` restricted to the process's own PID via `AddSelfArgRule`, and `epoll` waits) and denies `clone3` with `ENOSYS` so libc falls back to `clone`. Always run filtered Linux processes with `MK_IO=epoll`: operations submitted through `io_uring` never pass through seccomp, so `io_uring_*` calls are excluded from the base. On `x86_64`, calls with `X32SyscallBit` (`0x40000000`) are killed before any rule runs.
- **Linux Landlock (`MK_CARRIERS=1` and `MK_IO=epoll`)**: `landlock_restrict_self` confines only the calling thread, while Mk tasks migrate across carriers. `ApplyLandlock` checks `/proc/self/stat` and fails with `InvalidRule` if `ProcessThreadCount() != 1`. Start the process with `MK_CARRIERS=1 MK_IO=epoll` and call `ApplyLandlock` **before** spawning `runtime.Thread`, `Dedicated` threads, or any blocking-pool `Io` read (including `sys.Stdin()`).
- **Windows handle linearity**: `WinJob` and `WinRestrictedToken` are `linear` structs. Calling `Close(io)` consumes the value so every handle is closed exactly once (double close is `E0401`, forgotten close is `E0402`).
- **macOS Seatbelt**: `SeatbeltProfile.RenderSbpl` automatically emits `/private` aliases for `/tmp`, `/var`, and `/etc` symlinks. `ApplySeatbelt` invokes `libSystem.B.dylib` `sandbox_init` and is irreversible for the lifetime of the process.
- **Cross-target builds**: All policy builders, serializers, and validators work on every target; OS enforcement functions fail with `UnsupportedTarget` when invoked on another OS.
- Run the test suite from `kits/sandbox` (on Linux, set `MK_IO=epoll MK_CARRIERS=1` for live kernel tests):

```sh
# Windows / macOS
mk test

# Linux
MK_IO=epoll MK_CARRIERS=1 mk test
```
