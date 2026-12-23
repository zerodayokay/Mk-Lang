// Why: a library change can affect several programs, including consumers of
// an implicit prelude, generated code, or a target-specific implementation.
// What: the release inventory and a selector for list, run and cover.
// How: assign each std directory tree to one subsystem. A program may
// exercise several subsystems. Keep this selection distinct from measured
// line coverage and from the import index used by -changed.

package main

import (
	"fmt"
	"slices"
	"strings"
)

type subsystem struct {
	name, roots, programs string
}

var subsystems = []subsystem{
	{"memory", "core mem raw coll", "depot lox orderbook imgproc recovery"},
	{"numbers", "big decimal math simd", "bigcalc imgproc tracer orderbook ledger readings"},
	{"text", "ascii text encoding regex", "textkit mgrep ledgercheck readings"},
	{"formats", "binary csv json compress", "ledgercheck orderbook pack notes kvd ledger readings"},
	{"identity", "crypto hash uuid x509 tls", "pack bigcalc fetch relay edgecache readings"},
	{"network", "net quic http websocket url", "edgecache chat fetch relay"},
	{"storage", "fs db", "notes kvd recovery pack ledger"},
	{"scheduling", "atomic sync task rt runtime sim time", "recovery raft cron chat wordlab"},
	{"system", "proc term cli log", "procman fm cron mgrep"},
	{"platform", "sys lc linux libc dl vm free mmio", "libprobe kernel procman wordlab"},
	{"graphics", "gpu window image", "scene sketch imgproc genesis"},
	{"generation", "build target pkg codegen derive dyn testing", "lox notes orderbook mgrep scene"},
}

func chunkNames() string {
	var names []string
	for _, group := range subsystems {
		names = append(names, group.name)
	}
	return strings.Join(names, ",")
}

func chunkPrograms(arg string) ([]string, error) {
	var names []string
	for _, name := range strings.Split(arg, ",") {
		name = strings.TrimSpace(name)
		i := slices.IndexFunc(subsystems, func(group subsystem) bool { return group.name == name })
		if i < 0 {
			return nil, fmt.Errorf("unknown chunk %q, choose from %s", name, chunkNames())
		}
		names = append(names, strings.Fields(subsystems[i].programs)...)
	}
	slices.Sort(names)
	return slices.Compact(names), nil
}
