// Why: a test can ignore a seed or take the same branch for many seeds.
// What: bounded exploration, replay, participation and failure reduction for std.sim.
// How: each fresh child reports the fanout at contested decisions, enabling a depth-first traversal.
package driver

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"
)

const scheduleEnv = "MK_SIM_PLAN"

type scheduleCounts struct{ native, foreign uint64 }

func (img *coverImage) scheduleCounts(path string) *scheduleCounts {
	sum := make([]uint64, img.size/8)
	if len(img.rows) == 0 || addCounts(sum, path) != nil {
		return nil
	}
	var counts scheduleCounts
	for _, row := range img.rows {
		if len(row.lines) != 2 || row.first < 0 || row.first+1 >= len(sum) {
			return nil
		}
		counts.native += sum[row.first]
		counts.foreign += sum[row.first+1]
	}
	return &counts
}

type ScheduleReport struct {
	Observed   int    `json:"instrumented_runs"`
	Native     uint64 `json:"observed_native_io"`
	Foreign    uint64 `json:"observed_direct_extern_calls"`
	Reported   int    `json:"reported_worlds"`
	Simulated  uint64 `json:"simulated_operations"`
	Faults     uint64 `json:"injected_faults"`
	Crashes    uint64 `json:"crashes"`
	Restarts   uint64 `json:"restarts"`
	Tasks      uint64 `json:"tasks"`
	Runs       int    `json:"runs"`
	Depth      int    `json:"depth"`
	Worlds     int    `json:"worlds"`
	Branches   int    `json:"max_choices"`
	Exhausted  bool   `json:"exhausted"`
	Replay     string `json:"replay,omitempty"`
	Reductions int    `json:"reduction_runs,omitempty"`
}

func (opt *TestOptions) Schedules(n, depth int, replay string) error {
	if n < 0 || depth < 1 || depth > 64 {
		return fmt.Errorf("schedule budget must be nonnegative and depth in 1..64")
	}
	if n == 0 && replay == "" {
		return nil
	}
	if opt.Prop || opt.Cover || opt.Fuzz != "" || opt.Bench {
		return fmt.Errorf("schedule exploration requires ordinary test blocks")
	}
	if replay != "" {
		if n != 0 {
			return fmt.Errorf("choose either --replay-schedule or --explore-schedules")
		}
		if plan, mask, ok := strings.Cut(replay, "/"); ok {
			bits, err := strconv.ParseUint(mask, 16, 64)
			if err != nil || bits == 0 {
				return fmt.Errorf("invalid skipped fault mask %q", mask)
			}
			opt.skipFaults = bits
			replay = plan
		}
		for _, field := range strings.Split(replay, ",") {
			v, err := strconv.ParseUint(field, 10, 23)
			if err != nil || len(opt.replay) >= 64 {
				return fmt.Errorf("invalid schedule %q", replay)
			}
			opt.replay = append(opt.replay, int(v))
		}
		n = 1
		depth = max(depth, len(opt.replay))
	}
	opt.schedules, opt.depth = n, depth
	return nil
}
func (r *ScheduleReport) text() string {
	s := fmt.Sprintf("%d schedule run(s), %d world(s), up to %d contested choices (depth %d)", r.Runs, r.Worlds, r.Branches, r.Depth)
	if r.Worlds == 0 {
		s += "; no std.sim participation"
	}
	if r.Worlds > 0 {
		s += fmt.Sprintf(", %d/%d worlds reported %d simulated operations, %d tasks, %d injected faults, %d crashes, %d restarts", r.Reported, r.Worlds, r.Simulated, r.Tasks, r.Faults, r.Crashes, r.Restarts)
	}
	if r.Observed > 0 {
		s += fmt.Sprintf(", %d/%d runs recorded %d native I/O entries and %d direct extern calls", r.Observed, r.Runs, r.Native, r.Foreign)
	} else {
		s += ", native and extern counts unavailable"
	}
	if r.Replay != "" {
		s += "; --explore-depth " + strconv.Itoa(r.Depth) + " --replay-schedule " + r.Replay
	}
	return s
}

func scheduleString(v []int) string {
	fields := make([]string, len(v))
	for i, n := range v {
		fields[i] = strconv.Itoa(n)
	}
	return strings.Join(fields, ",")
}

// Co-schedule worlds by decision index. Equal seeds in a test still take equal choices.
func scheduleOutput(t *TestCase, token string, depth int, r *ScheduleReport) (int, []int, int) {
	injections := 0
	tag := "MK_CHOICE " + token + " "
	worlds := 0
	var sizes []int
	var out strings.Builder
	for _, line := range strings.SplitAfter(t.Output, "\n") {
		if prefix, tail, ok := strings.Cut(line, "MK_PARTICIPATION "+token+" "); ok {
			var ops, faults, crashes, restarts, tasks uint64
			if n, err := fmt.Sscan(tail, &ops, &faults, &crashes, &restarts, &tasks); err == nil && n == 5 {
				if r != nil {
					r.Reported++
					r.Simulated += ops
					r.Faults += faults
					r.Crashes += crashes
					r.Restarts += restarts
					r.Tasks += tasks
				}
				out.WriteString(prefix)
				continue
			}
		}
		before, tail, ok := strings.Cut(line, tag)
		if ok {
			fields := strings.Fields(tail)
			if len(fields) == 2 {
				k, x := strconv.Atoi(fields[0])
				n, y := strconv.Atoi(fields[1])
				if x == nil && y == nil && k == 64 && n > 0 && n <= 64 {
					injections = max(injections, n)
					out.WriteString(before)
					continue
				}
				if x == nil && y == nil && k >= 0 && k < depth && n >= 0 && n < 1<<23 {
					if n == 0 {
						worlds++
					} else {
						for len(sizes) <= k {
							sizes = append(sizes, 0)
						}
						sizes[k] = max(sizes[k], n)
					}
					out.WriteString(before)
					continue
				}
			}
		}
		out.WriteString(line)
	}
	t.Output = out.String()
	return worlds, sizes, injections
}

func nextSchedule(plan, fanout []int) []int {
	for k := len(fanout) - 1; k >= 0; k-- {
		if plan[k]+1 < fanout[k] {
			plan[k]++
			clear(plan[k+1:])
			return plan
		}
	}
	return nil
}

func exploreSchedules(out *TestCase, opt TestOptions, run func(*TestCase, string)) {
	r := &ScheduleReport{Depth: opt.depth}
	var total time.Duration
	skipped := opt.skipFaults
	trial := func(p []int, coverage *ScheduleReport) (TestCase, []int, int, int) {
		t := TestCase{Module: out.Module, Name: out.Name}
		spec := strconv.Itoa(opt.depth) + "," + scheduleString(p)
		for i := 0; i < 64; i++ {
			if skipped&(1<<i) != 0 {
				spec += "," + strconv.Itoa(i)
			}
		}
		run(&t, spec)
		if coverage != nil && t.observed != nil {
			coverage.Observed++
			coverage.Native += t.observed.native
			coverage.Foreign += t.observed.foreign
		}
		total += t.Duration
		worlds, sizes, injections := scheduleOutput(&t, opt.expectToken, opt.depth, coverage)
		judgeExpectedPanic(&t, opt.expectToken)
		return t, sizes, worlds, injections
	}
	plan := make([]int, opt.depth)
	copy(plan, opt.replay)
	for r.Runs < opt.schedules {
		t, sizes, worlds, injections := trial(plan, r)
		r.Worlds += worlds
		r.Runs++
		r.Branches = max(r.Branches, len(sizes))
		*out = t
		if opt.replay != nil && (!replayable(opt.replay, sizes, worlds) || skipped>>injections != 0) {
			out.Result, out.Status, out.Output = "fail", -1, t.Output+"schedule cannot be replayed with the observed choices"
			break
		}
		if out.Result != "pass" {
			if opt.replay == nil && t.Status > 0 && t.Output != "" {
				// Drop overrides only if the same failure recurs, including its output.
				for k := len(plan) - 1; k >= 0; k-- {
					if plan[k] == 0 {
						continue
					}
					candidate := slices.Clone(plan)
					candidate[k] = 0
					retry, counts, count, n := trial(candidate, nil)
					r.Reductions++
					if replayable(candidate, counts, count) && retry.Result == t.Result && retry.Status == t.Status && retry.Output == t.Output {
						plan = candidate
						worlds, injections = count, n
					}
				}
				// Event numbers are local to one simulated world. Never suppress
				// a different world's unrelated injection by sharing its ordinal.
				if worlds == 1 {
					for k := injections - 1; k >= 0; k-- {
						skipped |= 1 << k
						retry, counts, count, n := trial(plan, nil)
						r.Reductions++
						if count != 1 || skipped>>n != 0 || !replayable(plan, counts, count) || retry.Result != t.Result || retry.Status != t.Status || retry.Output != t.Output {
							skipped &^= 1 << k
						}
					}
				}
			}
			for len(plan) > 1 && plan[len(plan)-1] == 0 {
				plan = plan[:len(plan)-1]
			}
			if worlds > 0 {
				r.Replay = scheduleString(plan)
				if skipped != 0 {
					r.Replay += "/" + strconv.FormatUint(skipped, 16)
				}
			}
			break
		}
		if opt.replay != nil {
			break
		}
		plan = nextSchedule(plan, sizes)
		if plan == nil {
			r.Exhausted = true
			break
		}
	}
	out.Duration = total
	out.Schedule = r
}

func replayable(plan, sizes []int, worlds int) bool {
	if worlds == 0 {
		return false
	}
	for i, p := range plan {
		if p != 0 && (i >= len(sizes) || p >= sizes[i]) {
			return false
		}
	}
	return true
}
