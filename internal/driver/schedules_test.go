// Why: replay must keep the failure and distinguish missed simulator coverage.
// What: test schedule enumeration and reduction against a scripted child.
// How: supply tagged output with two choices and one irrelevant override.
package driver

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestScheduleReplaySim(t *testing.T) {
	dir := testPkg(t, map[string]string{"r.mk": `import std.sim

EmitEvent(io: Io, ch: &Chan[int], x: int) {
    io.Yield() else { return }
    ch.Send(io, x) else {}
}

test "winner" (sys: &System) {
    sys.io.Yield() else { Panic("native yield") }
    var w := sim.Sim.New(sys.arena, 1).Must()
    io := w.Io()
    a := w.Arena().Alloc()
    ch := Chan[int].New(a, 2).Must()
    scope s := io.Scope() {
        s.go EmitEvent(io, &ch, 1)
        s.go EmitEvent(io, &ch, 2)
    }
    first := ch.Recv(io).Must()
    _ = ch.Recv(io).Must()
    ch.Free(a)
    w.Free()
    Assert(first == 1)
}
`})
	run := func(n int, replay string) TestCase {
		opt := TestOptions{}
		if err := opt.Schedules(n, 4, replay); err != nil {
			t.Fatal(err)
		}
		return mkTest(t, Config{Root: filepath.Join(dir, "r.mk")}, opt).Tests[0]
	}
	bad := run(16, "")
	if bad.Result != "panic" || bad.Schedule.Replay == "" || bad.Schedule.Reductions == 0 || strings.Contains(bad.Output, "MK_CHOICE") {
		t.Fatalf("%+v %+v", bad, bad.Schedule)
	}
	if replay := run(0, bad.Schedule.Replay); replay.Result != "panic" || replay.Output != bad.Output {
		t.Fatal(replay)
	}
	if pass := run(0, "0"); pass.Result != "pass" || pass.Schedule.Observed != 1 || pass.Schedule.Native == 0 || pass.Schedule.Foreign != 0 {
		t.Fatal(pass)
	}
}

func TestExploreSchedules(t *testing.T) {
	opt := TestOptions{expectToken: "token"}
	if err := opt.Schedules(4, 2, ""); err != nil {
		t.Fatal(err)
	}
	var got []string
	var out TestCase
	exploreSchedules(&out, opt, func(c *TestCase, plan string) {
		got = append(got, plan)
		c.Output = "MK_CHOICE token 0 0\nMK_CHOICE token 0 2\nMK_CHOICE token 1 2\n"
		c.Result = "pass"
		if strings.HasPrefix(plan, "2,1,") {
			c.Result = "fail"
			c.Status = 1
			c.Output += "bug\n"
		}
	})
	if strings.Join(got, " ") != "2,0,0 2,0,1 2,1,0 2,0,0" || out.Output != "bug\n" || out.Schedule.Replay != "1" || out.Result != "fail" {
		t.Fatalf("%v %+v", got, out)
	}
	exploreSchedules(&out, opt, func(c *TestCase, plan string) {
		c.Result = "pass"
		c.Output = "MK_CHOICE somebody 1 2\n"
	})
	if !out.Schedule.Exhausted || out.Schedule.Worlds != 0 || out.Schedule.Runs != 1 || !strings.Contains(out.Output, "somebody") {
		t.Fatal(out)
	}
}

func TestScheduleValidation(t *testing.T) {
	for _, p := range []string{"-1", "1,", "1,q", strings.Repeat("1,", 64) + "1"} {
		if err := new(TestOptions).Schedules(0, 3, p); err == nil {
			t.Errorf("accepted %q", p)
		}
	}
	opt := TestOptions{expectToken: "token"}
	if err := opt.Schedules(0, 1, "2"); err != nil {
		t.Fatal(err)
	}
	var out TestCase
	exploreSchedules(&out, opt, func(c *TestCase, plan string) {
		c.Result = "pass"
		c.Output = "MK_CHOICE token 0 0\nMK_CHOICE token 0 2\n"
	})
	if out.Result != "fail" || !strings.Contains(out.Output, "cannot be replayed") {
		t.Fatal(out)
	}
}

func TestScheduleFaultReduction(t *testing.T) {
	opt := TestOptions{expectToken: "tag"}
	if err := opt.Schedules(2, 1, ""); err != nil {
		t.Fatal(err)
	}
	var out TestCase
	exploreSchedules(&out, opt, func(c *TestCase, plan string) {
		c.Output = "MK_CHOICE tag 0 0\nMK_CHOICE tag 64 1\nMK_CHOICE tag 64 2\nMK_PARTICIPATION tag 7 2 0 1 3\n"
		c.Result = "fail"
		c.Status = 1
		c.Output += "original"
		if strings.HasSuffix(plan, ",1") {
			c.Output += "changed"
		}
	})
	if out.Schedule.Replay != "0/1" || out.Schedule.Simulated != 7 || out.Schedule.Reductions != 2 || out.Output != "original" {
		t.Fatal(out, out.Schedule)
	}
	var replay TestOptions
	if err := replay.Schedules(0, 1, out.Schedule.Replay); err != nil || replay.skipFaults != 1 {
		t.Fatal(err, replay.skipFaults)
	}
}
