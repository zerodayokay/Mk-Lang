// Why: inverse calendar formulas can agree with one another on the wrong
// date, especially before year zero and at century boundaries.
// What: TestStdTime_CivilDateAgainstGo, a full Gregorian cycle, the epoch
// and the two outermost years, in development and release builds.
// How: Go supplies day ranges and independently checks each printed date,
// month length, weekday and day number. Mk also checks both constructors,
// chronological order and day addition in both directions on every row.

package std

import (
	"bufio"
	"bytes"
	"fmt"
	"math"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

const civilDateProg = `import std.time

Emit(out: mut Writer, first: i64, count: i64): time.OutOfRange|WriteError!void {
    start := try time.CivilDate.FromDays(first)
    for i in 0..count {
        d := try time.CivilDate.FromDays(first + i)
        (year, month, day) := d.Fields()
        rebuilt := try time.CivilDate.New(year, month, day)
        Assert(rebuilt.Eq(&d))
        Assert(start.AddDays(i).Must().Eq(&d))
        Assert(d.AddDays(-i).Must().Eq(&start))
        Assert(start.Less(&d) == (i > 0))
        try Print(out, "{n} {year} {month} {day} {wd} {length}\n", (
            n: rebuilt.Days(), year, month, day, wd: d.Weekday(), length: d.DaysInMonth(),
        ))
    }
}

export Main(sys: &System): time.OutOfRange|WriteError!void {
    var out := sys.Stdout()
%s    try out.Flush()
}
`

func TestStdTime_CivilDateAgainstGo(t *testing.T) {
	// Go's Unix seconds span all i32 years. UnixNano and Sub do not.
	var calls strings.Builder
	var want bytes.Buffer
	n := 0
	for _, r := range []struct{ year, days int }{
		{math.MinInt32, 366},
		{-200, 146097}, // through year 199, including the leap day of year zero
		{1969, 730},
		{math.MaxInt32, 365},
	} {
		d := time.Date(r.year, 1, 1, 0, 0, 0, 0, time.UTC)
		fmt.Fprintf(&calls, "    try Emit(mut out, %d, %d)\n", d.Unix()/86400, r.days)
		for range r.days {
			y, m, day := d.Date()
			last := time.Date(y, m+1, 0, 0, 0, 0, 0, time.UTC).Day()
			fmt.Fprintf(&want, "%d %d %d %d %d %d\n", d.Unix()/86400, y, m, day, d.Weekday(), last)
			n++
			d = d.AddDate(0, 0, 1)
		}
	}
	for _, release := range time2Builds {
		var flags []string
		if release {
			flags = append(flags, "--release")
		}
		exe := time2Build(t, nil, fmt.Sprintf(civilDateProg, calls.String()), flags...)
		cmd := exec.Command(exe)
		cmd.Stderr = os.Stderr
		out, err := cmd.Output()
		if err != nil {
			t.Fatal(err)
		}
		got := bufio.NewScanner(bytes.NewReader(out))
		ref := bufio.NewScanner(bytes.NewReader(want.Bytes()))
		for i := range n {
			if !got.Scan() || !ref.Scan() || !bytes.Equal(got.Bytes(), ref.Bytes()) {
				t.Fatalf("release=%v row %d: got %q, want %q", release, i, got.Text(), ref.Text())
			}
		}
		if got.Scan() || got.Err() != nil {
			t.Fatalf("release=%v: unexpected trailing output %q or error %v", release, got.Text(), got.Err())
		}
		t.Logf("release=%v: %d dates matched Go", release, n)
	}
}
