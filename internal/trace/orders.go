// Why: swapping unrelated recorder events should not multiply replay cases.
// What: bounded representative orders of an explicitly annotated event graph.
// How: branch only on unordered conflicting pairs and close the reachability
// relation after each choice. Independent permutations share one representative.
package trace

import (
	"fmt"
	"math/bits"
	"slices"
)

type Exploration struct {
	Orders    [][]string `json:"orders"`
	Exhausted bool       `json:"exhausted"`
}

func independent(a, b Event) bool {
	if a.Task == 0 || b.Task == 0 || a.Task == b.Task || len(a.Resources) == 0 || len(b.Resources) == 0 {
		return false
	}
	for _, r := range a.Resources {
		if slices.Contains(b.Resources, r) {
			return false
		}
	}
	return true
}

// transitive adds x before y and all its consequences to the bit matrix.
func transitive(after *[64]uint64, x, y int) {
	successors := after[y] | (uint64(1) << y)
	for i := range after {
		if i == x || after[i]&(1<<x) != 0 {
			after[i] |= successors
		}
	}
}

func (g Graph) Explore(n int) (Exploration, error) {
	var r Exploration
	if n < 1 || n > 10000 || len(g.Events) > 64 {
		return r, fmt.Errorf("exploration takes 1..10000 orders of at most 64 events, select a smaller causal graph with --why")
	}
	if err := g.validate(); err != nil {
		return r, err
	}
	var after, conflicts [64]uint64
	ids := map[string]int{}
	for i, e := range g.Events {
		ids[e.ID] = i
	}
	for i, e := range g.Events {
		for _, p := range e.Parents {
			transitive(&after, ids[p], i)
		}
		for j := 0; j < i; j++ {
			if !independent(e, g.Events[j]) {
				conflicts[i] |= 1 << j
			}
		}
	}
	// Each conflicting pair must have an order. Split only when neither
	// direction follows from the current graph. Every leaf is a distinct class.
	var walk func([64]uint64, int) bool
	walk = func(a [64]uint64, start int) bool {
		if len(r.Orders) >= n {
			return false
		}
		for i := start; i < len(g.Events); i++ {
			for candidates := conflicts[i] &^ a[i]; candidates != 0; candidates &= candidates - 1 {
				j := bits.TrailingZeros64(candidates)
				if a[j]&(1<<i) != 0 {
					continue
				}
				other := a
				transitive(&a, i, j)
				transitive(&other, j, i)
				return walk(a, i) && walk(other, i)
			}
		}
		// Strip sinks. The input ordinal breaks ties consistently.
		order := make([]string, len(g.Events))
		remaining := (uint64(1) << len(order)) - 1
		for k := len(order) - 1; k >= 0; k-- {
			for i := len(order) - 1; i >= 0; i-- {
				if remaining&(1<<i) != 0 && a[i]&remaining == 0 {
					order[k] = g.Events[i].ID
					remaining &^= 1 << i
					break
				}
			}
		}
		r.Orders = append(r.Orders, order)
		return true
	}
	r.Exhausted = walk(after, 0)
	return r, nil
}
