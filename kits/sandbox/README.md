# `kits/sandbox`

Cross-target OS sandboxing kit for Mk (`x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `aarch64-macos`).

## Depend on it

From a toolchain with `kits/` or `MK_KITS`, add `sandbox` offline:

```sh
mk install --kit sandbox
```

That adds `pkg.Dep(name: "sandbox", kit: "sandbox")` to `pkg.mk`. Then `import sandbox`.

## Capabilities
- **Linux `seccomp-bpf`** (`seccomp.mk`, `sandbox.mk`): Classic BPF filter emitter (`SockFilter`), architecture verification (`AUDIT_ARCH_X86_64`, `AUDIT_ARCH_AARCH64`; on x86_64 a call with the x32 bit `0x40000000` set kills the process before any rule), allow/deny/errno/kill/trap rules, 64-bit syscall argument predicates (`==`, `!=`, `&mask==val`, `<`, `<=`, `>`, `>=`), rules on the installing process's own id (`AddSelfArgRule`: `BuildFor(a, pid)` binds it, `Build` leaves those rules out, `InstallSeccomp` binds its `getpid()`), byte serialization, and kernel installation on every thread of the process (`InstallSeccomp`, `SECCOMP_FILTER_FLAG_TSYNC`). `AllowRuntimeBase` allows what the Mk runtime calls once started (memory, `clone` with `CLONE_THREAD` only, scheduling, time, signals, `tgkill` to the process's own threads only, epoll waits) and fails `clone3` with `ENOSYS` so libc falls back to `clone`; `kill`, `tkill` and every other signal call stay out. `MinimalComputeSeccomp` is that base alone. Run a filtered process with `MK_IO=epoll`: operations an io_uring ring runs never pass through seccomp, so the base leaves io_uring out.
- **Linux Landlock** (`landlock.mk`): Filesystem (`FS_*`) and network (`NET_*`) access masks, ABI best-effort clamping (ABI v1–v5), ruleset/path-beneath/net-port builders, and self-restriction (`ApplyLandlock`). The kernel binds a Landlock ruleset to the calling thread only, so `ApplyLandlock` refuses (`InvalidRule`) a process that runs more than one thread: start it with `MK_CARRIERS=1` and `MK_IO=epoll` and apply it before any `runtime.Thread`.
- **Windows Sandboxing** (`winpolicy.mk`):
  - `WinJob` and `WinRestrictedToken` are linear: `Close(io)` consumes the value, so each handle is closed exactly once (a second `Close` is E0401, a forgotten one E0402).
  - **Job Objects**: active process limits, per-process/job memory limits, CPU time limits, CPU rate hard caps, UI restrictions, `KILL_ON_JOB_CLOSE`, handle queries, and job termination.
  - **Restricted Tokens**: `DISABLE_MAX_PRIVILEGE` / `LUA_TOKEN` / `WRITE_RESTRICTED`, Mandatory Integrity Label (`Untrusted`, `Low`, `Medium`), and restricted/integrity queries.
  - **Process Mitigation Policies**: DEP, ASLR, Dynamic Code prohibition, Strict Handle Checks, Win32k system call lockdown, Extension Point disable, Signature, Font disable, and Image Load policies (`SetProcessMitigationPolicy` / `GetProcessMitigationPolicy`).
- **macOS Seatbelt** (`seatbelt.mk`): Self-contained deny-default SBPL `(version 1)` policy builder (`SeatbeltProfile`) for read/write path allowlists (with automatic `/private` aliases for `/tmp`, `/var`, `/etc`), `process-fork`/`process-exec*` restriction, TCP/UDP port allowlists, and irreversible confinement via `ApplySeatbelt` (`libSystem.B.dylib` `sandbox_init`).
