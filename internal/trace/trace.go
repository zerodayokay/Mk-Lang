// Why: recorder completion order is different from causal order.
// What: a source-linked graph of recorder, guest and application events.
// How: decode bounded inputs, verify the envelope and use only explicit parent edges.

// Package trace reads concurrent Mk recorder logs and VXSM v1 envelopes.
package trace

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"mk/internal/blake3"
)

const maxFile = 20 << 20

type Event struct {
	Resources []string `json:"resources,omitempty"`
	ID        string   `json:"id"`
	Kind      string   `json:"kind"`
	Task      uint64   `json:"task,omitempty"`
	Start     uint64   `json:"start,omitempty"`
	Complete  uint64   `json:"complete,omitempty"`
	Logical   uint64   `json:"logical,omitempty"`
	Error     uint32   `json:"error,omitempty"`
	Digest    string   `json:"digest,omitempty"`
	Source    string   `json:"source,omitempty"`
	Mode      string   `json:"mode,omitempty"`
	Parents   []string `json:"parents,omitempty"`
}
type Edge struct {
	From string `json:"from"`
	To   string `json:"to"`
}
type Graph struct {
	Resources map[string][]string `json:"resources,omitempty"`
	Version   int                 `json:"version"`
	Mk        string              `json:"mk,omitempty"`
	Guest     string              `json:"guest,omitempty"`
	App       string              `json:"app,omitempty"`
	Entry     string              `json:"entry,omitempty"`
	Events    []Event             `json:"events"`
	Links     []Edge              `json:"links,omitempty"`
}

func file(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, maxFile+1))
	if len(b) > maxFile {
		return nil, fmt.Errorf("trace exceeds 20 MiB")
	}
	return b, err
}
func Read(path, links string) (*Graph, error) {
	b, err := file(path)
	if err != nil {
		return nil, err
	}
	g, err := Decode(b)
	if err != nil {
		return nil, err
	}
	if links != "" {
		buf, err := file(links)
		if err != nil {
			return nil, err
		}
		var extra Graph
		if err := json.Unmarshal(buf, &extra); err != nil {
			return nil, err
		}
		if extra.Version != 1 {
			return nil, fmt.Errorf("expected links version 1")
		}
		g.Events = append(g.Events, extra.Events...)
		if g.Resources == nil {
			g.Resources = map[string][]string{}
		}
		for id, rs := range extra.Resources {
			g.Resources[id] = rs
		}
		g.Links = append(g.Links, extra.Links...)
	}
	return g, g.validate()
}

func Decode(b []byte) (*Graph, error) {
	if len(b) > maxFile {
		return nil, fmt.Errorf("input too large")
	}
	g := &Graph{Version: 1}
	switch {
	case bytes.HasPrefix(b, []byte("VXSM")):
		if err := g.envelope(b); err != nil {
			return nil, err
		}
	case bytes.HasPrefix(b, []byte("?MKTRC")):
		if err := g.recorder(b); err != nil {
			return nil, err
		}
	default:
		*g = Graph{}
		if err := json.Unmarshal(b, g); err != nil {
			return nil, fmt.Errorf("expected a recorder log, VXSM or JSON graph: %w", err)
		}
	}
	if g.Version != 1 {
		return nil, fmt.Errorf("unsupported graph version %d", g.Version)
	}
	return g, nil
}

var le = binary.LittleEndian
var ops = strings.Fields("Open Read Write Size Sync Close Rename Remove Listen Accept Dial Recv Send Now Sleep Random Yield Signal Wait Reserved Mkdir Stat OpenDir ReadDir Udp SendTo RecvFrom Resolve Spawn ProcWait ProcKill Inherited Wall Deadline Fire UdpConnect TryRecvFrom")

func mkID(n uint64) string { return "mk:" + strconv.FormatUint(n, 10) }

func (g *Graph) recorder(b []byte) error {
	if !bytes.HasPrefix(b, []byte("?MKTRC\x02\x00")) {
		return fmt.Errorf("expected concurrent recorder v2")
	}
	var prev uint64
	for b = b[8:]; len(b) > 0; {
		if len(b) < 81 {
			return fmt.Errorf("truncated recorder header")
		}
		n := le.Uint64(b[33:])
		if n > uint64(len(b)-81) {
			return fmt.Errorf("truncated recorder payload")
		}
		kind := fmt.Sprintf("op-%d", b[0])
		if int(b[0]) < len(ops) {
			kind = ops[b[0]]
		} else if b[0] == 64 {
			kind = "Call"
		}
		id, parent := le.Uint64(b[41:]), le.Uint64(b[57:])
		ev := Event{ID: mkID(id), Kind: kind, Task: le.Uint64(b[49:]), Start: le.Uint64(b[65:]), Complete: le.Uint64(b[73:]), Error: le.Uint32(b[17:]), Mode: "recorded"}
		if id == 0 || ev.Complete <= prev {
			return fmt.Errorf("invalid recorder sequence at %s", ev.ID)
		}
		prev = ev.Complete
		if parent != 0 {
			ev.Parents = []string{mkID(parent)}
		}
		end := 81 + int(n)
		hash := blake3.Sum(b[:end])
		ev.Digest = hex.EncodeToString(hash[:])
		g.Events = append(g.Events, ev)
		b = b[end:]
	}
	return nil
}

type cursor struct {
	b   []byte
	bad bool
}

func (c *cursor) take(n int) []byte {
	if c.bad || n < 0 || n > len(c.b) {
		c.bad = true
		return nil
	}
	x := c.b[:n]
	c.b = c.b[n:]
	return x
}
func (c *cursor) u32() uint32 {
	b := c.take(4)
	if c.bad {
		return 0
	}
	return le.Uint32(b)
}
func (c *cursor) text() string {
	n := c.u32()
	if n > 16<<10 {
		c.bad = true
		return ""
	}
	b := c.take(int(n))
	if !utf8.Valid(b) {
		c.bad = true
	}
	return string(b)
}
func (g *Graph) envelope(b []byte) error {
	if len(b) < 80 || le.Uint16(b[4:]) != 1 {
		return fmt.Errorf("expected VXSM v1")
	}
	payload := b[:len(b)-32]
	sum := blake3.Sum(payload)
	if !bytes.Equal(sum[:], b[len(payload):]) {
		return fmt.Errorf("VXSM checksum mismatch")
	}
	flags := le.Uint16(b[6:])
	if flags&^7 != 0 {
		return fmt.Errorf("unsupported VXSM flags")
	}
	c := cursor{b: payload[16:]}
	g.Mk, g.Guest = c.text(), c.text()
	for _, pin := range []string{g.Mk, g.Guest} {
		if _, err := hex.DecodeString(pin); len(pin) != 40 || err != nil {
			return fmt.Errorf("invalid trace pin")
		}
	}
	g.App = hex.EncodeToString(c.take(32))
	n := c.u32()
	if n > 16<<20 {
		return fmt.Errorf("oversized I/O log")
	}
	log := c.take(int(n))
	if len(log) > 0 {
		if err := g.recorder(log); err != nil {
			return err
		}
	}
	count := c.u32()
	if count > 65536 || (count > 0) != (flags&2 != 0) {
		return fmt.Errorf("invalid JS event count")
	}
	kinds := []string{"inbox", "timer", "promise"}
	for range count {
		r := c.take(32)
		if c.bad || r[12] >= 3 {
			return fmt.Errorf("invalid JS event")
		}
		seq := le.Uint64(r)
		agent := le.Uint32(r[8:])
		g.Events = append(g.Events, Event{ID: fmt.Sprintf("js:%d:%d", agent, seq), Kind: kinds[r[12]], Task: uint64(agent), Complete: seq, Logical: le.Uint64(r[16:]), Digest: hex.EncodeToString(r[24:]), Mode: "guest"})
	}
	if flags&4 != 0 {
		url := c.text()
		c.text()
		c.text()
		line, col := c.u32(), c.u32()
		g.Entry = fmt.Sprintf("%s:%d:%d", url, uint64(line)+1, uint64(col)+1)
		c.text()
		c.take(2)
	}
	if c.bad || len(c.b) != 0 {
		return fmt.Errorf("invalid VXSM framing")
	}
	return nil
}

func (g *Graph) validate() error {
	index := map[string]int{}
	for i, e := range g.Events {
		if _, ok := index[e.ID]; ok || e.ID == "" || e.Kind == "" {
			return fmt.Errorf("invalid or duplicate event %q", e.ID)
		}
		index[e.ID] = i
	}
	for id, rs := range g.Resources {
		i, ok := index[id]
		if !ok {
			return fmt.Errorf("unknown resource owner %q", id)
		}
		g.Events[i].Resources = rs
	}
	g.Resources = nil
	for _, edge := range g.Links {
		j, ok := index[edge.To]
		if !ok {
			return fmt.Errorf("unknown target %q", edge.To)
		}
		e := &g.Events[j]
		if !slices.Contains(e.Parents, edge.From) {
			e.Parents = append(e.Parents, edge.From)
		}
	}
	g.Links = nil
	// Peel leaves iteratively. A long task trace must not exhaust the stack.
	children := make([]int, len(g.Events))
	for _, e := range g.Events {
		for _, parent := range e.Parents {
			j, ok := index[parent]
			if !ok {
				return fmt.Errorf("%s has unknown parent %s", e.ID, parent)
			}
			children[j]++
		}
	}
	var todo []int
	for i, n := range children {
		if n == 0 {
			todo = append(todo, i)
		}
	}
	for i := 0; i < len(todo); i++ {
		for _, p := range g.Events[todo[i]].Parents {
			j := index[p]
			children[j]--
			if children[j] == 0 {
				todo = append(todo, j)
			}
		}
	}
	if len(todo) != len(g.Events) {
		return fmt.Errorf("causal cycle")
	}
	return nil
}

// Causes returns only the requested event and its transitive dependencies,
// closest first. A JS logical id is never assumed to be an Mk operation id.
func (g Graph) Causes(id string) (Graph, error) {
	index := map[string]Event{}
	for _, e := range g.Events {
		index[e.ID] = e
	}
	if _, ok := index[id]; !ok {
		return Graph{}, fmt.Errorf("unknown event %s", id)
	}
	g.Events = nil
	queue := []string{id}
	seen := map[string]bool{id: true}
	for i := 0; i < len(queue); i++ {
		e := index[queue[i]]
		g.Events = append(g.Events, e)
		for _, p := range e.Parents {
			if !seen[p] {
				seen[p] = true
				queue = append(queue, p)
			}
		}
	}
	return g, nil
}
