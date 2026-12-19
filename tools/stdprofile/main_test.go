// Why: a counter comparison must never silently join different layouts
// or confuse an unchanged profile with a missing measurement.
// What: end-to-end checks of stdprofile's reports and exit codes.
// How: encode small real profiles and compare their text and JSON.

package main

import (
	"bytes"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/pgo"
)

func fixture(t *testing.T, records ...pgo.Record) string {
	t.Helper()
	name := filepath.Join(t.TempDir(), "sample.mkprof")
	data, err := (&pgo.Profile{Records: records}).Bytes()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return name
}

func record(key string, count uint64) pgo.Record {
	return pgo.Record{Key: key, Counts: []uint64{count}}
}

func invoke(t *testing.T, want int, args ...string) string {
	t.Helper()
	var out, errout bytes.Buffer
	if code := run(args, &out, &errout); code != want {
		t.Fatalf("exit %d, want %d: %s %s", code, want, &out, &errout)
	}
	return out.String()
}

func TestProfileBudget(t *testing.T) {
	base := fixture(t, record("mk.std.a", 1), record("mk.std.b", 0), record("mk.std.c", 9))
	now := fixture(t, record("mk.app.x", 100), record("mk.std.a", 6), record("mk.std.b", 5), record("mk.std.c", 1))
	out := invoke(t, 1, "-top", "1", "-base", base, "-max-extra", "4", now)
	if strings.Count(out, "  over ") != 2 || strings.Contains(out, "mk.app") || strings.Index(out, "mk.std.a") > strings.Index(out, "mk.std.b") {
		t.Fatal(out)
	}
	out = invoke(t, 0, "-top", "1", "-base", base, "-max-extra", "5", "-json", now)
	var rep report
	if err := json.Unmarshal([]byte(out), &rep); err != nil || rep.Matched != 3 || rep.Over != 0 || len(rep.Rows) != 3 || rep.Rows[2].Extra != 0 || rep.Rows[2].Base != 9 {
		t.Fatal(out, err)
	}
	invoke(t, 0, "-base", base, "-max-extra", "0", base)
	invoke(t, 0, "-prefix", "mk.app.", now)
}

func TestProfileIdentity(t *testing.T) {
	a := record("mk.std.a", 2)
	other := a
	other.Checksum[0] = 1
	b := record("mk.std.b", 1)
	changed := record("mk.std.b", 100)
	changed.Counts = append(changed.Counts, 99)
	base := fixture(t, a, b, record("mk.std.c", 3), record("mk.std.e", math.MaxUint64))
	now := fixture(t, other, changed, record("mk.std.d", 4), record("mk.std.e", 0))
	out := invoke(t, 0, "-base", base, "-max-extra", "0", now)
	if !strings.Contains(out, "4 incomparable") || strings.Count(out, "changed") != 2 || !strings.Contains(out, "added") || !strings.Contains(out, "removed") {
		t.Fatal(out)
	}
	invoke(t, 2, "-base", base, fixture(t, other, changed))
	invoke(t, 2, fixture(t, a, other))
	invoke(t, 2, fixture(t, pgo.Record{Key: "mk.std.none"}))
	out = invoke(t, 1, "-base", now, "-max-extra", "0", base)
	if !strings.Contains(out, "18446744073709551615") {
		t.Fatal(out)
	}
}

func TestProfileErrors(t *testing.T) {
	f := fixture(t, record("mk.std.x", 0))
	invoke(t, 2, "-max-extra", "2", f)
	invoke(t, 2, "-max-extra", "-1", "-base", f, f)
	invoke(t, 2, "-top", "-1", f)
	invoke(t, 2, "-prefix", "absent", f)
	invoke(t, 2, "-base", "", f+"missing")
	if err := os.WriteFile(f, []byte("short"), 0o600); err != nil {
		t.Fatal(err)
	}
	invoke(t, 2, f)
}

func TestProfileOneSided(t *testing.T) {
	missing := fixture(t, record("mk.app.work", 2))
	present := fixture(t, record("mk.std.work", 7))
	for _, tc := range []struct {
		base, now string
		want      row
		cells     string
	}{
		{missing, present, row{Symbol: "mk.std.work", Entries: 7, State: "added"}, "| 7 | - | - | added |"},
		{present, missing, row{Symbol: "mk.std.work", Base: 7, State: "removed"}, "| - | 7 | - | removed |"},
	} {
		t.Run(tc.want.State, func(t *testing.T) {
			out := invoke(t, 2, "-base", tc.base, "-json", "-max-extra", "0", tc.now)
			var rep report
			if err := json.Unmarshal([]byte(out), &rep); err != nil || rep.Incomparable != 1 ||
				rep.Matched != 0 || rep.Over != 0 || len(rep.Rows) != 1 || rep.Rows[0] != tc.want {
				t.Errorf("unexpected report %q (%v)", out, err)
			}
			out = invoke(t, 2, "-base", tc.base, "-strict", "-markdown", tc.now)
			if !strings.Contains(out, tc.cells) || !strings.Contains(out, "mk.std.work") || strings.Contains(out, "mk.app.") {
				t.Errorf("unexpected Markdown %q", out)
			}
			out = invoke(t, 2, "-base", tc.base, tc.now)
			if !strings.Contains(out, "0 matched, 1 incomparable") || !strings.Contains(out, tc.want.State) {
				t.Errorf("unexpected table %q", out)
			}
		})
	}
	bad := fixture(t, pgo.Record{Key: "mk.std.work"})
	for _, args := range [][]string{
		{missing}, {"-base", missing, missing}, {"-base", bad, present}, {"-base", present, bad},
	} {
		if out := invoke(t, 2, args...); out != "" {
			t.Errorf("unexpected output for %v: %q", args, out)
		}
	}
}
