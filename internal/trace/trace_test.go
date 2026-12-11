// Why: time order and logical ids alone cannot prove a cross-layer dependency.
// What: VXSM checksum, Mk completion order, explicit bridges and malformed input.
// How: build v1 envelopes from binary records and walk them in both directions.
package trace

import (
	"mk/internal/blake3"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func sample() []byte {
	log := []byte("?MKTRC\x02\x00")
	for i, id := range []uint64{2, 1, 3} {
		r := make([]byte, 81)
		r[0] = 14
		le.PutUint64(r[41:], id)
		le.PutUint64(r[49:], uint64(i%2+1))
		if id == 3 {
			le.PutUint64(r[57:], 2)
		}
		le.PutUint64(r[65:], id)
		le.PutUint64(r[73:], uint64(i+1))
		log = append(log, r...)
	}
	b := []byte("VXSM\x01\x00\x03\x00")
	b = append(b, make([]byte, 8)...)
	for range 2 {
		b = le.AppendUint32(b, 40)
		b = append(b, strings.Repeat("a", 40)...)
	}
	b = append(b, make([]byte, 32)...)
	b = le.AppendUint32(b, uint32(len(log)))
	b = append(b, log...)
	b = le.AppendUint32(b, 1)
	r := make([]byte, 32)
	le.PutUint64(r, 9)
	r[12] = 2
	le.PutUint64(r[16:], 3)
	b = append(b, r...)
	sum := blake3.Sum(b)
	return append(b, sum[:]...)
}

func TestTrace(t *testing.T) {
	b := sample()
	dir := t.TempDir()
	file, links := filepath.Join(dir, "test.vxsim"), filepath.Join(dir, "links.json")
	if err := os.WriteFile(file, b, 0600); err != nil {
		t.Fatal(err)
	}
	g, err := Read(file, "")
	if err != nil {
		t.Fatal(err)
	}
	js, err := g.Causes("js:0:9")
	if err != nil || len(js.Events) != 1 {
		t.Fatal("guessed a cause", err)
	}
	if err := os.WriteFile(links, []byte(`{"version":1,"events":[{"id":"timeout","kind":"deadline","parents":["mk:3"],"source":"service.mk:4"}],"links":[{"from":"timeout","to":"js:0:9"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	g, err = Read(file, links)
	if err != nil {
		t.Fatal(err)
	}
	cone, err := g.Causes("js:0:9")
	if err != nil || len(cone.Events) != 4 || cone.Events[3].ID != "mk:2" || cone.Events[1].Source != "service.mk:4" {
		t.Fatal(err, cone)
	}
	for i := 0; i < len(b); i++ {
		if _, err := Decode(b[:i]); err == nil {
			t.Fatal("short trace", i)
		}
	}
	b[30] ^= 1
	if _, err := Decode(b); err == nil {
		t.Fatal("bad checksum accepted")
	}
	g.Links = []Edge{{From: "js:0:9", To: "mk:2"}}
	if g.validate() == nil {
		t.Fatal("cycle accepted")
	}
}

func FuzzTrace(f *testing.F) {
	f.Add(sample())
	f.Add([]byte("?MKTRC\x02\x00"))
	f.Fuzz(func(t *testing.T, b []byte) {
		if g, err := Decode(b); err == nil {
			_ = g.validate()
		}
	})
}

func TestRepresentativeOrders(t *testing.T) {
	g := Graph{Events: []Event{
		{ID: "a", Kind: "write", Task: 1, Resources: []string{"x"}},
		{ID: "b", Kind: "write", Task: 2, Resources: []string{"y"}},
		{ID: "c", Kind: "write", Task: 3, Resources: []string{"x"}},
	}}
	check := func(n int, want int, done bool) {
		t.Helper()
		r, err := g.Explore(n)
		if err != nil || len(r.Orders) != want || r.Exhausted != done {
			t.Fatal(r, err)
		}
	}
	check(10, 2, true)
	check(1, 1, false)
	g.Events[1].Resources = nil
	check(10, 6, true)
	g.Events[1].Parents = []string{"a"}
	g.Events[2].Parents = []string{"b"}
	check(10, 1, true)
}
