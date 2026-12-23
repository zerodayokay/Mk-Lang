// std.proc in a program that uses nothing else of the scheduler (no scope, no Io.Sleep, no
// Child.Wait): the program spawns itself, and its child answers late, so each Read finds nothing at
// first and has to wait, the last one for the end of the pipe. It lets the child go instead of
// waiting for it.
import std.proc
import std.time

// Pause waits by the clock, since Io.Sleep would bring in the scheduler by itself.
Pause(io: Io): void {
    start := time.Now(io)
    for time.Now(io).Since(start).Nanos() < 300_000_000 {}
}

// Late is the child: each line comes well after the parent has begun to wait for it.
Late(sys: &System): void {
    var out := sys.Stdout()
    for line in ["one\n", "two\n"] {
        Pause(sys.io)
        out.Str(line).Must()
        out.Flush().Must()
    }
    Pause(sys.io)
}

export Main(sys: &System): void {
    if sys.args.Len() > 1 {
        Late(sys)
        return
    }
    args := [sys.args[0], "late"]
    var c := proc.DefaultCommand
    c.args = args[..]
    c.stdin = proc.Stdio.Null
    c.stdout = proc.Stdio.Pipe
    (child, stdin, stdout, stderr) := proc.Spawn(sys.arena, sys.io, &c).Must()
    if x := stdin {
        x.Close()
    }
    if x := stderr {
        x.Close()
    }
    if x := stdout {
        var buf: [256]u8 = [0; 256]
        for {
            n := x.Read(sys.io, mut buf[..]).Must()
            if n == 0 {
                break
            }
            sys.Print("read {b}", (b: str.From(buf[..n]).Must())).Must()
        }
        x.Close()
    }
    child.Detach()
    sys.Print("the end\n").Must()
}
