# procman

A process manager and task runner in the manner of foreman. It reads a Procfile, starts every process in it, shows their output, restarts them under a policy with an exponential back-off, and stops them all when one marked `main` ends, when a signal comes or when `--stop-after` runs out. It shows `std.proc`, tasks that report over a channel, atomics, crash-safe files, and a pool of worker processes under `proc.Supervise`.

Use `procman backends` to check which [sandbox Kit](../../kits/sandbox) interfaces are available in this build. It lists `job`, `token`, `mitigation`, `landlock`, `seccomp`, `seatbelt` and `appcontainer`. For example, `procman backends job` tests for the Windows job API. The command makes no OS policy probe. A worker must request and check its own policy. Neither `start` nor `run` applies one automatically.

## Running it

From the program's folder (the Procfile reads `$PORT` and `$INTERVAL` from the environment):

```
cd Dogfoods/procman
PORT=8080 INTERVAL=5 mk run -- --procfile cases/data/check.Procfile check
```

```text
web          process  restart=never retries=3 backoff=100ms limit=65536 main
    [./bin/server, --port, 8080, --name, my app]
worker       process  restart=on-failure retries=5 backoff=250ms limit=1048576
    [./bin/worker, --queue, jobs high]
clock        process  restart=always retries=3 backoff=2000ms limit=1048576
    [./bin/clock, 5s, $HOME]
migrate      task     restart=never retries=3 backoff=100ms limit=1048576
    [./bin/migrate, up]
```

`check` parses the Procfile and prints each entry with its options and its command split into words. The commands:

| Command | What it does |
|---|---|
| `procman backends [NAME]` | List worker policy interfaces compiled for this OS and CPU. With a name, exit 0 if compiled, 1 if unsupported and 2 for an unknown name. |
| `procman check` | Parse the Procfile and show each entry |
| `procman start [NAME...] [--summary]` | Run the processes (all, or those named) until they end |
| `procman start --status 127.0.0.1:0 --workers 4` | The same, serving a status port from worker processes |
| `procman status health status` | Ask a running procman over its status port |
| `procman run TASK [ARGS...]` | Run a one-off task once |
| `procman ps`, `procman logs NAME` | Show the run directory's state and last output |
| `procman clean` | Remove what procman wrote in the run directory |
| `procman demo help` | List the demo programs Procfiles can run as children |

`procman demo env-count PREFIX` counts inherited variables with that exact prefix, including on Windows. It never prints their names or values.

`procman demo handoff direct FILE` opens one regular file and lends its
handle to another instance of procman. The child gets no path. It reads
in 4 KiB blocks from offset zero and prints the length and a fixed-seed
SipHash-1-3 value for comparing copies. This fingerprint is for repeatable
comparisons only. The `count` mode closes the received handles without
reading and reports how many arrived.

On Linux, `handoff socket FILE` lends a connected Unix stream with an
open file queued beside a one-byte marker. The sender creates both ends
in a new owner-only directory. It closes the listener before starting
the child and removes the socket and directory afterward. Windows
rejects this mode. The worker entry point is `demo receive MODE`.
With no supplied handles, `receive count` reports zero and the two
file modes report an error.

### Settings

`procman --config cases/data/preferences.toml --workers 6 --show-sources`
prints the source of each setting and exits without starting a child. Omit
`--show-sources` and supply a command such as `check` to use the settings.
The [config Kit](../../kits/config) resolves each field once. Command-line
values take precedence over environment values, then the named TOML file,
then built-in defaults. Unknown file keys and invalid selected values fail
before any work starts. Paths are relative to the working directory.

The file accepts `procfile`, `run_dir`, `log_level`, `status`, `workers`
(1 to 64), `tail_memory` (0 to 67,108,864 bytes) and `stop_after` (0 to
9,223,372,036,854 milliseconds, the largest whole value that fits the
scheduler's nanosecond duration). Switches such as `--clean` stay on the
command line. `procman --help` lists every option.

Four settings can also come from the environment, through `PROCMAN_PROCFILE` (else `Procfile`), `PROCMAN_RUN_DIR` (else `.procman`), `PROCMAN_LOG` (`debug`, `info`, `warn` or `error`; else `info`) and `PROCMAN_STATUS` (the status address).

Exit codes: 0 done; 1 a process failed (its last run exited non-zero, could not run, or procman gave up on it); 2 bad usage or a bad Procfile; 3 the run directory failed; 4 the status port did not answer; `run` gives the task's own code, or 125 (procman failed), 126 (permission denied) or 127 (no such program), as `env` does; 130, 143 and 129 when Ctrl-C, a termination request or a hang-up stopped `start`.

### The Procfile

One entry a line; `#` at the start of a word begins a comment.

```
# name [options]: command
web [main]: ./server --port $PORT
worker [restart=on-failure retries=5 backoff=200ms]: ./worker
clock [restart=always limit=64k]: ./clock
# task name [options]: command, run once by `procman run`
task migrate [limit=1m]: ./migrate up
```

| Option | Meaning | Default |
|---|---|---|
| `restart=never\|on-failure\|always` | Run it again when it ends: never, after a non-zero exit or a failure to run, or always | `never` |
| `retries=N` | Restarts in a row before procman gives up; a run of 10 seconds or more starts the count over | 3 |
| `backoff=D` | The first wait before a restart (`250ms`, `2s`, `1m`), doubled for each restart in a row, at most 30 seconds | `100ms` |
| `limit=SIZE` | The most a run may write, stdout and stderr together (`4096`, `64k`, `1m`); past it the run is killed and fails | `1m` |
| `main` | When this process ends for good, stop the others | off |

The command is split into words as a shell splits a simple command: single quotes keep everything, double quotes keep blanks, a backslash keeps the next byte, and `$NAME` or `${NAME}` is the environment variable's value (`$$` is a dollar). `$PROCMAN` is the executable path reported by the OS (falling back to the invocation name when unavailable), so `$PROCMAN demo ...` runs one of the demo programs on any OS. There is no shell: no pipes, globs or redirection; write `sh -c '...'` for those.

### The run directory and the status port

The run directory holds `<name>.state` (one line: state, runs, restarts, last exit), `<name>.out` and `<name>.out.1` (the output of the last two runs), `status.port` and `procman.log` (the manager's log, each line timed). `procman clean`, or `start --clean`, removes what procman wrote, and the directory when nothing else is in it.

`start --status ADDR` listens at `ADDR` (`127.0.0.1:0` picks a free port, written to `status.port`) and runs `--workers` copies of procman, each answering HTTP/1.0 `GET /health` and `GET /status` from the run directory. `--status-debug` adds `GET /panic`, which makes the worker that takes it panic.

## Design

- One task per process runs it, restarts it under its policy and reports each step as an `Event` on one channel; only the main task prints, since a `Writer` stays on its task.
- The shared state of a run (how many processes still run, why procman stopped) is atomics only, so it is `Share` and every task holds it.
- Every run-directory file is written whole to a `.tmp` name and renamed over the old one, so a reader sees the old content or the new, never a part.
- The status port runs in worker processes under `proc.Supervise`: a worker that dies takes one connection with it and is restarted while the others keep answering.
- The last outputs of failed processes are kept within `--tail-memory`, a `mem.Fixed` budget counted by `mem.Counting`, so a chatty process cannot grow procman.

## Limits

- `proc.Run` gives a run's output only when it ends and gives no child handle to signal beforehand, so procman shows each run's output after the run (not line by line as foreman does) and kills a stopped run rather than sending a gentle signal first; with `--status` it shows everything when it stops, since the status workers hold the main task meanwhile.
- Its case for a signal delivered to procman runs on Linux only; on Windows a console control event reaches every process on the console.
- Output that is not UTF-8 is shown as a note, not as bytes.

## Tests

The status query test uses the empty network of `std.sim` to verify a refused connection, its exact diagnostic and exit status. An unused host port can instead stay silent. The invalid port and status pool cases exercise the real command.

Each command case runs procman in an empty directory, with its own demo programs as the children, so the cases need no shell and give the same output on Windows and Linux. They cover bad command lines and Procfiles, restarts and give-ups, output floods, crashes, cancellation, memory budgets, the status pool losing a worker, and the run directory under `std.sim` faults. Run them from the repository root with `go run ./tools/dogfood run -only procman`.

## Section 18 lines
The standard-library lines this program uses, as `doc/reference.md` lists them; `go run ./tools/dogfood cover` reads this block.

```text
HeapList[T].Pop(mut self): ?T
HeapList[T].Remove(mut self, i: int): T
HeapList[T].FreeEmpty(self, a: &Alloc)
HashKey.Of(k0: u64, k1: u64): HashKey
Io.Random(self, buf: mut []u8): Canceled!void
struct TargetInfo {
enum Os {
struct System {
System.Stderr(&self): Writer
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.Env(&self, name: str): ?str from self
System.EnvEntries(&self, a: &Arena): OutOfMemory![](key: str, value: str) from a, self
// std.fs. File and Error below are fs.File and fs.Error
fs.Open(io: Io, p: str): fs.Error!File
File.ReadAt(&self, io: Io, pos: i64, buf: mut []u8): fs.Error!int
fs.TempDir(a: &Arena, io: Io): fs.Error|OutOfMemory!str from a
fs.SetPermissions(io: Io, p: str, perm: Permissions): fs.Error!void
struct Permissions {
fs.Rename(io: Io, src: str, dst: str): fs.Error!void
fs.Remove(io: Io, p: str): fs.Error!void
fs.MakeDir(io: Io, p: str): fs.Error!void
fs.Stat(io: Io, p: str): fs.Error!Info
Dir.Open(io: Io, p: str): fs.Error!Dir
Dir.Next(mut self, a: &Arena, io: Io): fs.Error|OutOfMemory!?Entry from a
Dir.Close(self)
struct Entry {
struct Info {
// std.proc. Signal below is proc.Signal
*
// std.time. Duration and Instant below are time.Duration and time.Instant
*
// std.cli. Error below is cli.Error
*
// std.log
*

// std.net
net.ListenUnix(io: Io, path: str): net.Error!Listener
net.DialUnix(io: Io, path: str): net.Error!Stream
Stream.SendHandles(&self, io: Io, data: []u8, handles: []Pass): net.Error!void
Stream.RecvHandles(&self, a: &Alloc, io: Io, buf: mut []u8, into: mut HeapList[Passed]): net.Error!int
Passed.Close(self)
enum Pass {
enum Passed {

// std.hash
Sip13State.New(key: HashKey): Sip13State
Sip13State.Bytes(mut self, data: []u8)
Sip13State.Sum(self): u64

// std.encoding
encoding.HexEncode(a: &Arena, data: []u8): OutOfMemory!str from a
```
